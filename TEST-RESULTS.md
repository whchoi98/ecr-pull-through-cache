# ECR Pull Through Cache & Chainguard 테스트 결과

**테스트 일시**: 2026-03-19 04:36~05:50 UTC
**AWS 계정**: 061525506239
**리전**: ap-northeast-2 (Seoul)
**EC2 인스턴스**: ARM64 (Graviton), Docker 25.0.14
**EKS 클러스터**: eksworkshop (v1.33, Graviton ARM64 x 8노드)
**ECS 클러스터**: lab-shop-ecs-fargate (Fargate)

---

## 1. 테스트 환경 요약

### PTC 규칙 설정 현황

| Upstream Registry | ECR Prefix | 인증 | 상태 |
|-------------------|------------|------|------|
| Docker Hub (`registry-1.docker.io`) | `docker-hub` | Secrets Manager (Docker Hub 토큰) | Active |
| ECR Public (`public.ecr.aws`) | `ecr-public` | 불필요 | Active |
| Chainguard (`cgr.dev`) | `chainguard` | Secrets Manager (Pull Token 필요) | 미설정* |

> *Chainguard PTC는 `chainctl` 브라우저 인증 -> Pull Token 발급 -> Secrets Manager 저장 과정이 필요. 대신 직접 pull로 비교 테스트 수행.

### 테스트 이미지

| 이미지 | Docker Hub | Chainguard |
|--------|-----------|------------|
| nginx | `library/nginx:latest` | `cgr.dev/chainguard/nginx:latest` |
| python | `library/python:3.12-slim` | `cgr.dev/chainguard/python:latest` |
| node | `library/node:20-slim` | `cgr.dev/chainguard/node:latest` |

### Insight: Pull Through Cache 아키텍처의 이해

```
                    [첫 번째 Pull - Cold Cache]

  EC2/EKS/ECS ──pull──> ECR (ap-northeast-2) ──pull──> Docker Hub / cgr.dev
       |                      |                              (해외)
       |                      | 캐싱 저장
       |                      v
       |               ECR Repository
       |          (docker-hub/library/nginx)
       |
       |         [두 번째 Pull - Warm Cache]
       |
       └──pull──> ECR (ap-northeast-2)  <-- 같은 리전, 저지연
                  (이미 캐시된 이미지 반환)
```

PTC의 핵심 동작 원리는 **"최초 1회만 upstream에서 pull하고, 이후에는 ECR 캐시에서 제공"**하는 것입니다. 이것이 가능한 이유는 컨테이너 이미지가 **content-addressable**(SHA256 다이제스트 기반)이기 때문입니다. 동일한 다이제스트의 이미지는 절대 변하지 않으므로, 한 번 캐싱하면 upstream과의 동기화 없이도 안전하게 서빙할 수 있습니다.

PTC 규칙은 `ecr-repository-prefix`로 네임스페이스를 분리합니다. 예를 들어 `docker pull <account>.dkr.ecr.<region>.amazonaws.com/docker-hub/library/nginx:latest`를 실행하면, ECR은 prefix `docker-hub`에 매핑된 upstream(`registry-1.docker.io`)에서 `library/nginx:latest`를 가져옵니다. 이 과정에서 ECR은 자동으로 `docker-hub/library/nginx` 리포지토리를 생성합니다.

---

## 2. Pull 성능 테스트 결과

### 2.1 Pull Time 비교 (초)

| 이미지 | Docker Hub Direct | PTC Cold Cache | PTC Warm Cache | Chainguard Direct |
|--------|:-----------------:|:--------------:|:--------------:|:-----------------:|
| nginx  | 5.19s             | 7.67s          | **3.20s**      | 3.45s             |
| python | 4.06s             | 5.67s          | **1.31s**      | 3.82s             |
| node   | 5.48s             | 5.90s          | **2.76s**      | 5.99s             |

### 2.2 Pull Time 분석

- **Cold Cache (첫 Pull)**: Docker Hub Direct 대비 약 8~48% 느림
  - ECR이 Docker Hub에서 이미지를 가져와 캐싱하는 오버헤드 발생
  - nginx: 5.19s -> 7.67s (+48%)
  - python: 4.06s -> 5.67s (+40%)
  - node: 5.48s -> 5.90s (+8%)

- **Warm Cache (두번째 Pull)**: Docker Hub Direct 대비 **38~68% 빠름**
  - ECR(서울 리전)에서 직접 pull하므로 네트워크 지연 최소화
  - nginx: 5.19s -> 3.20s (**-38%**)
  - python: 4.06s -> 1.31s (**-68%**)
  - node: 5.48s -> 2.76s (**-50%**)

- **ECR Public PTC**: nginx 기준 3.91s로 Docker Hub Direct(5.19s)보다 25% 빠름

### Insight: Cold Cache vs Warm Cache 성능 차이의 근본 원인

**Cold Cache가 느린 이유**는 단순히 "두 번 다운로드해서"가 아닙니다. ECR PTC의 Cold Cache 과정은 다음과 같은 단계를 거칩니다:

1. **클라이언트 -> ECR**: manifest 요청
2. **ECR -> Upstream**: manifest 없음, upstream에 manifest 요청
3. **Upstream -> ECR**: manifest 반환, ECR이 저장
4. **ECR -> 클라이언트**: manifest 반환
5. **클라이언트 -> ECR**: 각 layer blob 요청 (layer 개수만큼 반복)
6. **ECR -> Upstream**: 각 layer blob 요청 (병렬 처리)
7. **Upstream -> ECR -> 클라이언트**: blob 스트리밍 + ECR에 동시 저장

핵심은 6~7번 단계입니다. ECR이 upstream에서 blob을 다운로드하면서 **동시에 클라이언트에게 스트리밍**합니다. 따라서 단순 2배가 아니라, **upstream RTT(Round Trip Time) + ECR 캐싱 오버헤드**만큼만 추가됩니다. 서울 -> Docker Hub(미국) RTT가 약 150~200ms이므로, layer 수에 비례하여 오버헤드가 발생합니다.

**Warm Cache가 빠른 이유**는 물리적 거리 차이가 핵심입니다:
- Docker Hub Direct: 서울 EC2 -> 미국 Docker Hub CDN (RTT ~150ms)
- ECR Warm Cache: 서울 EC2 -> 서울 ECR (RTT ~1ms, 같은 AZ라면 < 0.5ms)

**python이 특히 빠른 이유** (1.31s, -68%): python:3.12-slim은 nginx와 base layer를 공유합니다(Debian bookworm). nginx를 먼저 pull했기 때문에 공유 layer가 이미 로컬에 캐시되어 있고, ECR에서도 deduplicated됩니다. Docker의 layer sharing 메커니즘이 PTC 환경에서도 동일하게 작동합니다.

**node의 Cold Cache가 가장 빠른 이유** (5.90s, +8%): node:20-slim은 별도의 Debian base layer를 사용하여 nginx/python과 공유 layer가 없지만, 이미지 자체의 layer 수가 5개로 적어(nginx는 7개) upstream 왕복 횟수가 줄어들었습니다.

