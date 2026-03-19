# Architecture

## Overview

ECR Pull Through Cache 테스트 프로젝트는 3개의 테스트 스크립트와 1개의 설정 스크립트로 구성됩니다.
EC2, EKS, ECS Fargate 3개 환경에서 Docker Hub / ECR Public / Chainguard 이미지의 Pull 성능, 크기, 보안(CVE)을 비교합니다.

## Test Architecture Diagram

```
╔══════════════════════════════════════════════════════════════════════════════════════════╗
║                         ECR Pull Through Cache 테스트 아키텍처                            ║
║                         Region: ap-northeast-2 (Seoul)  Account: 061525506239            ║
╚══════════════════════════════════════════════════════════════════════════════════════════╝


  ┌──────────────────────────────── Upstream Registries (해외) ─────────────────────────────┐
  │                                                                                         │
  │   ┌──────────────────┐    ┌──────────────────┐    ┌──────────────────┐                 │
  │   │   Docker Hub      │    │   ECR Public      │    │   Chainguard     │                 │
  │   │ registry-1.       │    │ public.ecr.aws    │    │ cgr.dev          │                 │
  │   │ docker.io         │    │                    │    │                  │                 │
  │   │                    │    │ nginx/nginx       │    │ chainguard/nginx │                 │
  │   │ library/nginx     │    │                    │    │ chainguard/python│                 │
  │   │ library/python    │    └────────┬───────────┘    │ chainguard/node  │                 │
  │   │ library/node      │             │                └────────┬─────────┘                 │
  │   └────────┬───────────┘             │                         │                           │
  └────────────┼─────────────────────────┼─────────────────────────┼───────────────────────────┘
               │                         │                         │
               │ Cold Cache 시           │ Cold Cache 시           │ PTC 미설정
               │ 자동 캐싱               │ 자동 캐싱               │ Direct Pull만 가능
               ▼                         ▼                         │
  ┌──────────────────────────────────────────────────────────┐     │
  │               Amazon ECR (ap-northeast-2)                │     │
  │                                                          │     │
  │   ┌──────────────────────────────────────────────────┐   │     │
  │   │          Pull Through Cache Rules                │   │     │
  │   │                                                  │   │     │
  │   │  docker-hub/*  ◄── registry-1.docker.io          │   │     │
  │   │     + Secrets Manager (Docker Hub Token)         │   │     │
  │   │                                                  │   │     │
  │   │  ecr-public/*  ◄── public.ecr.aws                │   │     │
  │   │     (인증 불필요)                                 │   │     │
  │   │                                                  │   │     │
  │   │  chainguard/*  ◄── cgr.dev  [미설정]              │   │     │
  │   │     + Secrets Manager (Pull Token 필요)          │   │     │
  │   └──────────────────────────────────────────────────┘   │     │
  │                                                          │     │
  │   ┌──────────────────────────────────────────────────┐   │     │
  │   │          Cached Repositories (자동 생성)          │   │     │
  │   │                                                  │   │     │
  │   │  docker-hub/library/nginx:latest      (172 MB)   │   │     │
  │   │  docker-hub/library/python:3.12-slim  (138 MB)   │   │     │
  │   │  docker-hub/library/node:20-slim      (212 MB)   │   │     │
  │   │  ecr-public/nginx/nginx:latest        (172 MB)   │   │     │
  │   └──────────────────────────────────────────────────┘   │     │
  │                                                          │     │
  │   ┌──────────────────────────────────────────────────┐   │     │
  │   │          ECR Basic Scan (Clair 기반)              │   │     │
  │   │          OS 패키지 CVE만 탐지                     │   │     │
  │   └──────────────────────────────────────────────────┘   │     │
  └───────┬──────────────────┬──────────────────┬────────────┘     │
          │                  │                  │                   │
          │ Warm Cache       │ Warm Cache       │ Warm Cache       │
          │                  │                  │                   │
          ▼                  ▼                  ▼                   ▼
  ┌────────────────────────────────────────────────────────────────────────────────────────╗
  │                           테스트 환경 (ap-northeast-2)                                  ║
  │                                                                                        ║
  │  ┌──────────────────────────┐  ┌─────────────────────────────────────────────────────┐ ║
  │  │ EC2 Instance             │  │ EKS Cluster: eksworkshop (v1.33)                    │ ║
  │  │ Graviton ARM64           │  │ Graviton ARM64 x 8 Nodes, containerd 2.1.5         │ ║
  │  │ Docker 25.0.14           │  │                                                     │ ║
  │  │                          │  │  ┌───────────┐ ┌───────────┐ ┌───────────┐          │ ║
  │  │ [test-ptc.sh]            │  │  │ Pod       │ │ Pod       │ │ Pod       │ ···(x8)  │ ║
  │  │ Phase 1: PTC Cold Cache  │  │  │ PTC nginx │ │ ECRPub    │ │ Chainguard│          │ ║
  │  │ Phase 2: PTC Warm Cache  │  │  │ 1.226s    │ │ nginx     │ │ nginx     │          │ ║
  │  │ Phase 3: ECR Public PTC  │  │  │ (-82.2%)  │ │ 2.701s    │ │ 3.683s    │          │ ║
  │  │ Phase 4: Direct Pull     │  │  │           │ │ (-60.9%)  │ │ (-46.7%)  │          │ ║
  │  │ Phase 5: Chainguard Pull │  │  └───────────┘ └───────────┘ └───────────┘          │ ║
  │  │ Phase 6: Trivy Scan      │  │                                                     │ ║
  │  │                          │  │  ┌───────────┐   ┌──────────────────────────────┐   │ ║
  │  │ Results:                 │  │  │ Pod       │   │ containerd 로컬 캐시          │   │ ║
  │  │ → test-results.json      │  │  │ DH Direct │   │ /var/lib/containerd/          │   │ ║
  │  │ → CVE scan output        │  │  │ nginx     │   │ 같은 노드 Pod 간 layer 공유  │   │ ║
  │  │                          │  │  │ 6.906s    │   │ 두번째 Pod부터 pull 시간 ~0s  │   │ ║
  │  │                          │  │  │ (baseline)│   └──────────────────────────────┘   │ ║
  │  └──────────────────────────┘  │  └───────────┘                                      │ ║
  │                                └─────────────────────────────────────────────────────┘ ║
  │                                                                                        ║
  │  ┌────────────────────────────────────────────────────────────────────────────────────┐ ║
  │  │ ECS Fargate Cluster: lab-shop-ecs-fargate                                         │ ║
  │  │ (로컬 캐시 없음 - 매 Task마다 이미지 pull 발생)                                   │ ║
  │  │                                                                                    │ ║
  │  │  ┌────────────────────────┐     ┌────────────────────────┐                         │ ║
  │  │  │ Task: DH PTC nginx    │     │ Task: Chainguard nginx │                         │ ║
  │  │  │ 172MB → Startup 27.9s │     │ 15MB → Startup 16.2s  │                         │ ║
  │  │  │ (ENI + Pull + Start)  │     │ (-42% faster)          │                         │ ║
  │  │  └────────────────────────┘     └────────────────────────┘                         │ ║
  │  └────────────────────────────────────────────────────────────────────────────────────┘ ║
  └════════════════════════════════════════════════════════════════════════════════════════╝


╔══════════════════════════════════════════════════════════════════════════════════════════╗
║                               테스트 결과 핵심 수치                                       ║
╠══════════════════════════════════════════════════════════════════════════════════════════╣
║                                                                                          ║
║  [EC2 Pull 성능]                  [EKS Pull 성능 (kubelet)]   [ECS Fargate Startup]      ║
║                                                                                          ║
║  Direct    ████████████ 5.19s     Direct    ██████████ 6.906s  DH PTC ██████████ 27.9s   ║
║  PTC Cold  ██████████████ 7.67s   ECR PTC   ██ 1.226s (-82%)  Chainguard ██████ 16.2s   ║
║  PTC Warm  ██████ 3.20s (-38%)    ECR Pub   ████ 2.701s(-61%)             (-42%)         ║
║                                   Chainguard █████ 3.683s(-47%)                           ║
║                                                                                          ║
║  [이미지 크기]                    [보안 CVE (Trivy)]                                      ║
║                                                                                          ║
║  Docker Hub        Chainguard     Docker Hub          Chainguard                          ║
║  nginx  ████ 172MB █ 15MB (-91%)  nginx  ████ 156 CVE  0 CVE                             ║
║  python ███ 138MB  ██ 63MB (-55%) python ██ 78 CVE     0 CVE                             ║
║  node   █████ 212MB ███ 153MB(-28%) node ███ 108 CVE   0 CVE                             ║
║                                                                                          ║
║  [환경별 이미지 캐싱 동작 비교]                                                           ║
║  ┌──────────┬──────────────────┬──────────────────────────────────────────────┐           ║
║  │ 환경     │ 로컬 캐시        │ PTC 효과                                     │           ║
║  ├──────────┼──────────────────┼──────────────────────────────────────────────┤           ║
║  │ EC2      │ O (영구)         │ Warm Cache 38~68% 빠름, 로컬 재사용 가능     │           ║
║  │ EKS Node │ O (노드 수명)    │ Warm Cache 82% 빠름, 노드 내 Pod layer 공유  │           ║
║  │ Fargate  │ X (매번 pull)    │ 이미지 크기 직접 영향, Chainguard 42% 빠름   │           ║
║  └──────────┴──────────────────┴──────────────────────────────────────────────┘           ║
╚══════════════════════════════════════════════════════════════════════════════════════════╝


╔══════════════════════════════════════════════════════════════════════════════════════════╗
║                               데이터 흐름 (스크립트별)                                    ║
╠══════════════════════════════════════════════════════════════════════════════════════════╣
║                                                                                          ║
║  setup-ptc-rules.sh ──→ ECR PTC Rules + Secrets Manager                                  ║
║                                                                                          ║
║  test-ptc.sh        ──→ docker pull (6 phases) ──→ test-results.json                     ║
║                     ──→ trivy scan ──→ CVE 요약                                          ║
║                                                                                          ║
║  test-ecs-fargate.sh──→ ECS Task Definitions (임시) ──→ Fargate Tasks (측정 후 정지)     ║
║                     ──→ CloudWatch Logs (/ecs/ptc-test, 임시)                            ║
║                                                                                          ║
║  EKS 테스트 (kubectl) → ptc-test namespace에 4개 Pod 배포                                ║
║                       → kubelet 이벤트에서 Pull Time 수집                                ║
║                       → namespace 삭제로 정리                                            ║
║                                                                                          ║
║  모든 결과 ──→ TEST-RESULTS.md (인사이트 포함 최종 문서)                                  ║
╚══════════════════════════════════════════════════════════════════════════════════════════╝
```

