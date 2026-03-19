#!/bin/bash
#==============================================================================
# ECS Fargate Pull Through Cache 테스트 스크립트
#
# 사용법:
#   chmod +x test-ecs-fargate.sh
#   ./test-ecs-fargate.sh
#
# 사전 요구사항:
#   - AWS CLI v2 설치 및 인증 설정
#   - python3 설치
#   - 기존 ECS Fargate 클러스터 (CLUSTER_NAME 환경 변수로 지정)
#   - 기존 Fargate 서비스에서 사용하는 서브넷/보안그룹 정보
#   - ECS Task Execution Role에 ECR 접근 권한
#   - CloudWatch Logs 그룹 (/ecs/ptc-test) 생성 필요
#
# 환경 변수 (필수):
#   CLUSTER_NAME  - ECS 클러스터 이름
#   SUBNETS       - 쉼표로 구분된 서브넷 ID (예: "subnet-xxx,subnet-yyy")
#   SECURITY_GROUP - 보안 그룹 ID
#   EXEC_ROLE_ARN  - ECS Task Execution Role ARN
#
# 환경 변수 (선택):
#   REGION        - AWS 리전 (기본: CLI 설정 리전)
#   ACCOUNT_ID    - AWS 계정 ID (기본: 자동 탐지)
#   LOG_GROUP     - CloudWatch Logs 그룹 (기본: /ecs/ptc-test)
#==============================================================================

set -euo pipefail

REGION="${REGION:-$(aws configure get region 2>/dev/null || echo 'ap-northeast-2')}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
LOG_GROUP="${LOG_GROUP:-/ecs/ptc-test}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

#--- 필수 환경 변수 확인 ---

check_required_vars() {
    local missing=0

    if [ -z "${CLUSTER_NAME:-}" ]; then
        echo "[ERROR] CLUSTER_NAME 환경 변수가 필요합니다."
        echo "  사용 가능한 클러스터:"
        aws ecs list-clusters --region "${REGION}" --query 'clusterArns[*]' --output table 2>&1
        missing=1
    fi

    if [ -z "${SUBNETS:-}" ]; then
        echo "[ERROR] SUBNETS 환경 변수가 필요합니다. (예: subnet-xxx,subnet-yyy)"
        missing=1
    fi

    if [ -z "${SECURITY_GROUP:-}" ]; then
        echo "[ERROR] SECURITY_GROUP 환경 변수가 필요합니다. (예: sg-xxx)"
        missing=1
    fi

    if [ -z "${EXEC_ROLE_ARN:-}" ]; then
        echo "[ERROR] EXEC_ROLE_ARN 환경 변수가 필요합니다."
        echo "  예: arn:aws:iam::${ACCOUNT_ID}:role/ecsTaskExecutionRole"
        missing=1
    fi

    if [ $missing -ne 0 ]; then
        echo ""
        echo "사용 예시:"
        echo "  CLUSTER_NAME=my-cluster \\"
        echo "  SUBNETS=subnet-xxx,subnet-yyy \\"
        echo "  SECURITY_GROUP=sg-xxx \\"
        echo "  EXEC_ROLE_ARN=arn:aws:iam::${ACCOUNT_ID}:role/ecsTaskExecutionRole \\"
        echo "  ./test-ecs-fargate.sh"
        exit 1
    fi
}

#--- 함수 ---

print_header() {
    echo ""
    echo "============================================================"
    echo "  $1"
    echo "============================================================"
    echo ""
}

ensure_log_group() {
    echo -n "CloudWatch Logs 그룹 (${LOG_GROUP})... "
    aws logs create-log-group --log-group-name "${LOG_GROUP}" --region "${REGION}" 2>/dev/null && echo "생성됨" || echo "이미 존재"
}

register_task_definition() {
    local family="$1"
    local image="$2"
    local port="$3"
    local log_prefix="$4"

    aws ecs register-task-definition --region "${REGION}" \
        --family "${family}" \
        --requires-compatibilities FARGATE \
        --network-mode awsvpc \
        --cpu 256 --memory 512 \
        --execution-role-arn "${EXEC_ROLE_ARN}" \
        --container-definitions "[{
            \"name\": \"app\",
            \"image\": \"${image}\",
            \"essential\": true,
            \"portMappings\": [{\"containerPort\": ${port}, \"protocol\": \"tcp\"}],
            \"logConfiguration\": {
                \"logDriver\": \"awslogs\",
                \"options\": {
                    \"awslogs-group\": \"${LOG_GROUP}\",
                    \"awslogs-region\": \"${REGION}\",
                    \"awslogs-stream-prefix\": \"${log_prefix}\"
                }
            }
        }]" \
        --query 'taskDefinition.taskDefinitionArn' --output text 2>&1
}