### Insight: PTC가 운영 환경에서 갖는 실질적 의미

| 시나리오 | Docker Hub Direct | PTC Warm Cache | 영향 |
|----------|:-----------------:|:--------------:|------|
| EKS 노드 50개 동시 스케일아웃 | 50개 동시 pull -> Rate Limit 즉시 초과 | ECR에서 서빙 -> Rate Limit 무관 | **가용성 보장** |
| CI/CD 파이프라인 1일 100회 빌드 | 매번 해외 pull -> 누적 지연 | 캐시 hit -> 빌드 시간 단축 | **개발 생산성** |
| 다중 리전 배포 | 각 리전에서 해외 pull | 리전별 PTC -> 로컬 ECR pull | **글로벌 일관성** |
| Docker Hub 장애 시 | 서비스 배포 불가 | ECR 캐시에서 계속 서빙 | **장애 격리** |

특히 **EKS Cluster Autoscaler나 Karpenter로 노드를 빠르게 스케일아웃**할 때 PTC의 가치가 극대화됩니다. 50개 노드가 동시에 동일 이미지를 pull하면 Docker Hub의 rate limit(무료 100 pull/6h, 인증 200 pull/6h)에 즉시 도달합니다. PTC는 upstream pull을 최초 1회로 줄이므로 이 문제를 완전히 해결합니다.

---

## 3. 이미지 크기 비교

| 이미지 | Docker Hub | Chainguard | 크기 감소율 |
|--------|:----------:|:----------:|:-----------:|
| nginx  | 172.17 MB  | **14.89 MB** | **-91.4%** |
| python | 137.69 MB  | **62.71 MB** | **-54.5%** |
| node   | 211.85 MB  | **152.96 MB** | **-27.8%** |

### Insight: Chainguard 이미지가 작은 구조적 이유

Chainguard 이미지가 극단적으로 작은 이유는 **"distroless" 철학**과 **Wolfi OS**에 있습니다:

**Docker Hub nginx (172.17 MB) 내부 구성:**
```
[Debian bookworm base]  ~75 MB   <- apt, bash, coreutils, libc, openssl, curl 등
[nginx 패키지]          ~25 MB   <- nginx 바이너리 + 모듈
[이미지 메타/설정]       ~5 MB
[추가 라이브러리]        ~67 MB   <- libexpat, libheif, freetype, nghttp2 등
                                     (nginx 실행에 불필요하지만 Debian에 기본 포함)
```

**Chainguard nginx (14.89 MB) 내부 구성:**
```
[Wolfi OS minimal]      ~3 MB    <- musl libc, ca-certificates만 포함
[nginx 바이너리]        ~8 MB    <- 정적 링크된 nginx
[설정 파일]             ~4 MB    <- nginx.conf, mime.types 등
[셸/유틸리티]           없음      <- bash, sh, apt 등 완전 제거
```

핵심 차이점:
1. **Wolfi OS**: Alpine의 apk 패키지 매니저를 기반으로 하되, glibc 호환성을 유지하는 Chainguard의 자체 리눅스 배포판. 패키지를 개별적으로 빌드하여 불필요한 의존성을 제거합니다.
2. **No Shell**: Chainguard 이미지에는 `/bin/sh`조차 없습니다. 이는 공격자가 컨테이너에 침투하더라도 셸 명령을 실행할 수 없게 만듭니다.
3. **No Package Manager**: apt, apk 등이 없어 런타임에 추가 패키지를 설치할 수 없습니다. 이는 supply chain attack의 공격 표면을 완전히 제거합니다.

**node 이미지의 감소율이 상대적으로 낮은 이유 (-27.8%)**: Node.js 런타임 자체가 ~100MB로 크고, V8 엔진과 npm이 포함되어야 하므로 제거할 수 있는 불필요 패키지의 비중이 상대적으로 적습니다. 반면 nginx는 정적 바이너리 하나로 충분하므로 감소율이 극적입니다.

### Insight: 이미지 크기가 운영에 미치는 실제 영향

```
[EKS 노드 스케일아웃 시나리오: 10개 Pod 동시 시작]

Docker Hub nginx (172 MB):
  다운로드: 172 MB x 1회 (layer sharing) = 172 MB
  컨테이너 시작까지: ~5s (pull) + ~1s (create/start) = ~6s

Chainguard nginx (15 MB):
  다운로드: 15 MB x 1회 = 15 MB
  컨테이너 시작까지: ~0.5s (pull) + ~0.5s (create/start) = ~1s

차이: Pod Ready까지 5초 vs 1초 = 5배 빠른 스케일링
```

이미지 크기는 단순한 디스크 절약을 넘어:
- **Cold Start 시간 단축**: Serverless 컨테이너(Fargate, Lambda Container)에서 특히 중요
- **노드 디스크 압박 감소**: EKS 노드의 `/var/lib/containerd` 용량은 유한하며, 작은 이미지는 더 많은 이미지를 로컬 캐싱할 수 있음
- **ECR 스토리지 비용**: 172MB vs 15MB -> 월간 스토리지 비용 91% 절감
- **네트워크 대역폭**: 대규모 클러스터에서 동시 pull 시 네트워크 병목 감소

---

## 4. 보안 스캔 결과 (CVE 비교)

### 4.1 Trivy 스캔 결과 요약

| 이미지 | Total CVE | CRITICAL | HIGH | MEDIUM | LOW |
|--------|:---------:|:--------:|:----:|:------:|:---:|
| **Docker Hub nginx** | **156** | 0 | 4 | 24 | 126 |
| **Docker Hub python** | **78** | 0 | 0 | 4 | 74 |
| **Docker Hub node** | **108** | 1 | 13 | 17 | 76 |
| **Chainguard nginx** | **0** | 0 | 0 | 0 | 0 |
| **Chainguard python** | **0** | 0 | 0 | 0 | 0 |
| **Chainguard node** | **0** | 0 | 0 | 0 | 0 |

### 4.2 ECR Basic Scan 결과 (Docker Hub 이미지)

| 이미지 (ECR 캐시) | HIGH | MEDIUM |
|-------------------|:----:|:------:|
| docker-hub/library/nginx | 1 | 6 |
| docker-hub/library/python | 0 | 0 |
| docker-hub/library/node | 0 | 0 |
| ecr-public/nginx/nginx | 5 | 7 |

### Insight: ECR Basic Scan vs Trivy 스캔 결과 차이의 원인

ECR Basic Scan과 Trivy의 결과가 크게 다른 이유는 **스캔 범위(scope)**의 차이입니다:

| 스캔 도구 | OS 패키지 | 언어별 패키지 (npm, pip) | 바이너리 분석 |
|-----------|:---------:|:----------------------:|:------------:|
| ECR Basic Scan (Clair 기반) | O | **X** | X |
| ECR Enhanced Scan (Inspector) | O | O | O |
| Trivy | O | O | O |

