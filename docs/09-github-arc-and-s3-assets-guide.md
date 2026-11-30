# 09. GitHub Actions ARC 구축 및 Git LFS → S3 전환 가이드

본 문서는 GitHub 개인 계정의 월간 사용량 상한(`Usage blocked`) 발생 경위를 정량 분석하고, 이를 해결하기 위해 **소스코드는 GitHub에 유지하되 CI 연산은 `ubuntu` (`x86_64` KVM) Kubernetes ARC로 오프로드하고, 대용량 바이너리는 SeaweedFS S3(`assets-storage`)로 분리**한 하이브리드 아키텍처의 설계·구축·실증·운영 기록이다. (상세 월간 과금·절감 추산 모델은 [10. GitHub 비용 분석 & 절감 추산서](./10-github-cost-and-savings-analysis.md) 참고)

---

## 1. 배경 및 문제 진단 (`2026년 11월` Metered Usage 정량 분석)

`2026-11-30` 기준 `github.com/iamywl` 개인 계정에 설정된 **`$0.00` Budget Cap**이 무료 허용량을 초과하면서 **5개 항목(`Actions`, `Git LFS`, `Packages`, `Codespaces`, `All AI Credit SKUs`)이 모두 `Usage blocked`** 상태에 도달했다. 실제 청구액은 **`$0` (`Billed amount`)** 이었으나 총 환산 사용량(`Gross amount`)이 **`$65.02`** 를 기록해 신규 CI 및 LFS 작업이 차단되었다.

| 과금 / 차단 유발 항목 | 실측 사용량 (`2026-11-01 ~ 11-30`) | 단가 / 배수 구조 | 총 환산액 (`Gross`) | 주요 원인 저장소 및 워크로드 |
|---|---|---|---|---|
| **Actions macOS 3-core** | `208 min` (`11/12` 집중) | `$0.062 / min` (Linux 대비 **약 10×**) | **`$12.90`** | `iamywl/NOVELER` (`macos-latest` 매트릭스 빌드) |
| **Actions Windows / ARM** | `171 min` + `1 min` | `$0.01 / min` | `$1.72` | `iamywl/NOVELER` (`windows-latest` 빌드) |
| **Actions Linux** | `153 min` (`11/12` 외 일평균 `~$1~$1.5`) | `$0.006 / min` | `$0.92` + 월 누계 | `NOVELER` 및 `OPEN_WORD`·`OPEN_EXCELL` 등 스케줄 잡 |
| **Git LFS storage** | `55.27 GB-hr` | `$0.000094 / GB-hr` | `< $0.01` (Budget `$0` 블록) | `PLANER_STUDY` (`*.pdf`) · `Web_game` (`*.glb` 맵 에셋) |
| **Actions storage** | `20.49 GB-hr` | `$0.000336 / GB-hr` | `< $0.01` | 워크플로 아티팩트·캐시 잔여분 |

> **핵심 교훈**:
> 1. `$0.00` Budget Cap 환경에서는 실제 과금이 `$0`이라도 **Actions 10배수 macOS 러너**와 **상시 점유되는 Git LFS 용량**이 겹치면 계정 전체 기능이 일괄 `Usage blocked` 된다.
> 2. Git은 **소스코드·설정 이력 관리**에만 사용하고, CI 실행(Compute)과 대용량 에셋 저장(Blob Storage)은 이미 구축된 **`ubuntu` KVM K8s 클러스터**와 **`macprod-ops` SeaweedFS S3**로 분리해야 영구적으로 상한 문제를 해소할 수 있다.

---

## 2. 아키텍처 의사결정 (ADR)

| 비교 항목 | **안건 A (채택): GitHub(소스) + `ubuntu` K8s ARC + SeaweedFS S3** | 안건 B (보류): Gitea 전면 이관 + 로컬 단독 CI |
|---|---|---|
| **소스코드 호스팅** | **GitHub 유지** (`iamywl/*`) | 사설 `macprod-ops` Gitea로 전체 이관 |
| **외부 협업 / 포트폴리오** | PR, Issue, GitHub 프로필·잔디 및 공개 접근성 100% 보존 | 외부 접근 차단 또는 도메인·터널 별도 노출 필요 |
| **CI/CD 컴퓨팅** | `ubuntu` KVM K8s 내 **GitHub ARC (`v0.15.1`)** 에페메럴 파드 (`$0/min`) | Gitea Actions Runner 별도 구축 |
| **대용량 에셋 (`PDF`, `.glb`)** | Git LFS 제거 → **SeaweedFS S3 (`assets-storage`)** 분리 | Gitea LFS 사용 (단일 호스트 디스크 종속) |
| **결정** | **채택** — 협업/가시성 이점을 유지하면서 비용·쿼터 병목만 홈랩으로 이전 | 필요 시 Gitea 미러링으로만 보조 |

