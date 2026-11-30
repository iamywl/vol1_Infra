# 07. 아키텍처 관점 Q&A · 시스템 검토 요약 & SRE GameDay 로드맵

본 문서는 `2026-11-27 ~ 2026-11-28` 검증·점검 세션에서 수행한 실물 검증, 라이브 헬스체크(`Bug #26` 해결 포함), **아키텍처 관점 질의응답(개발자 vs 시스템 엔지니어 vs 시스템 옵스)**, 그리고 **대규모 복합 장애 실험(SRE GameDay) 5대 로드맵**을 별도로 정리한 아키텍처 리뷰 & 실험 설계서이다.

---

## 1. 세션 작업 타임라인 요약 (`Phase 1: 11-27~28` · `Phase 2: 11-30`)

| 순서 | 작업 단계 | 핵심 산출물 · 실측 결과 | 관련 문서 |
| :--- | :--- | :--- | :--- |
| **1** | **[Phase 1] 논문 스타일 흑백 모노크롬 아키텍처 슬라이드** | `L0→L6` Bottom-Up 16:9 슬라이드 초기 `6장`(`Fig. 1`~`Fig. 6`, `3200×1800` PNG + SVG) · 27종 오픈소스 아이콘 모노크롬 변환 (`colored_icons=0`) | [build-handover-diagrams.py](../scripts/build-handover-diagrams.py) · [README.md](../README.md) |
| **2** | **[Phase 1] GitHub 원격 푸시 & 16종 실물 캡처 검증** | `make reconcile` → `Demo 1~6` → `k6` (`3,796 req`, `83.77 req/s`, `0.00%` 실패, `avg=196.35ms`, `p(95)=297.35ms`) · 웹 UI 8종 + CLI 8종(총 16종) 캡처 | [04. 실측 검증 & 캡처 증빙](./04-verification-evidence.md) |
| **3** | **[Phase 1] 라이브 헬스체크 & `Bug #26` (`chrony`) 해결** | 7대 VM `87,957.59s` 시계 지연 해결(`makestep 1.0 -1`), NTP 오차 `< 0.6ms`, `85/85` 파드 `Ready`, `14/14` ArgoCD `Synced/Healthy` | [03. 트러블슈팅 & 버그 로그](./03-troubleshooting-buglog.md) · [04-reconcile-ip-drift.yml](../infra/ansible/playbooks/04-reconcile-ip-drift.yml) |
| **4** | **[Phase 1] 문서 감사 · 기술스택 총람 · 스트림 해부서** | Phase 1 시점 버그(`26건`) 정합성 검증 + 기술스택 총람(`05`) + 외부 요청 4대 스트림·`P0~P2` 시스템 검토(`06`) 신설 | [05. 기술스택 총람](./05-tech-stack-adoption-and-roles.md) · [06. 요청 스트림 & 시스템 검토](./06-request-stream-and-system-review.md) |
| **5** | **[Phase 1] 아키텍처 Q&A & SRE GameDay 5대 가설** | 개발자 vs 시스템·옵스 2관점·3도메인 구조 정립 및 복합 장애 5대 실험 설계 | 본 문서 (`07`) |
| **6** | **[Phase 2, 11-30] Apple Silicon → Ubuntu x86_64 KVM 이식** | `libvirt`/KVM 7-VM 백엔드 · KSM(`7.60 GiB` 절감) · `qcow2`(`-83.3%`) · `k6`(`28.29 req/s`) · 이식 버그 9건(`Bug #27~#35`, 누적 `35건`) · `x86-01~04` | [08. ARM64 vs x86_64 이식 가이드](./08-arm64-vs-x86-migration-guide.md) |
| **7** | **[Phase 2, 11-30] GitHub ARC (`v0.15.1`) + S3 & 비용 분석** | `ubuntu` K8s 3개 저장소 Scale Set(`min=0`, DinD, Run `46334107538` `12s` 실증) · `assets-storage` 5번째 버킷 · `Fig. 7` + 캡처 22종 · 비용·절감 추산서(`10`) · 품질 게이트(`check-docs.py`) | [09. GitHub ARC & S3 가이드](./09-github-arc-and-s3-assets-guide.md) · [10. 비용 분석 & 절감 추산서](./10-github-cost-and-savings-analysis.md) |