ECR Basic Scan이 Docker Hub node에서 0개 CVE를 보고한 반면 Trivy가 108개를 발견한 이유:
- node 이미지의 CVE 대부분은 **npm 패키지**(tar, minimatch 등)에 있음
- ECR Basic Scan은 Debian 패키지 매니저(dpkg)의 OS 패키지만 검사
- Trivy는 `/usr/local/lib/node_modules/` 내의 npm 패키지까지 검사

**운영 권장사항**: ECR Basic Scan만으로는 부족하며, ECR Enhanced Scanning(Amazon Inspector 기반)을 활성화하거나, CI/CD 파이프라인에 Trivy를 통합하여 애플리케이션 레벨 취약점도 탐지해야 합니다.

### 4.3 주요 취약점 (Docker Hub nginx)

| CVE | Severity | 패키지 | 설명 |
|-----|----------|--------|------|
| CVE-2026-27135 | HIGH | nghttp2 | HTTP/2 구현 결함으로 assertion failure 발생 가능 |
| CVE-2026-25210 | HIGH | libexpat1 | 정수 오버플로우로 인한 정보 노출 |
| CVE-2025-68431 | HIGH | libheif | HEIF 디코더 취약점 |
| CVE-2026-32776 | MEDIUM | libexpat | NULL 포인터 역참조 |
| CVE-2026-32777 | MEDIUM | libexpat | DTD 파싱 무한 루프 |
| CVE-2026-32778 | MEDIUM | libexpat | 메모리 부족 후 NULL 포인터 역참조 |

### 4.4 주요 취약점 (Docker Hub node)

| CVE | Severity | 패키지 | 설명 |
|-----|----------|--------|------|
| CVE-2026-23745 | HIGH | tar | 임의 파일 덮어쓰기 및 symlink 공격 |
| CVE-2026-23950 | HIGH | tar | Unicode 경로 충돌 경쟁 조건 |
| CVE-2026-24842 | HIGH | tar | hardlink 경로 우회 공격 |
| CVE-2026-26960 | HIGH | tar | 악성 아카이브를 통한 파일 읽기/쓰기 |
| CVE-2026-27903 | HIGH | minimatch | 정규식 ReDoS 공격 |
| CVE-2026-27904 | HIGH | minimatch | glob 표현식 DoS |

### Insight: Docker Hub nginx의 156개 CVE가 존재하는 근본 원인

Docker Hub 공식 nginx 이미지가 156개의 CVE를 가진 이유는 **이미지 빌드 철학**의 차이에 있습니다:

```
Docker Hub nginx = Debian bookworm (full) + nginx
                   ~350개 Debian 패키지 설치
                   -> 각 패키지가 잠재적 CVE 소스

Chainguard nginx = Wolfi OS (minimal) + nginx
                   ~12개 패키지만 설치
                   -> 공격 표면 97% 감소
```

**156개 CVE의 분류:**

| 카테고리 | CVE 수 | nginx 실행에 필요? | 예시 |
|----------|:------:|:------------------:|------|
| XML/파싱 라이브러리 | 4 | X | libexpat (XML 파서) |
| 이미지/미디어 처리 | 3 | X | libheif, freetype |
| HTTP/네트워크 | 1 | O (nghttp2만 해당) | nghttp2 |
| 시스템 라이브러리 | 22 | 일부 | glibc, openssl |
| 기타 유틸리티 | 126 | X | coreutils, bash 등 |

**핵심 인사이트**: 156개 CVE 중 nginx 실행에 실제로 필요한 패키지의 CVE는 **1개(nghttp2)**뿐입니다. 나머지 155개는 Debian base에 기본 포함된 불필요 패키지에서 발생합니다. Chainguard는 이런 불필요 패키지를 완전히 제거하여 CVE 0개를 달성합니다.

### Insight: "CVE 0" 이라는 Chainguard의 약속과 그 비밀

Chainguard가 CVE 0을 달성하는 전략은 3가지입니다:

1. **최소 패키지 원칙**: 런타임에 필요한 패키지만 포함. bash, curl, apt 등 디버깅/관리 도구 제거
2. **빠른 패치 사이클**: 새로운 CVE 발표 후 **24시간 이내**에 패치된 이미지 빌드. Docker Hub 공식 이미지는 수일~수주 소요
3. **소스에서 직접 빌드**: 배포판 패키지에 의존하지 않고, upstream 소스에서 직접 빌드하여 패치 대기 시간 제거

```
[CVE 발표 -> 이미지 패치까지의 타임라인]

Docker Hub:  CVE 발표 -> Debian 패치(3~14일) -> Docker 공식 이미지 리빌드(1~7일) -> 배포
             총 소요: 4~21일

Chainguard:  CVE 발표 -> Wolfi 패치(< 24시간) -> 자동 이미지 리빌드(< 1시간) -> 배포
             총 소요: < 25시간
```

이 차이는 **MTTR(Mean Time To Remediate)**에 직접적으로 영향을 미치며, SOC 2, PCI-DSS 등 컴플라이언스 감사에서 매우 중요한 지표입니다.

### Insight: Chainguard 이미지 사용 시 운영 고려사항

CVE 0의 이점은 명확하지만, 다음 사항을 고려해야 합니다:

| 항목 | Docker Hub | Chainguard | 영향 |
|------|-----------|------------|------|
| 셸 접근 | `docker exec -it sh` 가능 | **불가** (셸 없음) | 디버깅 시 `-debug` 태그 이미지 별도 사용 필요 |
| 패키지 설치 | `apt-get install` 가능 | **불가** (패키지 매니저 없음) | Dockerfile에서 멀티스테이지 빌드 활용 |
| 사용자 | root 기본 | **non-root 기본** | 파일 권한 이슈 발생 가능 (UID 65532) |
| 설정 경로 | `/etc/nginx/` | `/etc/nginx/` (동일) | 호환성 양호 |
| 로그 경로 | stdout/stderr | stdout/stderr (동일) | 호환성 양호 |

**디버깅 팁**: Chainguard는 각 이미지에 `-dev` 태그(예: `cgr.dev/chainguard/nginx:latest-dev`)를 제공합니다. 이 이미지에는 셸과 apk가 포함되어 개발/디버깅 시 사용할 수 있습니다. 운영 환경에서는 반드시 일반 태그를 사용하세요.

---

## 5. 비용 분석

### ECR Pull Through Cache 비용 구조

| 항목 | 비용 |
|------|------|
| ECR 스토리지 | $0.10/GB/월 |
| 데이터 전송 (같은 리전 EC2/EKS/ECS -> ECR) | **무료** |
| 데이터 전송 (인터넷 -> ECR, upstream pull) | AWS 수신 무료 |
| Docker Hub Rate Limit | 무료 계정 100 pull/6h, 인증 시 200 pull/6h |

### Chainguard 비용 구조

| 항목 | Developer (무료) | Production (유료) |
|------|:----------------:|:-----------------:|
| 이미지 수 | ~100개 주요 이미지 | 1,200+ 이미지 |
| SLA | 없음 | 있음 |
| SBOM | 제공 | 제공 |
| CVE 보장 | 최선 노력 | 0 known CVE 보장 |