## Components

### setup-ptc-rules.sh
- ECR Pull Through Cache 규칙 설정
- Docker Hub, ECR Public, Chainguard (옵션) 지원
- Secrets Manager에 자격증명 저장

### test-ptc.sh
- EC2 환경에서 Pull 성능 측정 (Cold/Warm Cache, Direct, Chainguard)
- Chainguard 이미지 크기 비교
- Trivy 보안 스캔 (설치 시)
- 결과를 test-results.json에 저장

### test-ecs-fargate.sh
- ECS Fargate Task Startup Time 측정
- Docker Hub PTC vs Chainguard vs ECR Public 비교
- Task Definition 자동 등록/정리

### EKS 테스트 (kubectl 수동)
- ptc-test namespace에 4개 Pod 동시 배포
- kubelet 이벤트(`kubectl describe pod`)에서 Image Pull Time 수집
- 소스별 비교: ECR PTC, ECR Public PTC, Chainguard Direct, Docker Hub Direct
- 테스트 후 namespace 삭제로 정리

## AWS Resources Used

| Service | 용도 | 영구/임시 |
|---------|------|-----------|
| ECR Pull Through Cache Rules | PTC 규칙 | 영구 (수동 삭제) |
| ECR Repositories | 캐시 이미지 저장 | PTC에 의해 자동 생성 |
| Secrets Manager | Docker Hub/Chainguard 자격증명 | 영구 |
| EKS Namespace (ptc-test) | Pod 테스트 | 테스트 후 삭제 |
| ECS Task Definitions | Fargate 테스트 | 테스트 후 deregister |
| CloudWatch Logs | Fargate 로그 | 테스트 후 삭제 |