### 역할 분리 원칙 (Git vs Git LFS vs S3)

| 대상 데이터 | 적합한 저장소 | 본 인프라에서의 처리 방침 |
|---|---|---|
| 애플리케이션/인프라 **소스코드, YAML, 스크립트, 문서** | **GitHub (`Git`)** | 기존대로 GitHub에서 버전 관리 |
| 수 MB~GB **바이너리, PDF, 3D `.glb`, 학습/빌드 산출물** | **Object Storage (`S3`)** | Git LFS 대신 `macprod-ops` SeaweedFS `assets-storage` 버킷에 저장 |
| **OCI 컨테이너 이미지** | **사설 OCI 레지스트리** | `macprod-ops` CNCF `Zot (:5000)` 활용 |

---

## 3. 하이브리드 CI/CD & 에셋 아키텍처

![Fig. 7 - GitHub Actions ARC and SeaweedFS S3 Hybrid Architecture](./diagrams/slide-07-github-arc-and-s3-architecture.png)

### 동적 실행 시퀀스 (Scale-to-Zero & DinD Native Sidecar)

```mermaid
sequenceDiagram
    autonumber
    participant Dev as 개발자 / GitHub Repo
    participant GH as GitHub Scale Set API
    participant Listener as arc-systems Listener Pod
    participant Ctrl as arc-gha-rs-controller
    participant Runner as arc-runners Ephemeral Pod
    participant S3 as macprod-ops SeaweedFS S3

    Dev->>GH: workflow_dispatch 또는 push 트리거
    Listener->>GH: Outbound HTTPS(:443) Long-Poll 대기
    GH-->>Listener: Job 배정 메시지 반환 (assigned job = 1)
    Listener->>Ctrl: EphemeralRunnerSet replicas=1 패치
    Ctrl->>Runner: Pod 생성 (init-dind-externals -> dind -> runner)
    Runner->>GH: JIT Config 수신 및 actions/checkout@v4
    opt 대용량 에셋 / 빌드 산출물 필요 시
        Runner->>S3: S3v4 API Get/Put (http://192.168.67.10:8333/assets-storage)
    end
    Runner-->>GH: 단계별 로그·성공 결과 전송
    Listener->>Ctrl: replicas=0 축소 (완료 ~15초 내 파드 자동 삭제)
```

### 주요 설계 결정

1. **개인 계정 제약 대응 (`1 Controller + N Repo Listeners`)**:
   * GitHub 공식 Runner Scale Set의 계정/조직 단위 일괄 등록은 Organization 플랜에서 지원하므로, 개인 계정(`iamywl`)에서는 **공유 컨트롤러 1개(`arc-systems`)** 에 **저장소별 경량 리스너(`20~30 MiB` RAM)를 1개씩 매핑**하는 구조로 설계했다.
   * 모든 Scale Set은 `minRunners: 0`, `maxRunners: 2`로 구성해 평상시 러너 파드 점유 메모리가 **`0 MiB`** 이다.
2. **인바운드 포트 개방 불필요 (`Outbound HTTPS :443`)**:
   * 리스너 파드가 GitHub API(`api.github.com`)로 아웃바운드 Long-Poll 세션을 유지하므로 공유기 포트포워딩이나 인바운드 방화벽 오픈 없이 동작한다.
   * 맥북↔우분투 SSH/Tailscale 및 내부망(`virbr-macprod`) 전체 연결 구조는 [11. 맥북↔우분투 연결·네트워크 토폴로지](./11-mac-ubuntu-topology-and-network-guide.md)에 정리되어 있다.
