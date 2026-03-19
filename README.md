# ECR Pull Through Cache & Chainguard 비교 테스트

ECR Pull Through Cache(PTC)로 Docker Hub / ECR Public / Chainguard 이미지를 캐싱하고, **EC2 · EKS · ECS Fargate** 3개 환경에서 Pull 성능 · 이미지 크기 · 보안(CVE)을 비교 테스트한 프로젝트입니다.

> 상세 테스트 데이터와 분석은 [TEST-RESULTS.md](./TEST-RESULTS.md)를 참조하세요.

---

## 핵심 결과 요약

### Pull 성능: PTC Warm Cache는 Direct Pull 대비 38~82% 빠름

```
[EC2 Docker Pull — nginx 기준]

Docker Hub Direct   ████████████████████████████  5.19s
PTC Cold Cache      ██████████████████████████████████  7.67s  (+48%, 최초 1회 캐싱 비용)
PTC Warm Cache      ████████████████  3.20s  (-38%)

[EKS kubelet Pull — nginx 기준]

Docker Hub Direct   ██████████████████████████████████████████  6.906s
ECR PTC Warm        ███████  1.226s  (-82.2%)
ECR Public PTC      ███████████████  2.701s  (-60.9%)
Chainguard Direct   ████████████████████  3.683s  (-46.7%)
```

| 환경 | PTC Warm Cache 효과 | 핵심 이유 |
|------|:-------------------:|-----------|
| EC2 | **38~68% 빠름** | 서울 ECR(RTT ~1ms) vs Docker Hub(RTT ~150ms) |
| EKS | **82.2% 빠름** | containerd 직접 사용으로 네트워크 지연 차이가 더 극적으로 반영 |
| Fargate | 이미지 크기에 비례 | 로컬 캐시 없이 매번 pull → 크기 최적화 가치가 가장 큼 |

### 이미지 크기: Chainguard는 최대 91% 작음

| 이미지 | Docker Hub | Chainguard | 감소율 |
|--------|:----------:|:----------:|:------:|
| nginx  | 172 MB | **15 MB** | **-91%** |
| python | 138 MB | **63 MB** | **-55%** |
| node   | 212 MB | **153 MB** | **-28%** |

Chainguard가 작은 이유는 **Wolfi OS**(최소 패키지) + **distroless**(셸·패키지매니저 없음) 설계 때문입니다. nginx의 경우 Docker Hub는 ~350개 Debian 패키지를 포함하지만, Chainguard는 nginx 실행에 필요한 ~12개만 포함합니다.

### 보안(CVE): Chainguard는 CVE 0개

| 이미지 | Docker Hub CVE | Chainguard CVE |
|--------|:--------------:|:--------------:|
| nginx  | **156** (HIGH 4) | **0** |
| python | **78** | **0** |
| node   | **108** (CRITICAL 1, HIGH 13) | **0** |

Docker Hub nginx의 156개 CVE 중 nginx 실행에 실제 필요한 패키지의 CVE는 **1개(nghttp2)**뿐이며, 나머지 155개는 Debian base에 기본 포함된 불필요 패키지(libexpat, libheif, coreutils 등)에서 발생합니다.

### ECS Fargate Startup: Chainguard가 42% 빠름

| 이미지 | Startup Time | 차이 |
|--------|:------------:|:----:|
| Docker Hub PTC nginx (172 MB) | **27.9s** | baseline |
| Chainguard nginx (15 MB) | **16.2s** | **-42%** |

Fargate는 로컬 이미지 캐시가 없어 **매 Task마다 pull이 발생**하므로, 이미지 크기 최적화의 가치가 EC2/EKS보다 훨씬 큽니다.

---

## 아키텍처

```
                    [첫 번째 Pull - Cold Cache]

  EC2/EKS/ECS ──pull──▶ ECR (ap-northeast-2) ──pull──▶ Docker Hub / cgr.dev (해외)
       │                      │
       │                      │ 캐싱 저장
       │                      ▼
       │               ECR Repository
       │          (docker-hub/library/nginx)
       │
       │         [두 번째 Pull - Warm Cache]
       │
       └──pull──▶ ECR (ap-northeast-2)  ◀── 같은 리전, RTT ~1ms
                  (이미 캐시된 이미지 반환)
```