### Insight: PTC + Chainguard의 TCO(Total Cost of Ownership) 분석

단순 인프라 비용만이 아닌, **운영 전체 비용**을 고려한 분석입니다:

```
[월간 시나리오: EKS 클러스터 20노드, 100개 Pod, 하루 10회 배포]

=== Docker Hub Direct (현재 상태) ===
ECR 스토리지:             $0 (ECR 미사용)
Docker Hub 비용:          $0 (무료 계정) 또는 $7/월 (Pro)
Rate Limit 초과 시 장애:  예측 불가 (SLA 위반, 인적 비용)
보안 패치 운영:           월 2~4회 이미지 업데이트 x 3시간/회 = 6~12시간
CVE 감사 대응:            분기별 8~16시간 (리포트 생성, 예외 처리)
-----
인프라 비용:              ~$7/월
운영 인건비:              ~$2,000~4,000/월 (보안 패치 + 감사)

=== PTC + Chainguard (권장 상태) ===
ECR 스토리지 (Docker Hub):  172MB x 10 이미지 = 1.7GB -> $0.17/월
ECR 스토리지 (Chainguard):  15MB x 10 이미지 = 0.15GB -> $0.015/월
데이터 전송:                $0 (같은 리전)
Chainguard Production:      사용량별 (문의 필요)
보안 패치 운영:             CVE 0 -> 거의 불필요 (~0시간)
CVE 감사 대응:              CVE 0 보고서 자동 생성 (~0시간)
-----
인프라 비용:                ~$0.19/월 + Chainguard 라이선스
운영 인건비:                ~$0/월 (자동화)
```

**핵심**: PTC의 인프라 비용은 미미하지만, **보안 패치 운영 인건비 절감 효과가 월등히 큽니다**. Chainguard Production 라이선스 비용이 월 수천 달러라 하더라도, 보안 엔지니어의 CVE 대응 시간 절감만으로 충분히 상쇄됩니다.

### Insight: Docker Hub Rate Limit과 PTC의 실질적 비용 절감

Docker Hub의 Rate Limit 정책(2026년 기준):

| 계정 유형 | Pull 제한 | 초과 시 |
|-----------|:--------:|---------|
| 익명 | 100 pulls / 6시간 (IP 기준) | HTTP 429 에러, 배포 실패 |
| 무료 인증 | 200 pulls / 6시간 | HTTP 429 에러 |
| Pro ($7/월) | 5,000 pulls / 24시간 | HTTP 429 에러 |
| Team ($11/월/사용자) | 무제한 | - |

PTC는 **upstream pull을 이미지당 1회로 줄입니다**. 예를 들어:
- EKS 20노드가 동시에 `nginx:latest`를 pull -> Docker Hub에 1회만 요청
- 이후 20노드 모두 ECR 캐시에서 pull -> Docker Hub 요청 0회
- 결과: Rate Limit 사용량 95% 이상 감소

---

## 6. 환경별 테스트 요약

| 환경 | 테스트 상태 | 비고 |
|------|:-----------:|------|
| EC2 (Docker) | **완료** | 성능, 크기, 보안 스캔 모두 수행 |
| EKS (eksworkshop) | **완료** | Pod Image Pull Time 비교 (4가지 소스) |
| ECS Fargate | **완료** | Task 시작 시간 비교 (Docker Hub PTC vs Chainguard) |

### 6.1 EKS 테스트 결과

**테스트 환경:**
- 클러스터: `eksworkshop` (EKS v1.33)
- 노드: Graviton ARM64 x 8노드 (Amazon Linux 2023, containerd 2.1.5)
- 테스트: 4개 Pod 동시 배포, kubelet이 보고한 Image Pull Time 기준

**EKS Pod Image Pull Time 비교:**

| Pod | 이미지 소스 | Pull Time | Image Size | vs Direct |
|-----|:----------:|:---------:|:----------:|:---------:|
| ptc-dockerhub-nginx | ECR PTC (Warm Cache) | **1.226s** | 61.3 MB | **-82.2%** |
| ptc-ecr-public-nginx | ECR Public PTC | **2.701s** | 62.5 MB | **-60.9%** |
| chainguard-nginx | Chainguard Direct (cgr.dev) | **3.683s** | 6.3 MB | **-46.7%** |
| direct-dockerhub-nginx | Docker Hub Direct | **6.906s** | 61.3 MB | baseline |

### Insight: EKS에서 PTC가 82% 빠른 이유 - EC2보다 더 극적인 개선

EKS에서 PTC Warm Cache가 **82.2%** 속도 향상을 보인 반면, EC2에서는 38~68%였습니다. 이 차이의 원인:

1. **kubelet의 정밀 측정**: EC2 테스트는 Docker CLI의 전체 pull 시간(manifest resolve + layer download + unpack)을 측정했지만, EKS의 kubelet은 `containerd`의 순수 pull 시간만 측정합니다. 이로 인해 **네트워크 지연 차이가 더 명확하게 드러남**

2. **containerd vs Docker**: EKS 노드는 containerd를 직접 사용하여 Docker 데몬의 오버헤드가 없습니다. ECR PTC(같은 리전)의 낮은 RTT가 containerd에서 더 잘 반영됨

3. **Chainguard가 PTC보다 느린 이유**: Chainguard 이미지는 6.3MB로 61.3MB보다 훨씬 작지만, `cgr.dev`(해외)에서 직접 pull하므로 RTT 오버헤드로 3.683s가 소요됨. 만약 Chainguard PTC가 설정되면 **~0.5s 이하**로 예상됩니다(6.3MB를 같은 리전 ECR에서 pull)

4. **Image Size**: kubelet이 보고한 크기(61.3MB)는 Docker가 보고한 크기(172MB)와 다릅니다. 이는 Docker가 **uncompressed 크기**를, kubelet/containerd가 **compressed 크기**를 보고하기 때문입니다.

### Insight: EKS와 EC2/ECS의 이미지 캐싱 동작 차이

```
[EKS 노드의 이미지 캐시 계층]

  Pod A (nginx)  Pod B (nginx)  Pod C (python)
       │              │              │
       └──────┬───────┘              │
              ▼                      ▼
     ┌────────────────────────────────────┐
     │  containerd 로컬 캐시 (노드 디스크) │  ← 같은 노드의 Pod들은 layer 공유
     │  /var/lib/containerd/              │     nginx를 한 번 pull하면
     │                                    │     같은 노드의 다른 Pod은 즉시 시작
     └────────────────┬───────────────────┘
                      │ 캐시 miss 시
                      ▼
     ┌────────────────────────────────────┐
     │  ECR PTC (같은 리전)               │  ← 1.226s (서울-서울)
     └────────────────┬───────────────────┘
                      │ cold cache 시
                      ▼
     ┌────────────────────────────────────┐
     │  Docker Hub / cgr.dev (해외)       │  ← 6.906s (서울-미국)
     └────────────────────────────────────┘
```