---

## 2. 아키텍처 관점 Q&A — 개발자 vs 시스템 엔지니어 vs 시스템 옵스

### Q1. 이 프로젝트에는 개발자 관점과 시스템 엔지니어 관점으로 2개의 프로젝트가 존재하는 것 같은데 맞나?
### Q2. 시스템 옵스도 결국 그(시스템 엔지니어) 관점 아닌가?

**결론부터 말하면, 두 질문 모두 맞다.**
* **역할(관점) 기준으로는 정확히 2개 프로젝트**이다: **시스템·옵스 관점(플랫폼 공급자, 비중 ~95%)** 과 **개발자 관점(플랫폼 소비자, 비중 ~5%)** 이다. 시스템 엔지니어와 시스템 옵스(Platform / SRE / Infra Ops)는 클러스터와 기반 환경을 **설계·구축·자동 복구·관제**하는 동일한 공급자 편에 속한다.
* **아키텍처(장애 반경·순환 의존성) 기준으로는 3개 도메인**으로 나뉜다. 시스템·옵스 내부를 다시 **클러스터 외부 관리 평면(`macprod-ops`)** 과 **클러스터 내부 플랫폼(`macprod-cp-1..3`, `wk-1..3`)** 으로 의도적으로 쪼개 두었기 때문이다.

```mermaid
flowchart LR
    subgraph SYS_OPS["시스템·옵스 관점 (플랫폼 공급자 ~95%)"]
        direction TB
        subgraph EXT["도메인 1: 외부 관리 평면 (macprod-ops)"]
            OPS["HAProxy :80/:6443 · SeaweedFS S3<br/>CNCF Zot · Gitea · Vault/SSH CA · k6"]
        end
        subgraph K8S["도메인 2: 클러스터 내부 플랫폼 (cp-1..3 · wk-1..3)"]
            PLAT["kubeadm HA · Cilium eBPF · Gateway API<br/>ArgoCD/Rollouts · ESO · Kyverno · CNPG · Velero · LGTM"]
        end
        OPS <-->|"S3 백업 · 이미지 · GitOps · 시크릿 · Ingress"| K8S
    end

    subgraph DEV["개발자 관점 (플랫폼 소비자 ~5%)"]
        APP["도메인 3: apps/order-service + tests/k6<br/>FastAPI · Dockerfile · Helm/Kustomize · Canary SLO"]
    end

    K8S <==>|"5대 계약 인터페이스<br/>(공급망 · 트래픽 · 시크릿/DB · 관측성 · 오버레이)"| APP
```

#### 왜 시스템·옵스 내부를 `macprod-ops`와 Kubernetes 클러스터로 분리했는가?
클러스터가 완전히 망가졌을 때(`etcd` 쿼럼 상실, `cp-1..3` 장애, `Pod` 재기동 불가 등) **복구의 재료가 클러스터 안에만 있으면 순환 의존성(Circular Dependency)으로 영구 복구 불능**에 빠진다.
* 따라서 AWS 프로덕션의 **NLB/ALB · S3 · ECR · GitHub · Secrets Manager · Bastion** 에 해당하는 기반 서비스를 클러스터 밖 단일 평면(`macprod-ops`)에 격리했다.
* 실제 내부 Gitea(`http://<OPS_IP>:3000`) 안에서도 저장소가 이미 `macprod/gitops`(시스템·옵스 소유)와 `macprod/order-service`(개발자 소유) 2개로 분리되어 운영된다.

### 2.1 2개 관점 × 3개 도메인 매핑표

