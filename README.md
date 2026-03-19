# ECR Pull Through Cache & Chainguard Test

ECR Pull Through Cache(Docker Hub, ECR Public)와 Chainguard Registry Pull Through Cache 기능을 설정하고 테스트하는 프로젝트입니다.

## Quick Start

```bash
# 1. PTC 규칙 설정
DOCKERHUB_USERNAME=myuser DOCKERHUB_TOKEN=dckr_pat_xxx ./setup-ptc-rules.sh

# 2. EC2 성능/보안 테스트
./test-ptc.sh

# 3. ECS Fargate 테스트 (선택)
CLUSTER_NAME=my-cluster \
SUBNETS=subnet-xxx,subnet-yyy \
SECURITY_GROUP=sg-xxx \
EXEC_ROLE_ARN=arn:aws:iam::ACCOUNT:role/ecsTaskExecutionRole \
./test-ecs-fargate.sh
```

## Prerequisites

- AWS CLI v2
- Docker
- python3, bc
- (선택) Trivy - 보안 스캔용
- (선택) chainctl - Chainguard PTC 설정용

## Results

테스트 결과는 [TEST-RESULTS.md](./TEST-RESULTS.md)에 정리되어 있습니다.

## Project Structure

```
setup-ptc-rules.sh     # PTC 규칙 설정
test-ptc.sh            # EC2 성능/보안 테스트
test-ecs-fargate.sh    # ECS Fargate 테스트
TEST-RESULTS.md        # 테스트 결과 및 인사이트
test-results.json      # 원본 데이터
docs/
├── architecture.md    # 아키텍처 문서
├── decisions/         # ADR (Architecture Decision Records)
└── runbooks/          # 운영 가이드
tools/
├── scripts/           # 유틸리티 스크립트
└── prompts/           # AI 프롬프트 템플릿
```