PTC의 핵심: **최초 1회만 upstream에서 pull하고, 이후에는 ECR 캐시에서 서빙**. 이미지가 content-addressable(SHA256 다이제스트 기반)이기 때문에, 한 번 캐싱하면 upstream 동기화 없이도 안전합니다.

---

## 권장 전략: 3계층 PTC 구성

```
Layer 1: Docker Hub PTC (docker-hub/)  ─── 기존 호환성 유지 + Rate Limit 회피
Layer 2: ECR Public PTC (ecr-public/)  ─── AWS 공식 이미지, 인증 불필요
Layer 3: Chainguard PTC (chainguard/)  ─── 보안 최우선, CVE 0개 보장 ← 최적
```

### 운영 관점에서 PTC가 중요한 이유

| 시나리오 | Docker Hub Direct | PTC + Chainguard |
|----------|:-----------------:|:----------------:|
| EKS 50노드 동시 스케일아웃 | Rate Limit 초과 → 배포 실패 | ECR 캐시 서빙 → **가용성 보장** |
| Docker Hub 장애 시 | 서비스 배포 불가 | ECR 캐시 계속 서빙 → **장애 격리** |
| 보안 패치 운영 | 월 2~4회 × 3시간 = 6~12시간 | CVE 0개 → **거의 불필요** |
| CVE 감사 대응 | 분기별 8~16시간 | CVE 0개 보고서 자동 → **0시간** |

---

## Quick Start

### Prerequisites

- AWS CLI v2, Docker, python3, bc
- (선택) [Trivy](https://github.com/aquasecurity/trivy) — 보안 스캔
- (선택) [chainctl](https://edu.chainguard.dev/chainguard/administration/how-to-install-chainctl/) — Chainguard PTC 설정

### 1. PTC 규칙 설정

```bash
# Docker Hub + ECR Public (기본)
DOCKERHUB_USERNAME=myuser DOCKERHUB_TOKEN=dckr_pat_xxx ./setup-ptc-rules.sh

# + Chainguard 포함
CHAINGUARD_USERNAME=<token-id> CHAINGUARD_TOKEN=<token> \
  ./setup-ptc-rules.sh --with-chainguard
```

### 2. EC2 성능/보안 테스트

```bash
./test-ptc.sh
```

### 3. ECS Fargate 테스트

```bash
CLUSTER_NAME=my-cluster \
SUBNETS=subnet-xxx,subnet-yyy \
SECURITY_GROUP=sg-xxx \
EXEC_ROLE_ARN=arn:aws:iam::ACCOUNT:role/ecsTaskExecutionRole \
./test-ecs-fargate.sh
```

---

## 마이그레이션 로드맵

| 단계 | 타임라인 | 액션 | 리스크 |
|:----:|----------|------|:------:|
| 1 | 즉시 | Docker Hub PTC + ECR Public PTC 설정 | 낮음 |
| 2 | 1~2주 | Chainguard 이미지로 스테이징 테스트 | 낮음 |
| 3 | 2~4주 | CI/CD에 Trivy 스캔 통합 | 낮음 |
| 4 | 1~2개월 | Chainguard Production으로 운영 마이그레이션 | 중간 |
| 5 | 지속 | ECR Lifecycle Policy로 캐시 자동 정리 | 낮음 |

> Chainguard 이미지에는 셸이 없으므로 `docker exec -it sh`가 불가합니다. 디버깅이 필요하면 `-dev` 태그(예: `cgr.dev/chainguard/nginx:latest-dev`)를 사용하세요.

---

## Project Structure

```
setup-ptc-rules.sh      # PTC 규칙 설정 (Docker Hub, ECR Public, Chainguard)
test-ptc.sh             # EC2 Pull 성능 + Trivy 보안 스캔
test-ecs-fargate.sh     # ECS Fargate Task Startup Time 측정
TEST-RESULTS.md         # 전체 테스트 결과 및 인사이트
test-results.json       # 원본 데이터 (스크립트가 생성, .gitignore 대상)
docs/
├── architecture.md     # 아키텍처 다이어그램 및 컴포넌트 설명
├── decisions/          # ADR (Architecture Decision Records)
└── runbooks/           # 운영 가이드
tools/
├── scripts/            # 유틸리티 스크립트
└── prompts/            # AI 프롬프트 템플릿
```