| 관점 (역할) | 시스템 도메인 | 담당 계층 · VM | 소유 경로 | 핵심 책임 |
| :--- | :--- | :--- | :--- | :--- |
| **시스템·옵스**<br>*(플랫폼 공급자, ~95%)* | **외부 관리 평면** | `L0~L3` (`macprod-ops`) | `infra/packer/`, `infra/ansible/`, `scripts/` | 하드웨어·VM 프로비저닝, DHCP/NTP(`chrony`) 자동 복구, HAProxy, S3/Zot/Gitea/Vault/SSH CA 운영 |
| **시스템·옵스**<br>*(플랫폼 공급자, ~95%)* | **클러스터 내부 플랫폼** | `L4~L5` (`cp-1..3`, `wk-1..3`) | `infra/terraform/`, `platform/bootstrap/`, `platform/gitops/` | 3-Master HA K8s, Cilium eBPF/Gateway, GitOps, ESO/Kyverno 보안, CNPG/Velero DR, LGTM 관측성 |
| **개발자**<br>*(플랫폼 소비자, ~5%)* | **비즈니스 워크로드** | `L6` (`apps` 네임스페이스) | `apps/order-service/`, `tests/k6/canary-load.js` | 비즈니스 API(`main.py`), 컨테이너 빌드, K8s 매니페스트(`Deployment`/`Rollout`), 부하 스크립트 |

### 2.2 두 관점이 맞물리는 5대 계약(Interface) 경계

개발자와 시스템·옵스가 같은 저장소(`vol1_Infra`)에 공존하지만, 실제로는 다음 5가지 명확한 경계(계약)를 통해서만 상호작용한다.

| 계약 영역 | 개발자가 제공하는 것 (소비자) | 시스템·옵스가 제공하는 것 (공급자) | 실제 검증 데모 |
| :--- | :--- | :--- | :--- |
| **1. 공급망 · 이미지** | `Dockerfile`, 고정 버전 태그(`v1.0.0`), Git 커밋 | `Trivy` 취약점 검사, `Zot` 사설 레지스트리, `Kyverno` `:latest`/특권 차단 | `Demo 4` |
| **2. 트래픽 · 배포** | `Rollout`, `HTTPRoute`, `order-service` 컨테이너 포트 `:8000` | `HAProxy :80` → `Cilium Envoy :30080` → `Argo Rollouts` 가중치 분할 | `Demo 2` |
| **3. 시크릿 · DB 연결** | 코드 내 평문 비밀 없이 환경변수(`DB_*`, `API_KEY`) 소비 | `Vault KV` → `ESO` K8s `Secret` 동기화, `CNPG` `order-db-rw` HA 승격 | `Demo 3`, `Demo 4` |
| **4. 관측성 · SLO** | `/metrics`, JSON stdout 로그, OTLP 트레이스, `/healthz`·`/livez` | `Prometheus`/`Loki`/`Tempo` 수집, 5xx 감지 시 자동 롤백(`AnalysisTemplate`) | `Demo 2`, `k6` |
| **5. 환경 이식성** | 환경 독립적 `apps/order-service/k8s/base/` 유지 | `overlays/local-m4` vs `overlays/cloud-eks` Kustomize 스위치 | `01-ADR` |

> **실무 멀티레포 분리 기준**: 현 저장소는 1인 학습·포트폴리오·원클릭(`make up`) 재현성을 위해 모노레포를 택했으나, 팀 규모로 확장할 때는 **① `infra-provisioning` (`infra/`+`scripts/`) ② `platform-gitops` (`platform/`) ③ `app-order-service` (`apps/`)** 3-Repo 모델로 분리할 수 있도록 디렉터리 경계가 이미 나뉘어 있다.

---

## 3. 외부 요청 4대 스트림 & 현재 시스템 검토 핵심 요약

세부 단계와 실제 코드·매니페스트 라인 매핑은 [06. 외부 요청 스트림 & 현재 시스템 심층 검토](./06-request-stream-and-system-review.md)에서 다루며, 본 절에서는 아키텍처 검토의 핵심 요점만 압축한다.

