#!/bin/bash
#==============================================================================
# ECR Pull Through Cache 성능 테스트 스크립트
#
# 사용법:
#   chmod +x test-ptc.sh
#   ./test-ptc.sh
#
# 사전 요구사항:
#   - AWS CLI v2 설치 및 인증 설정
#   - Docker 설치 및 실행 중
#   - python3, bc 설치
#   - ECR Pull Through Cache 규칙 설정 완료:
#     - docker-hub  -> registry-1.docker.io
#     - ecr-public  -> public.ecr.aws
#   - 현재 IAM 역할/사용자에 ECR 접근 권한 필요
#
# 환경 변수 (선택):
#   REGION       - AWS 리전 (기본: 현재 CLI 설정 리전)
#   ACCOUNT_ID   - AWS 계정 ID (기본: STS로 자동 탐지)
#   RESULTS_DIR  - 결과 저장 디렉토리 (기본: 스크립트 디렉토리)
#==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGION="${REGION:-$(aws configure get region 2>/dev/null || echo 'ap-northeast-2')}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
RESULTS_DIR="${RESULTS_DIR:-${SCRIPT_DIR}}"
RESULTS_FILE="${RESULTS_DIR}/test-results.json"
TIMESTAMP=$(date -u '+%Y-%m-%d %H:%M:%S UTC')

# 테스트 이미지 정의
declare -A DOCKERHUB_IMAGES=(
    ["nginx"]="library/nginx:latest"
    ["python"]="library/python:3.12-slim"
    ["node"]="library/node:20-slim"
)

declare -A CHAINGUARD_IMAGES=(
    ["nginx"]="cgr.dev/chainguard/nginx:latest"
    ["python"]="cgr.dev/chainguard/python:latest"
    ["node"]="cgr.dev/chainguard/node:latest"
)

#--- 유틸리티 함수 ---

print_header() {
    echo ""
    echo "============================================================"
    echo "  $1"
    echo "============================================================"
    echo ""
}

check_prerequisites() {
    print_header "사전 요구사항 확인"

    local fail=0

    echo -n "[1/5] AWS CLI... "
    if aws --version > /dev/null 2>&1; then echo "OK"; else echo "FAIL"; fail=1; fi

    echo -n "[2/5] Docker... "
    if docker info > /dev/null 2>&1; then echo "OK"; else echo "FAIL - Docker가 실행 중이 아닙니다"; fail=1; fi

    echo -n "[3/5] python3... "
    if python3 --version > /dev/null 2>&1; then echo "OK"; else echo "FAIL"; fail=1; fi

    echo -n "[4/5] AWS 계정... "
    echo "OK (Account: ${ACCOUNT_ID}, Region: ${REGION})"

    echo -n "[5/5] ECR 로그인... "
    if aws ecr get-login-password --region "${REGION}" | \
        docker login --username AWS --password-stdin "${ECR_REGISTRY}" > /dev/null 2>&1; then
        echo "OK"
    else
        echo "FAIL"; fail=1
    fi

    if [ $fail -ne 0 ]; then
        echo ""
        echo "[ERROR] 사전 요구사항을 충족하지 못합니다. 위 항목을 확인하세요."
        exit 1
    fi

    echo ""
    echo "PTC 규칙 현황:"
    aws ecr describe-pull-through-cache-rules --region "${REGION}" \
        --query 'pullThroughCacheRules[*].{prefix:ecrRepositoryPrefix,upstream:upstreamRegistryUrl}' \
        --output table 2>&1 || true
    echo ""
}

