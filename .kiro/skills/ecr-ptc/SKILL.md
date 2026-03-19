---
name: ecr-ptc
description: Manage ECR Pull Through Cache rules and test configurations. Use when the user asks about PTC setup, testing, or troubleshooting.
---

## ECR Pull Through Cache Management

### Setup
- Create/validate PTC rules for Docker Hub, ECR Public, Chainguard
- Store credentials in AWS Secrets Manager (`ecr-pullthroughcache/` prefix)
- Configure Repository Creation Templates with scan-on-push

### Testing
- EC2: `docker pull` via PTC, measure cache miss/hit times, image size comparison
- EKS: Pod deployment with PTC-cached images
- ECS: Task definitions using PTC image URIs

### Key Commands
```bash
# PTC 규칙 설정
DOCKERHUB_USERNAME=<user> DOCKERHUB_TOKEN=<token> ./setup-ptc-rules.sh

# EC2 성능/보안 테스트
./test-ptc.sh

# ECS Fargate 테스트
CLUSTER_NAME=<name> SUBNETS=<ids> SECURITY_GROUP=<sg> EXEC_ROLE_ARN=<arn> ./test-ecs-fargate.sh
```

### Image URI Format
- Docker Hub: `<account>.dkr.ecr.<region>.amazonaws.com/docker-hub/library/<image>:<tag>`
- ECR Public: `<account>.dkr.ecr.<region>.amazonaws.com/ecr-public/<image>:<tag>`
- Chainguard: `<account>.dkr.ecr.<region>.amazonaws.com/chainguard/<image>:<tag>`
