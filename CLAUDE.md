# ECR Pull Through Cache Test Project

## Project Overview
ECR Pull Through Cache(Docker Hub, ECR Public)와 Chainguard Registry Pull Through Cache 기능을 설정하고, EC2/EKS/ECS 환경에서 테스트하여 성능/비용/보안 관점에서 결과를 정리하는 프로젝트입니다.

## Tech Stack
- **Shell**: Bash 스크립트 (테스트 자동화)
- **AWS CLI**: ECR, ECS, Secrets Manager, CloudWatch Logs 조작
- **Docker**: 컨테이너 이미지 Pull/관리
- **Trivy**: 컨테이너 이미지 보안 스캔
- **Python3**: JSON 데이터 처리 (인라인 스크립트)

## Project Structure
```
ecr-pull-through-cache/
├── CLAUDE.md              # 이 파일 - 프로젝트 컨텍스트
├── README.md              # 프로젝트 소개 및 Quick Start
├── TEST-RESULTS.md        # 테스트 결과 및 인사이트
├── setup-ptc-rules.sh     # PTC 규칙 설정 스크립트
├── test-ptc.sh            # EC2 성능/보안 테스트 스크립트
├── test-ecs-fargate.sh    # ECS Fargate Startup 테스트 스크립트
├── test-results.json      # 원본 테스트 데이터
├── docs/
│   ├── architecture.md    # 아키텍처 문서
│   ├── decisions/         # ADR (Architecture Decision Records)
│   └── runbooks/          # 운영 가이드
├── tools/
│   ├── scripts/           # 유틸리티 스크립트
│   └── prompts/           # AI 프롬프트 템플릿
└── .claude/
    ├── hooks/             # Claude Code 훅
    └── skills/            # Claude Code 스킬
```

## Key Commands
```bash
# PTC 규칙 설정 (최초 1회)
./setup-ptc-rules.sh
./setup-ptc-rules.sh --with-chainguard   # Chainguard 포함

# EC2 성능/보안 테스트
./test-ptc.sh

# ECS Fargate 테스트
CLUSTER_NAME=<name> SUBNETS=<ids> SECURITY_GROUP=<sg> EXEC_ROLE_ARN=<arn> ./test-ecs-fargate.sh
```

## Conventions
- 스크립트는 `set -euo pipefail`로 시작
- 환경 변수로 설정 가능하게 하되 합리적 기본값 제공
- 다른 AWS 계정에서 재현 가능하도록 하드코딩된 값 최소화
- 결과 데이터는 JSON으로 저장, 요약은 Markdown으로 작성
- AWS 리전은 `REGION` 환경 변수 또는 CLI 기본 설정 사용

## Auto-Sync Rules
- 새 스크립트 추가 시 → CLAUDE.md의 Project Structure 업데이트
- 새 테스트 결과 생성 시 → TEST-RESULTS.md 업데이트
- 아키텍처 변경 시 → docs/architecture.md 업데이트