measure_pull() {
    local name="$1"
    local image="$2"
    local source="$3"

    echo "----- ${name} (${source}) -----"

    # 로컬 이미지 제거 (깨끗한 측정을 위해)
    docker rmi "$image" 2>/dev/null || true

    # Pull 시간 측정
    local start_time end_time elapsed_ms elapsed_sec
    start_time=$(date +%s%N)
    if ! docker pull "$image" > /dev/null 2>&1; then
        echo "  [ERROR] Pull 실패: $image"
        return 1
    fi
    end_time=$(date +%s%N)

    elapsed_ms=$(( (end_time - start_time) / 1000000 ))
    elapsed_sec=$(echo "scale=2; $elapsed_ms / 1000" | bc)

    # 이미지 크기 측정
    local size_bytes size_mb
    size_bytes=$(docker inspect "$image" --format='{{.Size}}' 2>/dev/null || echo "0")
    size_mb=$(echo "scale=2; $size_bytes / 1048576" | bc)

    echo "  Image: ${image}"
    echo "  Pull Time: ${elapsed_sec}s | Size: ${size_mb} MB"

    # JSON 결과 저장
    python3 << PYEOF
import json
with open('${RESULTS_FILE}', 'r') as f:
    data = json.load(f)
data['tests'].append({
    'name': '${name}',
    'source': '${source}',
    'image': '${image}',
    'pull_time_sec': ${elapsed_sec},
    'size_mb': ${size_mb},
    'size_bytes': ${size_bytes}
})
with open('${RESULTS_FILE}', 'w') as f:
    json.dump(data, f, indent=2)
PYEOF
}

clean_images() {
    echo ""
    echo ">>> 로컬 이미지 정리..."
    docker system prune -af > /dev/null 2>&1
    echo ""
}

run_trivy_scan() {
    local image="$1"
    local label="$2"

    local result
    result=$(trivy image --format json --quiet "$image" 2>/dev/null) || { echo "  [WARN] 스캔 실패: ${image}"; return; }

    python3 << PYEOF
import json
data = json.loads('''${result}''')
counts = {'CRITICAL':0, 'HIGH':0, 'MEDIUM':0, 'LOW':0}
for r in data.get('Results', []):
    for v in r.get('Vulnerabilities', []):
        sev = v.get('Severity', 'UNKNOWN')
        if sev in counts:
            counts[sev] += 1
total = sum(counts.values())
print(f'  {"${label}":<35} Total:{total:>4} | C:{counts["CRITICAL"]:>2} H:{counts["HIGH"]:>2} M:{counts["MEDIUM"]:>2} L:{counts["LOW"]:>3}')
PYEOF
}

print_summary() {
    print_header "테스트 결과 요약"

    python3 << 'PYEOF'
import json, sys

with open(sys.argv[1], 'r') as f:
    data = json.load(f)

# 메타데이터 출력
m = data.get('metadata', {})
print(f"Region: {m.get('region','N/A')} | Account: {m.get('account','N/A')} | Arch: {m.get('ec2_arch','N/A')}")
print(f"Timestamp: {m.get('timestamp','N/A')}")
print()

# Pull 성능 테이블
print(f"{'Image':<10} {'Source':<25} {'Pull Time':>12} {'Size':>12}")
print('─' * 62)
for t in data['tests']:
    print(f"{t['name']:<10} {t['source']:<25} {t['pull_time_sec']:>10.2f}s {t['size_mb']:>10.2f} MB")

# Warm vs Direct 비교
print()
print('── 성능 비교: Warm Cache vs Direct Pull ──')
names = ['nginx', 'python', 'node']
for name in names:
    warm = next((t for t in data['tests'] if t['name'] == name and t['source'] == 'docker-hub-ptc-warm'), None)
    direct = next((t for t in data['tests'] if t['name'] == name and t['source'] == 'docker-hub-direct'), None)
    if warm and direct and direct['pull_time_sec'] > 0:
        improvement = (1 - warm['pull_time_sec'] / direct['pull_time_sec']) * 100
        print(f"  {name:<10} {direct['pull_time_sec']:.2f}s -> {warm['pull_time_sec']:.2f}s ({improvement:+.1f}%)")

# Docker Hub vs Chainguard 크기 비교
print()
print('── 크기 비교: Docker Hub vs Chainguard ──')
for name in names:
    dh = next((t for t in data['tests'] if t['name'] == name and t['source'] == 'docker-hub-direct'), None)
    cg = next((t for t in data['tests'] if t['name'] == name and t['source'] == 'chainguard-direct'), None)
    if dh and cg and dh['size_mb'] > 0:
        reduction = (1 - cg['size_mb'] / dh['size_mb']) * 100
        print(f"  {name:<10} {dh['size_mb']:>8.1f} MB -> {cg['size_mb']:>8.1f} MB ({reduction:+.1f}%)")

PYEOF
    "$RESULTS_FILE"
}