### 3.1 외부 요청 수신 시 4대 병렬 스트림
1. **Data Plane (`HTTP → DB`)**: 클라이언트 → Tart `vmnet` → `macprod-ops` HAProxy(`:80`) → `wk-1..3` Cilium Envoy(`hostNetwork :30080`) → `HTTPRoute`(`100/0` 또는 카나리 가중치) → Cilium eBPF 소켓 맵(`kube-proxy` 없음) → `order-service` FastAPI → `CNPG order-db-rw` Primary → Standby WAL 스트리밍 & SeaweedFS `cnpg-backups` 아카이브.
2. **Observability 4갈래 병렬 스트림**: 단일 요청 1건이 ① Prometheus 메트릭 스크랩(`/metrics`) ② `stdout` JSON → Promtail → Loki ③ OTLP gRPC → OTel Collector → Tempo ④ 커널 소켓 플로우 → Cilium Hubble UI 로 동시 수집.
3. **Control Plane & GitOps**: API 호출(`HAProxy :6443` → `cp-1..3`), Gitea Git Webhook/폴링(`180s`) → ArgoCD 자동 동기화, Vault KV → ESO(`60s` 주기) Secret 갱신.
4. **Zero-Trust 운영 SSH**: 로컬 `~/.ssh/macprod_user_ed25519.pub` → Vault `ssh-client-signer/sign/macprod-admin` → 단기 인증서(`5m`~`1h`) 서명 → `sshd` CA 검증 접속 (`PasswordAuthentication no`).

### 3.2 현재 시스템 심층 검토에서 확인된 주요 구조적 리스크 (`P1~P2`)

`Bug #26`(`chrony` 절전 시계 드리프트) 해결 이후 클러스터는 `85/85` 파드 `Ready`, `14/14` ArgoCD `Synced/Healthy`로 건강한 상태이나, 프로덕션 기준에서 다음 보완 과제가 도출되었다.

| 우선순위 | 식별된 약점 (실측 근거) | 프로덕션 장애 시 리스크 |
| :--- | :--- | :--- |
| **P1** | **`macprod-ops` 단일 VM SPOF** | `HAProxy`, `SeaweedFS`, `Vault`, `Zot`, `Gitea`가 단일 VM에 공존하여 장애 시 외부 진입점·백업·인증·배포 동시 마비 |
| **P1** | **내부 암호화(TLS) 미적용** | `cert-manager`(`macprod-internal-ca`)는 배포되었으나 발급 `Certificate` `0개` — `:30080` Gateway, Vault `:8200`, S3 `:8333`, OTel→Tempo 전 구간 평문 HTTP |
| **P1** | **`main.py` 요청당 DB 연결 + `/healthz` 결합** | [main.py](../apps/order-service/app/main.py)가 매 요청 `psycopg2.connect()` 및 `ensure_schema()`를 실행하고, `/healthz`가 `SELECT 1`을 수행하여 DB 지연 시 전 파드 엔드포인트 동시 탈락 위험 |
| **P1** | **보안 위생 (평문 키·정적 SSH 키·PSS `baseline`)** | `ops` VM 내 Vault `init.json` 평문 보관, 기본 자격증명 사용, 정적 `~/.ssh/macprod_ed25519` 키 잔존, `apps` 네임스페이스 PSS `enforce: baseline` |
| **P2** | **운영성 공백 (`metrics-server` 부재 · 커널 불일치 · 단일 RWO 관측성 PVC)** | `kubectl top`/HPA 동작 불가, `cp-1`/`wk-2`(`7.0.0-43-generic`) vs 타 노드(`6.17.0-14-generic`) 커널 드리프트, 관측성(`Prometheus`/`Loki`/`Tempo`) 단일 노드 `local-path` RWO 고정, `etcd` 스냅샷 실복원 미검증 |

---

## 4. 대규모 장애 · 복합 가설 SRE GameDay 5대 실험 로드맵

### Q3. 뭔가 거대 가설이나 실제 프로덕션급 복합 문제를 만나보고 싶은데 방법이 있을까?