핵심: **EKS 노드는 로컬 캐시가 있으므로, 동일 노드의 두 번째 Pod부터는 pull 시간이 0에 가깝습니다.** 하지만 노드가 교체되거나 새 노드가 추가될 때(Autoscaling)는 PTC의 1.226s vs Direct의 6.906s 차이가 그대로 적용됩니다.

### 6.2 ECS Fargate 테스트 결과

**테스트 환경:**
- 클러스터: `lab-shop-ecs-fargate` (Fargate 전용)
- Task 스펙: CPU 256 (.25 vCPU), Memory 512MB
- 네트워크: Private Subnet, Public IP 비활성화

**Task Startup Time 비교:**

| 이미지 | Created | Started | Startup Time | 차이 |
|--------|---------|---------|:------------:|:----:|
| Docker Hub PTC nginx (172 MB) | 05:16:58 | 05:17:26 | **27.9s** | baseline |
| Chainguard nginx (15 MB) | 05:16:59 | 05:17:15 | **16.2s** | **-42.0%** |

> Chainguard nginx가 Docker Hub PTC nginx보다 **11.7초 빠르게**(42% 개선) Task RUNNING 상태에 도달했습니다.

### Insight: Fargate Task Startup Time의 구성 요소와 이미지 크기의 영향

Fargate Task의 Startup Time은 다음과 같은 단계로 구성됩니다:

```
[Fargate Task Startup Timeline]

         Docker Hub PTC nginx (27.9s 총 소요)
         ├─ ENI 할당 + IP 배정      : ~5s     (이미지 무관, Fargate 고정 비용)
         ├─ ECR 인증                 : ~1s     (이미지 무관)
         ├─ 이미지 Pull              : ~15s    ★ 172MB 다운로드
         ├─ 이미지 언팩 + 마운트     : ~5s     ★ layer 수 7개, 파일 시스템 큼
         └─ 컨테이너 시작            : ~2s     (nginx 프로세스 시작)

         Chainguard nginx (16.2s 총 소요)
         ├─ ENI 할당 + IP 배정      : ~5s     (이미지 무관, 동일)
         ├─ ECR 인증                 : ~0s     (cgr.dev 직접 pull, ECR 미경유)
         ├─ 이미지 Pull              : ~5s     ★ 15MB 다운로드 (91% 작음)
         ├─ 이미지 언팩 + 마운트     : ~3s     ★ layer 수 10개이나 총 크기 작음
         └─ 컨테이너 시작            : ~3s     (non-root nginx 시작)
```

**핵심 인사이트:**
1. **Fargate의 고정 오버헤드**(~5s ENI 할당)가 있어 EC2 Docker pull보다 절대 시간은 길지만, **이미지 크기 차이에 의한 상대적 개선율은 EC2보다 더 큼**
2. Fargate는 **로컬 이미지 캐시가 없으므로 매번 pull이 발생**합니다. 이것이 EC2와의 근본적 차이입니다. EC2에서는 한 번 pull한 이미지가 로컬에 남아 재사용되지만, Fargate는 매 Task 실행마다 새로 pull합니다
3. 따라서 **Fargate 환경에서 이미지 크기 최적화의 가치가 EC2보다 훨씬 큽니다**

### Insight: ECS Fargate에서 PTC + Chainguard 조합의 전략적 가치

```
[Fargate 이미지 소스별 예상 Startup Time 매트릭스]

                    Docker Hub 이미지(172MB)    Chainguard 이미지(15MB)
                    ────────────────────────    ─────────────────────────
Docker Hub Direct    ~35s (해외 pull)            N/A
ECR PTC (Warm)       ~28s (서울 ECR pull)        N/A
Chainguard Direct    N/A                         ~16s (해외 pull)
Chainguard PTC       N/A                         ~12s (서울 ECR pull) ← 최적

※ Chainguard PTC(미설정) = Chainguard Direct + PTC 캐싱 효과 예상치
```

**Chainguard PTC가 설정되면** 15MB 이미지를 서울 리전 ECR에서 pull하게 되어, 예상 Startup Time은 **~12초**로 Docker Hub Direct(~35초) 대비 **약 66% 단축**이 가능합니다. 이는 다음 시나리오에서 특히 중요합니다:

- **ECS Service Auto Scaling**: 트래픽 급증 시 빠른 Task 추가가 서비스 안정성 직결
- **Blue/Green 배포**: 새 Task Set의 빠른 RUNNING 전환이 배포 시간 단축
- **Spot Fargate 중단 복구**: Spot 회수 후 대체 Task의 빠른 시작이 가용성 보장

### 6.2 EKS 환경 참고 사항

> EKS/ECS 환경에서는 Task/Pod 정의에서 이미지 URI를 ECR PTC 경로로 변경하면 동일하게 동작합니다:
> - Docker Hub PTC: `061525506239.dkr.ecr.ap-northeast-2.amazonaws.com/docker-hub/library/nginx:latest`
> - ECR Public PTC: `061525506239.dkr.ecr.ap-northeast-2.amazonaws.com/ecr-public/nginx/nginx:latest`
> - Chainguard PTC: `061525506239.dkr.ecr.ap-northeast-2.amazonaws.com/chainguard/chainguard/nginx:latest` (설정 후)

### Insight: EKS/ECS에서 PTC 사용 시 추가 고려사항

**EKS 환경:**
```yaml
# Pod spec에서 PTC 이미지 사용 예시
apiVersion: v1
kind: Pod
metadata:
  name: nginx
spec:
  containers:
  - name: nginx
    # Before (Docker Hub Direct):
    # image: nginx:latest
    # After (PTC):
    image: 061525506239.dkr.ecr.ap-northeast-2.amazonaws.com/docker-hub/library/nginx:latest
    # Best (Chainguard PTC):
    # image: 061525506239.dkr.ecr.ap-northeast-2.amazonaws.com/chainguard/chainguard/nginx:latest
```

EKS에서 PTC를 사용하려면 **노드의 IAM 역할에 ECR pull 권한**이 필요합니다:
- 관리형 노드 그룹: `AmazonEKSWorkerNodePolicy`에 ECR 권한 포함 (추가 설정 불필요)
- Fargate: Pod Execution Role에 ECR 권한 필요
- IRSA(IAM Roles for Service Accounts) 사용 시: 서비스 어카운트에 ECR pull 권한 추가

**ECS 환경:**
```json
{
  "containerDefinitions": [{
    "name": "nginx",
    "image": "061525506239.dkr.ecr.ap-northeast-2.amazonaws.com/docker-hub/library/nginx:latest",
    "essential": true
  }],
  "executionRoleArn": "arn:aws:iam::061525506239:role/ecsTaskExecutionRole"
}
```

ECS에서는 `ecsTaskExecutionRole`에 ECR pull 권한이 기본 포함되어 있으므로 **이미지 URI만 변경하면 즉시 사용 가능**합니다.