3. **Kyverno 정책 및 DinD 네이티브 사이드카 호환성**:
   * `platform/gitops/components/platform-configs/kyverno-policies.yaml`의 3종 `ValidatingPolicy`(`disallow-latest-tag`, `require-resource-requests-limits`, `disallow-privilege-escalation`)는 **`namespaceSelector: apps`로 한정**되어 있으므로 `arc-runners` 네임스페이스의 `docker:dind` (`privileged: true`) 컨테이너와 충돌하지 않는다.
   * `runner-scale-set-values.yaml`에서 `containerMode.type: "dind"`만 지정하고 `template.spec`를 덮어쓰지 않아, Chart `v0.15.1`이 제공하는 `init-dind-externals` + `dind` (`restartPolicy: Always` 네이티브 사이드카) + `DOCKER_HOST=unix:///var/run/docker.sock` 구성을 손상 없이 그대로 활용했다.
4. **시크릿 비노출 원칙**:
   * `platform/arc/install-arc.sh`는 실행 시점에만 `gh auth token`(또는 `GITHUB_TOKEN` 환경변수)을 읽어 `arc-runners/github-arc-pat` Kubernetes `Secret`으로 업서트한 뒤 즉시 `unset` 한다. Git 저장소 및 로그에는 토큰을 절대 기록하지 않는다.

---

## 4. IaC 구성 및 파일 매핑

| 파일 / 경로 | 역할 | 핵심 설정 및 비고 |
|---|---|---|
| [platform/arc/controller-values.yaml](../platform/arc/controller-values.yaml) | ARC 컨트롤러 Helm 값 | `replicaCount: 1`, `requests: 50m / 64Mi`, `limits: 300m / 256Mi` |
| [platform/arc/runner-scale-set-values.yaml](../platform/arc/runner-scale-set-values.yaml) | Scale Set 공통 Helm 값 | `minRunners: 0`, `maxRunners: 2`, `githubConfigSecret: github-arc-pat`, `containerMode.type: dind` |
| [platform/arc/install-arc.sh](../platform/arc/install-arc.sh) | 멱등 설치·확장 스크립트 | 네임스페이스·Secret 생성 → Controller 설치(`v0.15.1`) → SA 동적 조회 → `ARC_REPOS` 루프 설치 |
| [Makefile](../Makefile) | 운영 단축 명령 | `make arc-install`, `make arc-status` 타겟 추가 |
| [.github/workflows/arc-ci-verify.yml](../.github/workflows/arc-ci-verify.yml) | E2E 검증용 수동 워크플로 | `workflow_dispatch`, `runs-on: arc-vol1-infra`, OS·CPU/RAM·DinD·마크다운 링크 검증 |
| [infra/ansible/group_vars/all.yml](../infra/ansible/group_vars/all.yml) | SeaweedFS S3 버킷 선언 | `s3_buckets` 목록에 `assets-storage` 추가 (`bootstrap-ops.sh.j2` 자동 생성 연계) |

---

## 5. 실측 End-to-End 검증 및 정량 결과 (`2026-11-30`)

### 검증 항목 요약

| 검증 영역 | 실측 결과 | 세부 증빙 데이터 |
|---|---|---|
| **ARC Helm 배포 (`v0.15.1`)** | **Controller 1 + Scale Set 3 `deployed` / `Running`** | `arc-k-startup`, `arc-noveler`, `arc-vol1-infra` (모두 `min=0, max=2`) |
| **GitHub Actions 실실행** | **Run `46334107538` — `success` (`12s`)** | 워크플로 `.github/workflows/arc-ci-verify.yml` (`workflow_dispatch`) |
| **에페메럴 파드 & 스케줄링** | `arc-vol1-infra-runner-bgptz` → **`macprod-wk-3`** | `Linux 6.8.0-147-generic x86_64` (`2 cores`, K8s Pod 내부 실행) |
| **Docker-in-Docker (`DinD`)** | **`Client=29.9.2 / Server=29.10.1`** | `Architecture=x86_64`, `OSType=linux` 정상 응답 |
| **저장소 CI 작업 검증** | **`checked_files=10 checked_links=320 errors=0`** | `file_uri_count=0`, `actions/checkout@v4` 정상 동작 |
| **Scale-to-Zero 자동 회수** | 종료 ~15초 후 **`0`개** (`No resources found`) | `arc-runners` 유휴 파드 0, 리스너 3개만 상주 |
| **호스트·클러스터 건전성** | **노드 `6/6 Ready` · 호스트 여유 RAM `10,769 MiB`** | `Swap 21 MiB`, 전체 네임스페이스 비정상 파드 `0`건 |
| **SeaweedFS S3 버킷** | **총 5개 버킷 확인** (`assets-storage` 신규 생성) | `['assets-storage', 'cnpg-backups', 'loki-chunks', 'terraform-state', 'velero-backups']` |