기존의 `Demo 1`~`Demo 6`은 **단일 장애를 주입했을 때 자동 복구가 성공하는지** 확인하는 기능 검증이었다. 프로덕션급 대형 사고는 **여러 약점이 한꺼번에 연쇄 작용을 일으킬 때(Cascading Failure · Gray Failure)** 발생하므로, 아래와 같은 **SRE GameDay(카오스 실험)** 로 기존 설계의 가정을 정면으로 깨 보는 것이 가장 효과적이다.

### 4.1 5대 대규모 복합 가설 시나리오

| # | 실험 가설 | 타격 대상 (실제 시스템 약점) | 재현 · 장애 주입 방법 | 예상 연쇄 반응 (Cascading Failure) | 근본 해결 · 아키텍처 개선 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **1** | **DB 커넥션 고갈 & Readiness Probe Death Spiral** | `main.py`의 요청당 `psycopg2.connect()` + `/healthz`의 `SELECT 1` 결합 | `k6`를 `150~300 VUs`로 상향 + DB에 `pg_sleep` 지연 또는 `max_connections` 축소 주입 | 커넥션 풀 부재로 PG 연결 포화 → `SELECT 1` 지연/실패 → `/healthz 503` → **3개 파드 모두 Service Endpoint 탈락** → 전체 트래픽 `503` 폭주 | CNPG `Pooler`(PgBouncer) 도입, 앱 커넥션 풀링 + `ensure_schema()` 기동 시 1회 분리, `/readyz` 경량화, `metrics-server` + HPA |
| **2** | **`etcd` 과반수(2/3) 상실 & SeaweedFS S3 실복원(DR)** | 백업만 확인하고 **복원을 한 번도 해 보지 않은** `etcd` 스냅샷(`69 MB`) | `cp-2`·`cp-3` 동시 정지 또는 `etcd` 데이터 디렉터리 손상 후 S3 `terraform-state/etcd-backups/` 스냅샷 내려받기 | API 서버 전면 응답 불가 · Raft 쿼럼 영구 상실 — 단순 `make reconcile`로는 복구 불가하며 수동 재구성 필요 | `etcdutl snapshot restore` → 단일 멤버 클러스터 부팅 → `cp-2`/`cp-3` 멤버 재합류 → Raft ID/Peer URL 불일치 및 ArgoCD 상태 드리프트 해결 Runbook화 |
| **3** | **Gray Failure (`tc netem`) & 3Gi PVC `DiskPressure`** | 노드 완전 다운이 아닌 **느린 패킷 손실**과 소용량 `local-path` `3Gi` 한계 | 대상 VM NIC에 `tc qdisc add dev ... root netem delay 800ms 200ms loss 25%` 주입 + `order-db` 더미 데이터로 `3Gi` PVC `95%` 포화 | 완전 정지보다 치명적인 **HAProxy 백엔드 Flapping · `etcd` Leader Election 폭주 · CNPG Replication Lag 급증** → 강제 Failover 시 유실(RPO) 발생 및 디스크 풀 쓰기 중단 | `etcd` heartbeat/election 튜닝, DB 디스크 알람 + `Alertmanager` 외부 웹훅 연결, WAL 적체 한계 및 RPO 실측 기준 수립 |
| **4** | **외부 관리 평면(`macprod-ops`) 10분 전면 마비 (SPOF 붕괴 순서 실측)** | 6종 기반 서비스가 몰려 있는 **`macprod-ops` SPOF** | `tart stop macprod-ops` 실행 후 `0초 → 1분 → 5분 → 10분` 구간별 클러스터 생존 기능 실측 | 외부 `:80/:6443` 즉시 단절 — 반면 **워커 `:30080` 직접 진입 시 클러스터 내부 서비스는 얼마나 버티는가?**, `Cilium k8s-service-host`, ESO `refreshInterval(60s)`, CNPG WAL 로컬 적체 및 복귀 시 자동 수렴 여부 관찰 | 외부 평면 HA(Keepalived VRRP 이중 HAProxy) vs 단일 진입점 한계 문서화, Vault/S3 장애 시 앱 Grace Period 설계 |
| **5** | **파드 탈취 가정 횡적 이동(Lateral Movement) 침투 & Zero-Trust 검증** | Default-Deny `CiliumNetworkPolicy` · 내부 TLS · 런타임 탐지 부재 | `apps/order-service` 파드 내부에서 `vault:8200`, `argocd`, `prometheus`, `order-db:5432`, `gitea:3000`, `seaweedfs:8333` 접근 경로 전수 스캔 | `apps` 파드가 아무 네트워크 제약 없이 클러스터 내 제어·관측 평면 및 외부 S3/Git 엔드포인트까지 도달 가능한 경로 노출 | 네임스페이스별 Default-Deny + 최소 허용 `CiliumNetworkPolicy` 적용 → Hubble UI `DROPPED` 확인 + 내부 TLS + `Tetragon` eBPF 런타임 차단 |