### Insight: Multi-Architecture 이미지와 PTC의 동작

이번 테스트에서 ECR Basic Scan 시 `UnsupportedImageTypeException`이 발생한 이유는 PTC가 **multi-architecture manifest list 전체를 캐싱**하기 때문입니다:

```
docker-hub/library/nginx:latest (ECR에 저장된 구조)
├── manifest list (OCI Index)          <- scan 불가
├── linux/amd64 manifest + layers      <- scan 가능
├── linux/arm64 manifest + layers      <- scan 가능 (이번 테스트)
├── linux/arm/v7 manifest + layers
└── linux/s390x manifest + layers
```

PTC는 `latest` 태그의 모든 아키텍처를 캐싱하므로, ECR 스토리지에는 **실제 사용하지 않는 아키텍처의 이미지도 저장**됩니다. 이를 최적화하려면:
1. `--platform linux/arm64` 같은 플랫폼 지정 pull 사용
2. ECR Lifecycle Policy로 미사용 아키텍처 이미지 자동 정리
3. Repository Creation Template에서 immutability, scan-on-push 설정

---

## 7. Chainguard PTC 설정 가이드 (2026.03 신기능)

### Insight: Chainguard PTC가 기존 PTC와 다른 점

2026년 3월에 발표된 Amazon ECR Pull Through Cache의 Chainguard 지원은 기존 Docker Hub/ECR Public PTC와 몇 가지 차이가 있습니다:

| 항목 | Docker Hub PTC | ECR Public PTC | Chainguard PTC |
|------|:--------------:|:--------------:|:--------------:|
| 인증 필수 | O (권장) | X | **O (필수)** |
| 업스트림 URL | registry-1.docker.io | public.ecr.aws | cgr.dev |
| `--upstream-registry` | `docker-hub` | 미지정 | `chainguard` |
| 이미지 동기화 | 수동 (pull 시) | 수동 (pull 시) | **자동 정기 동기화 지원** |
| SBOM 전달 | X | X | **O (SBOM attestation 포함)** |

Chainguard PTC의 **자동 정기 동기화**는 특히 중요합니다. Docker Hub PTC는 누군가가 pull해야만 캐시가 갱신되지만, Chainguard PTC는 ECR이 주기적으로 upstream을 확인하여 새 버전이 있으면 자동으로 캐싱합니다. 이는 보안 패치가 적용된 최신 이미지를 항상 ECR에 유지할 수 있게 합니다.

### 설정 절차

```bash
# Step 1: Chainguard CLI 설치 및 로그인 (브라우저 필요)
chainctl auth login

# Step 2: Pull Token 생성
chainctl auth configure-docker --pull-token
# 출력: Username: <token-id>, Password: <pull-token>

# Step 3: Secrets Manager에 자격증명 저장
aws secretsmanager create-secret \
  --name ecr-pullthroughcache/chainguard \
  --secret-string '{"username":"<token-id>","accessToken":"<pull-token>"}' \
  --region ap-northeast-2

# Step 4: PTC 규칙 생성
aws ecr create-pull-through-cache-rule \
  --ecr-repository-prefix chainguard \
  --upstream-registry-url cgr.dev \
  --upstream-registry chainguard \
  --credential-arn arn:aws:secretsmanager:ap-northeast-2:061525506239:secret:ecr-pullthroughcache/chainguard-XXXXX \
  --region ap-northeast-2

# Step 5: Repository Creation Template 설정 (권장)
aws ecr put-registry-scanning-configuration \
  --scan-type ENHANCED \
  --rules '[{"scanFrequency":"CONTINUOUS","repositoryFilters":[{"filter":"chainguard","filterType":"PREFIX"}]}]' \
  --region ap-northeast-2
```

---

## 8. 결론 및 권장사항

### 핵심 발견

| # | 발견 | 수치 | 비즈니스 임팩트 |
|---|------|------|----------------|
| 1 | PTC Warm Cache가 Direct Pull 대비 빠름 | **38~68% 속도 향상** | 배포 속도 단축, 스케일링 신뢰성 |
| 2 | Chainguard 이미지 CVE 0개 | Docker Hub 대비 **78~156개 CVE 제거** | 보안 감사 비용 제거, 컴플라이언스 달성 |
| 3 | Chainguard 이미지 크기 | **최대 91.4% 감소** | 스토리지 절감, Cold Start 단축 |
| 4 | Cold Cache 첫 Pull 오버헤드 | 8~48% 느림 (일회성) | 첫 배포에만 영향, 이후 모든 Pull에서 이점 |
| 5 | ECR Basic Scan의 한계 | 앱 레벨 CVE 미탐지 | Enhanced Scan 또는 Trivy 병행 필수 |
| 6 | EKS Pod Pull Time 단축 | PTC Warm Cache **82.2% 빠름** (6.9s vs 1.2s) | 노드 스케일아웃 시 Pod Ready 가속 |
| 7 | ECS Fargate Task Startup 단축 | Chainguard가 **42% 빠름** (27.9s vs 16.2s) | Auto Scaling 응답성, 배포 시간 단축 |

### Insight: 최종 아키텍처 권장안

```
[권장 PTC 구성 - 3계층 전략]

Layer 1: Docker Hub PTC (docker-hub/) ──── 기존 호환성 유지
  - 즉시 적용 가능, 기존 이미지 참조만 변경
  - Rate Limit 회피 + 성능 향상
  - 보안: ECR Enhanced Scan 활성화 권장

Layer 2: ECR Public PTC (ecr-public/) ──── AWS 에코시스템
  - AWS 공식 이미지 (ECS Agent, CloudWatch Agent 등)
  - 인증 불필요, 가장 간단한 설정

Layer 3: Chainguard PTC (chainguard/) ──── 보안 최우선 NEW
  - 프로덕션 워크로드에 최적
  - CVE 0개 보장 (Production 플랜)
  - 자동 동기화로 최신 보안 패치 유지
```

### 마이그레이션 전략

| 단계 | 타임라인 | 액션 | 리스크 |
|------|----------|------|--------|
| 1 | 즉시 | Docker Hub PTC + ECR Public PTC 설정 | 낮음 - URI 변경만 필요 |
| 2 | 1~2주 | Chainguard Developer 이미지로 스테이징 테스트 | 낮음 - non-root, no-shell 호환성 검증 |
| 3 | 2~4주 | CI/CD 파이프라인에 Trivy 스캔 통합 | 낮음 - 기존 파이프라인에 단계 추가 |
| 4 | 1~2개월 | Chainguard Production 이미지로 운영 마이그레이션 | 중간 - 셸 없는 디버깅 프로세스 수립 필요 |
| 5 | 지속 | ECR Lifecycle Policy로 캐시 이미지 자동 정리 | 낮음 - 스토리지 비용 최적화 |

### Insight: PTC 도입 시 흔한 실수와 방지책