### 실물 CLI 검증 캡처

* **5-1. ARC 컨트롤러·3개 리스너 연결 상태 (`v0.15.1`) & SeaweedFS S3 버킷 5종**
  ![ARC Controller Listeners and SeaweedFS Buckets](./captures/x86-05-github-arc-status-and-listeners.png)

* **5-2. GitHub Actions 실실행 (`Run 46334107538`) DinD 검증 & 종료 후 Scale-to-Zero 회수**
  ![ARC Live Run 46334107538 and Scale-to-Zero Cleanup](./captures/x86-06-github-arc-live-run-and-cleanup.png)

---

## 6. 운영 Runbook & 주의사항

### 6-1. 타 저장소 워크플로 적용 (`1줄 변경`)

`iamywl/NOVELER`와 `iamywl/K_startup`용 Scale Set은 이미 등록되어 있으므로, 각 저장소의 `.github/workflows/*.yml`에서 `runs-on:` 값만 변경하면 즉시 `ubuntu` K8s 러너에서 실행된다.

```yaml
# iamywl/NOVELER (.github/workflows/build.yml 등)
runs-on: arc-noveler     # 기존 ubuntu-22.04 또는 ubuntu-latest 대체

# iamywl/K_startup
runs-on: arc-k-startup
```

### 6-2. 저장소 추가 및 토큰 갱신

```bash
# 1) 새 저장소(예: PLANER_STUDY, Web_game) Scale Set 추가 등록 (ssh ubuntu:~/vol1_Infra)
ARC_REPOS="vol1_Infra K_startup NOVELER PLANER_STUDY" make arc-install

# 2) 컨트롤러·리스너·에페메럴 러너 상태 점검
make arc-status

# 3) GitHub 토큰 갱신 (gh auth refresh 후 재실행하면 Secret만 멱등 업서트)
gh auth refresh -h github.com -s repo,workflow
make arc-install
```

### 6-3. Git LFS 대신 SeaweedFS `assets-storage` 사용

`macprod-ops` (`192.168.67.10:8333`)의 `assets-storage` 버킷은 S3v4 Path-style 엔드포인트로 동작한다. (자격증명 정의: [infra/ansible/group_vars/all.yml](../infra/ansible/group_vars/all.yml))

```bash
# awscli 예시 (호스트 또는 CI Runner 내부에서 호출)
AWS_ACCESS_KEY_ID=macprod-s3-admin \
AWS_SECRET_ACCESS_KEY=macprod-s3-secret-2026 \
aws --endpoint-url http://192.168.67.10:8333 \
  s3 cp ./bundle.glb s3://assets-storage/web-game/bundle.glb
```

### 6-4. Private 저장소 `Usage blocked` 주의사항

* GitHub 계정 레벨에서 **Actions `$0.00 Usage blocked`가 걸려 있는 동안에는** 자체 호스팅 러너(`self-hosted`)라 하더라도 **Private 저장소(`NOVELER`, `K_startup`)의 워크플로 디스패치 자체를 GitHub가 사전에 차단할 수 있다** (`Public` 저장소인 `vol1_Infra`는 즉시 디스패치·실행됨을 확인함).
* 자체 호스팅 러너 실행 자체에는 GitHub Actions 분당 요금이 부과되지 않으므로, Private 저장소 워크플로가 `queued`조차 되지 않는다면 GitHub Billing(`Settings → Billing and licensing → Budgets and alerts`)에서 Actions 예산 차단 상태를 확인·해제하거나 월간 사용량 초기화(`매월 1일`) 후 `runs-on: arc-noveler`로 전환하면 추가 과금 없이 무제한 실행할 수 있다.