run_and_measure_task() {
    local label="$1"
    local task_def="$2"

    echo "--- ${label} ---"
    echo "  Task Definition: ${task_def}"

    # Task 실행
    local task_arn
    task_arn=$(aws ecs run-task --region "${REGION}" --cluster "${CLUSTER_NAME}" \
        --task-definition "${task_def}" \
        --launch-type FARGATE \
        --network-configuration "awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[${SECURITY_GROUP}],assignPublicIp=DISABLED}" \
        --query 'tasks[0].taskArn' --output text 2>&1)

    if [[ "$task_arn" == *"error"* ]] || [[ "$task_arn" == "None" ]]; then
        echo "  [ERROR] Task 실행 실패: ${task_arn}"
        return 1
    fi

    echo "  Task ARN: ${task_arn}"
    echo "  상태 확인 대기 중..."

    # RUNNING 상태까지 대기 (최대 120초)
    local max_wait=120
    local waited=0
    local status="UNKNOWN"

    while [ $waited -lt $max_wait ]; do
        sleep 5
        waited=$((waited + 5))

        local task_info
        task_info=$(aws ecs describe-tasks --region "${REGION}" --cluster "${CLUSTER_NAME}" \
            --tasks "${task_arn}" \
            --query 'tasks[0].{status:lastStatus,created:createdAt,started:startedAt,stopped:stoppedReason}' \
            --output json 2>&1)

        status=$(echo "$task_info" | python3 -c "import json,sys; print(json.load(sys.stdin)['status'])")

        if [ "$status" = "RUNNING" ] || [ "$status" = "STOPPED" ]; then
            break
        fi

        echo "  [${waited}s] 상태: ${status}"
    done

    # 결과 분석
    local result
    result=$(aws ecs describe-tasks --region "${REGION}" --cluster "${CLUSTER_NAME}" \
        --tasks "${task_arn}" \
        --query 'tasks[0].{status:lastStatus,createdAt:createdAt,startedAt:startedAt,stoppedReason:stoppedReason}' \
        --output json 2>&1)

    echo "$result" | python3 -c "
import json, sys
from datetime import datetime

data = json.load(sys.stdin)
status = data['status']
created = data.get('createdAt')
started = data.get('startedAt')
stopped_reason = data.get('stoppedReason')

if status == 'STOPPED' and stopped_reason:
    print(f'  [FAIL] Task 중지됨: {stopped_reason[:120]}')
elif started and created:
    c = datetime.fromisoformat(created)
    s = datetime.fromisoformat(started)
    startup = (s - c).total_seconds()
    print(f'  Status:   {status}')
    print(f'  Created:  {c.strftime(\"%H:%M:%S.%f\")}')
    print(f'  Started:  {s.strftime(\"%H:%M:%S.%f\")}')
    print(f'  Startup:  {startup:.1f}s')
else:
    print(f'  Status: {status} (started 정보 없음)')
"

    # Task 정리
    echo "  Task 정지 중..."
    aws ecs stop-task --region "${REGION}" --cluster "${CLUSTER_NAME}" \
        --task "${task_arn}" --reason "PTC test complete" > /dev/null 2>&1 || true

    echo ""
}

cleanup_task_definitions() {
    echo "테스트 Task Definition 정리 중..."
    for family in "ptc-test-dockerhub-nginx" "ptc-test-chainguard-nginx" "ptc-test-ecr-public-nginx"; do
        local arn
        arn=$(aws ecs list-task-definitions --family-prefix "${family}" --region "${REGION}" \
            --query 'taskDefinitionArns[-1]' --output text 2>/dev/null || echo "None")
        if [ "$arn" != "None" ] && [ -n "$arn" ]; then
            aws ecs deregister-task-definition --task-definition "${arn}" --region "${REGION}" > /dev/null 2>&1 || true
            echo "  Deregistered: ${family}"
        fi
    done
}

#--- 메인 실행 ---

print_header "ECS Fargate Pull Through Cache Test"
echo "  Region:     ${REGION}"
echo "  Account:    ${ACCOUNT_ID}"
echo "  Date:       $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

check_required_vars

echo "  Cluster:    ${CLUSTER_NAME}"
echo "  Subnets:    ${SUBNETS}"
echo "  SG:         ${SECURITY_GROUP}"
echo ""

# CloudWatch Logs 그룹 확보
ensure_log_group

# Task Definition 등록
print_header "Task Definition 등록"

echo -n "Docker Hub PTC nginx... "
DH_TD=$(register_task_definition "ptc-test-dockerhub-nginx" \
    "${ECR_REGISTRY}/docker-hub/library/nginx:latest" 80 "dh-nginx")
echo "OK (${DH_TD})"

echo -n "Chainguard nginx... "
CG_TD=$(register_task_definition "ptc-test-chainguard-nginx" \
    "cgr.dev/chainguard/nginx:latest" 8080 "cg-nginx")
echo "OK (${CG_TD})"

echo -n "ECR Public PTC nginx... "
EP_TD=$(register_task_definition "ptc-test-ecr-public-nginx" \
    "${ECR_REGISTRY}/ecr-public/nginx/nginx:latest" 80 "ep-nginx")
echo "OK (${EP_TD})"

# Task 실행 및 측정
print_header "Task Startup Time 측정"

echo "각 Task를 순차적으로 실행하여 Startup Time을 측정합니다."
echo "(Fargate ENI 할당 + 이미지 Pull + 컨테이너 시작 시간 포함)"
echo ""

run_and_measure_task "Docker Hub PTC nginx (172 MB)" "ptc-test-dockerhub-nginx"
run_and_measure_task "Chainguard nginx (15 MB)" "ptc-test-chainguard-nginx"
run_and_measure_task "ECR Public PTC nginx" "ptc-test-ecr-public-nginx"

# 정리
print_header "리소스 정리"
cleanup_task_definitions

echo ""
echo "테스트 완료!"
echo ""
echo "참고: Task Definition은 deregister되었지만 INACTIVE 상태로 남습니다."
echo "      CloudWatch Logs 그룹(${LOG_GROUP})은 수동으로 삭제하세요."