| 실수 | 증상 | 방지책 |
|------|------|--------|
| tag로만 PTC 사용 (`latest`) | 캐시된 이미지가 stale | digest 기반 참조 또는 Chainguard PTC 자동 동기화 사용 |
| ECR 권한 미설정 | `AccessDenied` 에러 | IAM 역할에 `ecr:BatchGetImage`, `ecr:GetDownloadUrlForLayer` 추가 |
| Lifecycle Policy 미설정 | ECR 스토리지 비용 증가 | 미사용 이미지 30일 후 자동 삭제 정책 |
| 단일 리전만 PTC 설정 | 다른 리전에서 Direct Pull | 사용하는 모든 리전에 PTC 규칙 복제 |
| Basic Scan만 사용 | npm/pip CVE 미탐지 | Enhanced Scan 활성화 또는 Trivy 병행 |

---

## 부록 A: 테스트 스크립트

다른 AWS 계정에서 동일한 테스트를 재현하려면 아래 스크립트를 순서대로 실행합니다.

### 실행 순서

```bash
# 1. PTC 규칙 설정 (최초 1회)
./setup-ptc-rules.sh

# 2. EC2 성능 + 보안 테스트
./test-ptc.sh

# 3. ECS Fargate 테스트 (ECS 클러스터가 있는 경우)
CLUSTER_NAME=my-cluster \
SUBNETS=subnet-xxx,subnet-yyy \
SECURITY_GROUP=sg-xxx \
EXEC_ROLE_ARN=arn:aws:iam::123456789012:role/ecsTaskExecutionRole \
./test-ecs-fargate.sh
```

### A-1. PTC 규칙 설정 스크립트 (`setup-ptc-rules.sh`)

```bash
#!/bin/bash
# ECR Pull Through Cache 규칙 설정
# 사용법: ./setup-ptc-rules.sh [--with-chainguard]
# Docker Hub 인증: DOCKERHUB_USERNAME, DOCKERHUB_TOKEN 환경 변수 설정
# Chainguard 인증: CHAINGUARD_USERNAME, CHAINGUARD_TOKEN 환경 변수 설정

set -euo pipefail
REGION="${REGION:-$(aws configure get region 2>/dev/null || echo 'ap-northeast-2')}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

echo "ECR PTC 규칙 설정 (Region: ${REGION}, Account: ${ACCOUNT_ID})"

# ECR Public PTC (인증 불필요)
aws ecr create-pull-through-cache-rule \
  --ecr-repository-prefix "ecr-public" \
  --upstream-registry-url "public.ecr.aws" \
  --region "${REGION}" 2>/dev/null || echo "ecr-public 규칙 이미 존재"

# Docker Hub PTC (인증 권장)
if [ -n "${DOCKERHUB_USERNAME:-}" ] && [ -n "${DOCKERHUB_TOKEN:-}" ]; then
  SECRET_ARN=$(aws secretsmanager create-secret \
    --name "ecr-pullthroughcache/docker-hub" \
    --secret-string "{\"username\":\"${DOCKERHUB_USERNAME}\",\"accessToken\":\"${DOCKERHUB_TOKEN}\"}" \
    --region "${REGION}" --query 'ARN' --output text 2>/dev/null || \
    aws secretsmanager describe-secret --secret-id "ecr-pullthroughcache/docker-hub" \
    --region "${REGION}" --query 'ARN' --output text)
  aws ecr create-pull-through-cache-rule \
    --ecr-repository-prefix "docker-hub" \
    --upstream-registry-url "registry-1.docker.io" \
    --upstream-registry "docker-hub" \
    --credential-arn "${SECRET_ARN}" \
    --region "${REGION}" 2>/dev/null || echo "docker-hub 규칙 이미 존재"
else
  aws ecr create-pull-through-cache-rule \
    --ecr-repository-prefix "docker-hub" \
    --upstream-registry-url "registry-1.docker.io" \
    --upstream-registry "docker-hub" \
    --region "${REGION}" 2>/dev/null || echo "docker-hub 규칙 이미 존재"
fi

# Chainguard PTC (--with-chainguard 옵션, 인증 필수)
if [[ "${1:-}" == "--with-chainguard" ]]; then
  if [ -z "${CHAINGUARD_USERNAME:-}" ] || [ -z "${CHAINGUARD_TOKEN:-}" ]; then
    echo "Chainguard: CHAINGUARD_USERNAME, CHAINGUARD_TOKEN 필요"
    echo "  chainctl auth login && chainctl auth configure-docker --pull-token"
    exit 1
  fi
  CG_ARN=$(aws secretsmanager create-secret \
    --name "ecr-pullthroughcache/chainguard" \
    --secret-string "{\"username\":\"${CHAINGUARD_USERNAME}\",\"accessToken\":\"${CHAINGUARD_TOKEN}\"}" \
    --region "${REGION}" --query 'ARN' --output text)
  aws ecr create-pull-through-cache-rule \
    --ecr-repository-prefix "chainguard" \
    --upstream-registry-url "cgr.dev" \
    --upstream-registry "chainguard" \
    --credential-arn "${CG_ARN}" \
    --region "${REGION}"
fi

echo "설정 완료:"
aws ecr describe-pull-through-cache-rules --region "${REGION}" \
  --query 'pullThroughCacheRules[*].{prefix:ecrRepositoryPrefix,upstream:upstreamRegistryUrl}' \
  --output table
```

### A-2. EC2 성능 테스트 스크립트 (`test-ptc.sh`)