#--- 메인 실행 ---

print_header "ECR Pull Through Cache Performance Test"
echo "  Region:     ${REGION}"
echo "  Account:    ${ACCOUNT_ID}"
echo "  ECR:        ${ECR_REGISTRY}"
echo "  Date:       ${TIMESTAMP}"
echo "  Arch:       $(uname -m)"

check_prerequisites

# 결과 파일 초기화
python3 -c "
import json
data = {
    'metadata': {
        'region': '${REGION}',
        'account': '${ACCOUNT_ID}',
        'timestamp': '${TIMESTAMP}',
        'ec2_arch': '$(uname -m)'
    },
    'tests': []
}
with open('${RESULTS_FILE}', 'w') as f:
    json.dump(data, f, indent=2)
"

# Phase 1: Docker Hub PTC - Cold Cache
print_header "Phase 1: Docker Hub PTC (Cold Cache)"
echo "ECR이 Docker Hub에서 이미지를 처음 가져옵니다 (캐싱 오버헤드 포함)."
for name in nginx python node; do
    measure_pull "$name" "${ECR_REGISTRY}/docker-hub/${DOCKERHUB_IMAGES[$name]}" "docker-hub-ptc-cold"
done

clean_images

# Phase 2: Docker Hub PTC - Warm Cache
print_header "Phase 2: Docker Hub PTC (Warm Cache)"
echo "ECR에 이미 캐시된 이미지를 pull합니다 (같은 리전, 최소 지연)."
for name in nginx python node; do
    measure_pull "$name" "${ECR_REGISTRY}/docker-hub/${DOCKERHUB_IMAGES[$name]}" "docker-hub-ptc-warm"
done

clean_images

# Phase 3: ECR Public PTC
print_header "Phase 3: ECR Public PTC"
echo "ECR Public에서 nginx를 PTC로 pull합니다."
measure_pull "nginx" "${ECR_REGISTRY}/ecr-public/nginx/nginx:latest" "ecr-public-ptc"

clean_images

# Phase 4: Docker Hub Direct (baseline)
print_header "Phase 4: Docker Hub Direct (Baseline)"
echo "Docker Hub에서 직접 pull합니다 (비교 기준)."
for name in nginx python node; do
    measure_pull "$name" "${DOCKERHUB_IMAGES[$name]}" "docker-hub-direct"
done

clean_images

# Phase 5: Chainguard Direct
print_header "Phase 5: Chainguard Direct"
echo "Chainguard Developer 이미지를 직접 pull합니다 (크기/보안 비교)."
for name in nginx python node; do
    measure_pull "$name" "${CHAINGUARD_IMAGES[$name]}" "chainguard-direct"
done

# Phase 6: 보안 스캔 (Trivy)
if command -v trivy &> /dev/null; then
    print_header "Phase 6: 보안 스캔 (Trivy)"
    echo "=== Docker Hub 이미지 CVE ==="
    for name in nginx python node; do
        run_trivy_scan "${DOCKERHUB_IMAGES[$name]}" "Docker Hub ${name}"
    done
    echo ""
    echo "=== Chainguard 이미지 CVE ==="
    for name in nginx python node; do
        run_trivy_scan "${CHAINGUARD_IMAGES[$name]}" "Chainguard ${name}"
    done
else
    echo ""
    echo "[INFO] Trivy 미설치 - 보안 스캔 건너뜀."
    echo "  설치: curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh | sudo sh -s -- -b /usr/local/bin"
fi

# 결과 요약
print_summary

echo ""
echo "결과 파일: ${RESULTS_FILE}"
echo "테스트 완료!"