### 4.2 권장 GameDay 실행 표준 사이클 (6단계)

매 실험은 다음 6단계 루프로 수행하여 **가설 → 장애 실측 → 코드/인프라 개선 → 재검증**의 폐루프를 완성한다.

```mermaid
flowchart LR
    S1["1. 가설 & 종료 조건<br/>명문화"] --> S2["2. 베이스라인 메트릭<br/>수집 (k6/Grafana)"]
    S2 --> S3["3. 장애 · 부하 주입<br/>(tc / stop / stress)"]
    S3 --> S4["4. 붕괴 타임라인 기록<br/>& Blameless Postmortem"]
    S4 --> S5["5. 코드 · IaC 개선<br/>(Pooler / CNP / TLS 등)"]
    S5 --> S6["6. 동일 공격 재주입<br/>(개선 전/후 비교 검증)"]
```

1. **가설 명문화**: *"만약 X가 Y만큼 고장 나면, 시스템은 Z초 내에 복구되거나 혹은 A 지점에서 연쇄 붕괴할 것이다"*를 사전에 적는다.
2. **베이스라인 확보**: `k6` 정상 부하(`83 req/s` 내외)를 흘리며 Grafana/Hubble/HAProxy Stats 정상 지표를 저장한다.
3. **단일/복합 장애 주입**: 한 번에 시나리오 하나씩 주입하고, 멈춤 기준(Abort Criteria: 예. M4 호스트 메모리 압박 등) 초과 시 즉시 중단한다.
4. **Postmortem 기록**: "몇 초 시점에 어떤 컴포넌트가 먼저 timeout을 냈는지" 타임라인을 [03. 트러블슈팅 & 버그 로그](./03-troubleshooting-buglog.md) 또는 별도 포스트모템 문서로 남긴다.
5. **구조 개선 반영**: 확인된 병목·단일 장애점을 IaC(`platform/` 또는 `apps/`)로 수정한다.
6. **재주입 회귀 검증**: 동일한 부하·장애를 다시 걸어 장애 폭주 없이 버텨 내는지 전후 지표를 비교한다.

---

## 5. 관련 문서 안내

* 전체 문서 출발점 · L0~L6 인계 가이드: [00. 인프라 인수인계 & 운영 가이드](./00-handover-guide.md)
* 계층별 스택 선정 근거 및 AWS EKS Parity: [01. 아키텍처 및 기술 스택 선정 근거 (ADR)](./01-architecture-and-stack-adr.md)
* `make up` 및 6대 데모 실행 Runbook: [02. Demo 실행 가이드](./02-demo-runbook.md)
* 구축·복구 과정 실전 26대 버그 해부: [03. 트러블슈팅 & 버그 로그](./03-troubleshooting-buglog.md)
* 실시간 웹 UI 8종 · CLI 8종 실물 검증 캡처: [04. 실측 검증 & 실시간 웹 UI·CLI 캡처 증빙](./04-verification-evidence.md)
* 전 기술스택 도입 의도 · 역할 · 장애 영향: [05. 기술스택별 사용 의도 · 역할 · 운영 영향 총람](./05-tech-stack-adoption-and-roles.md)
* 외부 요청 4대 스트림 & `2026-11-28` 헬스체크 전체 상세: [06. 외부 요청 스트림 & 현재 시스템 심층 검토](./06-request-stream-and-system-review.md)