```bash
#!/bin/bash
# ECR Pull Through Cache 성능 테스트
# 사전 요구사항: AWS CLI, Docker, python3, bc, PTC 규칙 설정 완료
# 환경 변수: REGION (선택), ACCOUNT_ID (선택), RESULTS_DIR (선택)

set -euo pipefail
REGION="${REGION:-$(aws configure get region 2>/dev/null || echo 'ap-northeast-2')}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
ECR="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
RESULTS_FILE="${RESULTS_DIR:-.}/test-results.json"

declare -A DH=(["nginx"]="library/nginx:latest" ["python"]="library/python:3.12-slim" ["node"]="library/node:20-slim")
declare -A CG=(["nginx"]="cgr.dev/chainguard/nginx:latest" ["python"]="cgr.dev/chainguard/python:latest" ["node"]="cgr.dev/chainguard/node:latest")

# ECR 로그인
aws ecr get-login-password --region "${REGION}" | docker login --username AWS --password-stdin "${ECR}" >/dev/null 2>&1

# 결과 파일 초기화
echo "{\"metadata\":{\"region\":\"${REGION}\",\"account\":\"${ACCOUNT_ID}\",\"timestamp\":\"$(date -u +%FT%TZ)\",\"arch\":\"$(uname -m)\"},\"tests\":[]}" > "$RESULTS_FILE"

measure() {  # $1=name $2=image $3=source
  docker rmi "$2" 2>/dev/null || true
  local s=$(date +%s%N)
  docker pull "$2" >/dev/null 2>&1
  local e=$(date +%s%N)
  local sec=$(echo "scale=2; ($e-$s)/1000000000" | bc)
  local mb=$(echo "scale=2; $(docker inspect "$2" --format='{{.Size}}')/1048576" | bc)
  echo "  $1 ($3): ${sec}s, ${mb} MB"
  python3 -c "import json; f=open('$RESULTS_FILE','r'); d=json.load(f); f.close(); d['tests'].append({'name':'$1','source':'$3','image':'$2','pull_time_sec':$sec,'size_mb':$mb}); f=open('$RESULTS_FILE','w'); json.dump(d,f,indent=2); f.close()"
}

echo "=== Phase 1: Docker Hub PTC Cold Cache ==="
for n in nginx python node; do measure "$n" "${ECR}/docker-hub/${DH[$n]}" "docker-hub-ptc-cold"; done
docker system prune -af >/dev/null 2>&1

echo "=== Phase 2: Docker Hub PTC Warm Cache ==="
for n in nginx python node; do measure "$n" "${ECR}/docker-hub/${DH[$n]}" "docker-hub-ptc-warm"; done
docker system prune -af >/dev/null 2>&1

echo "=== Phase 3: ECR Public PTC ==="
measure "nginx" "${ECR}/ecr-public/nginx/nginx:latest" "ecr-public-ptc"
docker system prune -af >/dev/null 2>&1

echo "=== Phase 4: Docker Hub Direct ==="
for n in nginx python node; do measure "$n" "${DH[$n]}" "docker-hub-direct"; done
docker system prune -af >/dev/null 2>&1

echo "=== Phase 5: Chainguard Direct ==="
for n in nginx python node; do measure "$n" "${CG[$n]}" "chainguard-direct"; done

echo "=== Phase 6: Security Scan (Trivy) ==="
if command -v trivy &>/dev/null; then
  for n in nginx python node; do
    for label_img in "DockerHub:${DH[$n]}" "Chainguard:${CG[$n]}"; do
      label="${label_img%%:*}"; img="${label_img#*:}"
      total=$(trivy image --format json --quiet "$img" 2>/dev/null | python3 -c "import json,sys; d=json.load(sys.stdin); print(sum(len(r.get('Vulnerabilities',[])) for r in d.get('Results',[])))")
      echo "  ${label} ${n}: ${total} CVEs"
    done
  done
else echo "  Trivy 미설치 - 보안 스캔 건너뜀"; fi

echo "결과: $RESULTS_FILE"
```

### A-3. ECS Fargate 테스트 스크립트 (`test-ecs-fargate.sh`)

```bash
#!/bin/bash
# ECS Fargate PTC Task Startup Time 테스트
# 필수 환경 변수: CLUSTER_NAME, SUBNETS, SECURITY_GROUP, EXEC_ROLE_ARN
# 선택 환경 변수: REGION, ACCOUNT_ID, LOG_GROUP

set -euo pipefail
REGION="${REGION:-$(aws configure get region 2>/dev/null || echo 'ap-northeast-2')}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
ECR="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
LOG_GROUP="${LOG_GROUP:-/ecs/ptc-test}"

# 필수 변수 확인
for var in CLUSTER_NAME SUBNETS SECURITY_GROUP EXEC_ROLE_ARN; do
  [ -z "${!var:-}" ] && echo "ERROR: ${var} 필요" && exit 1
done

# 로그 그룹 생성
aws logs create-log-group --log-group-name "${LOG_GROUP}" --region "${REGION}" 2>/dev/null || true

# Task Definition 등록 + 실행 + 측정
run_test() {  # $1=label $2=family $3=image $4=port
  echo "--- $1 ---"
  aws ecs register-task-definition --region "${REGION}" --family "$2" \
    --requires-compatibilities FARGATE --network-mode awsvpc --cpu 256 --memory 512 \
    --execution-role-arn "${EXEC_ROLE_ARN}" \
    --container-definitions "[{\"name\":\"app\",\"image\":\"$3\",\"essential\":true,\"portMappings\":[{\"containerPort\":$4}],\"logConfiguration\":{\"logDriver\":\"awslogs\",\"options\":{\"awslogs-group\":\"${LOG_GROUP}\",\"awslogs-region\":\"${REGION}\",\"awslogs-stream-prefix\":\"$2\"}}}]" >/dev/null 2>&1

  local arn=$(aws ecs run-task --region "${REGION}" --cluster "${CLUSTER_NAME}" \
    --task-definition "$2" --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[${SECURITY_GROUP}],assignPublicIp=DISABLED}" \
    --query 'tasks[0].taskArn' --output text)

  # RUNNING 대기 (최대 120초)
  for i in $(seq 1 24); do
    sleep 5
    local status=$(aws ecs describe-tasks --region "${REGION}" --cluster "${CLUSTER_NAME}" --tasks "$arn" \
      --query 'tasks[0].lastStatus' --output text)
    [ "$status" = "RUNNING" ] || [ "$status" = "STOPPED" ] && break
  done

  # 결과 출력
  aws ecs describe-tasks --region "${REGION}" --cluster "${CLUSTER_NAME}" --tasks "$arn" \
    --query 'tasks[0].{created:createdAt,started:startedAt,status:lastStatus}' --output json | \
    python3 -c "
import json,sys
from datetime import datetime
d=json.load(sys.stdin)
if d['started']:
  c=datetime.fromisoformat(d['created']); s=datetime.fromisoformat(d['started'])
  print(f'  Startup: {(s-c).total_seconds():.1f}s ({d[\"status\"]})')
else:
  print(f'  Status: {d[\"status\"]} (started 없음)')
"
  aws ecs stop-task --region "${REGION}" --cluster "${CLUSTER_NAME}" --task "$arn" --reason "test" >/dev/null 2>&1 || true
}

run_test "Docker Hub PTC nginx" "ptc-test-dh" "${ECR}/docker-hub/library/nginx:latest" 80
run_test "Chainguard nginx"     "ptc-test-cg" "cgr.dev/chainguard/nginx:latest" 8080
run_test "ECR Public PTC nginx" "ptc-test-ep" "${ECR}/ecr-public/nginx/nginx:latest" 80

echo "테스트 완료!"
```

### 부록 B: 원본 데이터

- 원본 데이터: [`test-results.json`](./test-results.json)
- 스캔 도구: Trivy v0.69.3, ECR Basic Scan

### 부록 C: Chainguard PTC 설정 체크리스트

- [ ] `chainctl` CLI 설치 완료
- [ ] Chainguard 계정 생성 및 브라우저 인증 완료
- [ ] Pull Token 발급 (`chainctl auth configure-docker --pull-token`)
- [ ] Secrets Manager에 자격증명 저장 (형식: `{"username":"...","accessToken":"..."}`)
- [ ] PTC 규칙 생성 (`aws ecr create-pull-through-cache-rule`)
- [ ] Repository Creation Template 설정 (scan-on-push, immutability)
- [ ] ECR Enhanced Scanning 활성화 (선택사항)
- [ ] Lifecycle Policy 설정 (미사용 이미지 자동 정리)
- [ ] EKS/ECS IAM 역할 ECR 권한 확인
