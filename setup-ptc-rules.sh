#!/bin/bash
#==============================================================================
# ECR Pull Through Cache 규칙 설정 스크립트
#
# 사용법:
#   chmod +x setup-ptc-rules.sh
#   ./setup-ptc-rules.sh                    # Docker Hub + ECR Public 설정
#   ./setup-ptc-rules.sh --with-chainguard   # + Chainguard 설정
#
# 사전 요구사항:
#   - AWS CLI v2 설치 및 인증 설정
#   - IAM 권한: ecr:CreatePullThroughCacheRule, secretsmanager:CreateSecret
#   - Docker Hub 인증 시: Docker Hub Access Token 준비
#   - Chainguard 인증 시: chainctl 설치 및 로그인 완료
#
# 환경 변수 (선택):
#   REGION              - AWS 리전 (기본: CLI 설정 리전)
#   DOCKERHUB_USERNAME  - Docker Hub 사용자명 (생략 시 인증 없이 설정)
#   DOCKERHUB_TOKEN     - Docker Hub Access Token
#   CHAINGUARD_USERNAME - Chainguard Pull Token ID
#   CHAINGUARD_TOKEN    - Chainguard Pull Token
#==============================================================================

set -euo pipefail

REGION="${REGION:-$(aws configure get region 2>/dev/null || echo 'ap-northeast-2')}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
WITH_CHAINGUARD=false

if [[ "${1:-}" == "--with-chainguard" ]]; then
    WITH_CHAINGUARD=true
fi

echo "============================================================"
echo "  ECR Pull Through Cache 규칙 설정"
echo "  Region:  ${REGION}"
echo "  Account: ${ACCOUNT_ID}"
echo "============================================================"
echo ""

# 기존 규칙 확인
echo "현재 PTC 규칙:"
aws ecr describe-pull-through-cache-rules --region "${REGION}" \
    --query 'pullThroughCacheRules[*].{prefix:ecrRepositoryPrefix,upstream:upstreamRegistryUrl}' \
    --output table 2>&1 || echo "(없음)"
echo ""

#--- 1. ECR Public PTC ---
echo "--- [1/3] ECR Public PTC 설정 ---"
if aws ecr describe-pull-through-cache-rules --region "${REGION}" \
    --query 'pullThroughCacheRules[?ecrRepositoryPrefix==`ecr-public`].ecrRepositoryPrefix' \
    --output text 2>/dev/null | grep -q "ecr-public"; then
    echo "  이미 설정됨. 건너뜁니다."
else
    aws ecr create-pull-through-cache-rule \
        --ecr-repository-prefix "ecr-public" \
        --upstream-registry-url "public.ecr.aws" \
        --region "${REGION}" 2>&1
    echo "  ECR Public PTC 규칙 생성 완료."
fi
echo ""

#--- 2. Docker Hub PTC ---
echo "--- [2/3] Docker Hub PTC 설정 ---"
if aws ecr describe-pull-through-cache-rules --region "${REGION}" \
    --query 'pullThroughCacheRules[?ecrRepositoryPrefix==`docker-hub`].ecrRepositoryPrefix' \
    --output text 2>/dev/null | grep -q "docker-hub"; then
    echo "  이미 설정됨. 건너뜁니다."
else
    # Docker Hub 인증 설정 (선택)
    CREDENTIAL_ARG=""
    if [ -n "${DOCKERHUB_USERNAME:-}" ] && [ -n "${DOCKERHUB_TOKEN:-}" ]; then
        echo "  Docker Hub 자격증명을 Secrets Manager에 저장합니다..."
        SECRET_ARN=$(aws secretsmanager create-secret \
            --name "ecr-pullthroughcache/docker-hub" \
            --secret-string "{\"username\":\"${DOCKERHUB_USERNAME}\",\"accessToken\":\"${DOCKERHUB_TOKEN}\"}" \
            --region "${REGION}" \
            --query 'ARN' --output text 2>&1)
        echo "  Secret ARN: ${SECRET_ARN}"
        CREDENTIAL_ARG="--credential-arn ${SECRET_ARN}"
    else
        echo "  [INFO] DOCKERHUB_USERNAME/DOCKERHUB_TOKEN 미설정. 인증 없이 PTC 규칙을 생성합니다."
        echo "         인증 없이도 Pull 가능하지만, Rate Limit이 더 엄격합니다 (100 pulls/6h)."
    fi

    # shellcheck disable=SC2086
    aws ecr create-pull-through-cache-rule \
        --ecr-repository-prefix "docker-hub" \
        --upstream-registry-url "registry-1.docker.io" \
        --upstream-registry "docker-hub" \
        ${CREDENTIAL_ARG} \
        --region "${REGION}" 2>&1
    echo "  Docker Hub PTC 규칙 생성 완료."
fi
echo ""

#--- 3. Chainguard PTC (옵션) ---
if [ "$WITH_CHAINGUARD" = true ]; then
    echo "--- [3/3] Chainguard PTC 설정 ---"
    if aws ecr describe-pull-through-cache-rules --region "${REGION}" \
        --query 'pullThroughCacheRules[?ecrRepositoryPrefix==`chainguard`].ecrRepositoryPrefix' \
        --output text 2>/dev/null | grep -q "chainguard"; then
        echo "  이미 설정됨. 건너뜁니다."
    else
        if [ -z "${CHAINGUARD_USERNAME:-}" ] || [ -z "${CHAINGUARD_TOKEN:-}" ]; then
            echo "  [ERROR] Chainguard PTC에는 인증이 필수입니다."
            echo ""
            echo "  Pull Token 발급 방법:"
            echo "    1. chainctl auth login"
            echo "    2. chainctl auth configure-docker --pull-token"
            echo "    3. 출력된 Username과 Password를 환경 변수로 설정:"
            echo "       CHAINGUARD_USERNAME=<token-id>"
            echo "       CHAINGUARD_TOKEN=<pull-token>"
            echo ""
            echo "  또는 직접 실행:"
            echo "    CHAINGUARD_USERNAME=<id> CHAINGUARD_TOKEN=<token> ./setup-ptc-rules.sh --with-chainguard"
            exit 1
        fi

        echo "  Chainguard 자격증명을 Secrets Manager에 저장합니다..."
        CG_SECRET_ARN=$(aws secretsmanager create-secret \
            --name "ecr-pullthroughcache/chainguard" \
            --secret-string "{\"username\":\"${CHAINGUARD_USERNAME}\",\"accessToken\":\"${CHAINGUARD_TOKEN}\"}" \
            --region "${REGION}" \
            --query 'ARN' --output text 2>&1)
        echo "  Secret ARN: ${CG_SECRET_ARN}"

        aws ecr create-pull-through-cache-rule \
            --ecr-repository-prefix "chainguard" \
            --upstream-registry-url "cgr.dev" \
            --upstream-registry "chainguard" \
            --credential-arn "${CG_SECRET_ARN}" \
            --region "${REGION}" 2>&1
        echo "  Chainguard PTC 규칙 생성 완료."
    fi
else
    echo "--- [3/3] Chainguard PTC: --with-chainguard 옵션으로 설정 가능 ---"
fi

echo ""
echo "============================================================"
echo "  설정 완료! 최종 PTC 규칙:"
echo "============================================================"
aws ecr describe-pull-through-cache-rules --region "${REGION}" \
    --query 'pullThroughCacheRules[*].{prefix:ecrRepositoryPrefix,upstream:upstreamRegistryUrl,auth:credentialArn}' \
    --output table 2>&1
echo ""
echo "다음 단계: ./test-ptc.sh 를 실행하여 성능 테스트를 진행하세요."
