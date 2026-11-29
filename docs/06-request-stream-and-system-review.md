# 06. 외부 요청 스트림 아키텍처 & 현재 시스템 심층 검토

본 문서는 두 부분으로 구성된다.
1. **외부 요청 수신 시 4대 스트림 아키텍처**: 외부 클라이언트가 본 플랫폼에 요청을 보낼 때 패킷·데이터·관측성·제어·SSH가 어떤 경로와 스트림을 따라 흐르는지 실제 매니페스트와 코드 기준으로 해부한다.
2. **현재 시스템 면밀 검토 (`2026-11-28` 실측 헬스체크 기반)**: 금일 라이브 점검에서 발견·수정 완료한 `Bug #26`(`chrony` 24시간 절전 지연)을 포함한 전수 점검 결과와 아키텍처 강점·보완 과제를 정리한다.

---

## Part 1. 외부 요청 수신 시 4대 스트림 아키텍처

### 1.1 Stream 1 — 외부 HTTP 애플리케이션 요청 데이터 스트림 (`Data Plane`)

외부 요청(`Host: order.macprod.internal`)이 들어와 `PostgreSQL`에 기록되고 응답으로 되돌아가는 전체 흐름이다.

```mermaid
sequenceDiagram
    autonumber
    participant Client as "외부 클라이언트 (Mac / k6)"
    participant Softnet as "Tart vmnet Softnet (192.168.67.0/24)"
    participant HAProxy as "macprod-ops HAProxy (:80)"
    participant Envoy as "Worker Cilium Envoy (hostNetwork :30080)"
    participant eBPF as "Cilium eBPF Datapath (10.244.0.0/16)"
    participant App as "order-service FastAPI (:8000)"
    participant PG as "CNPG order-db-rw (:5432)"
    participant S3 as "SeaweedFS S3 (:8333)"

    Client->>Softnet: HTTP 요청 + Host order.macprod.internal
    Softnet->>HAProxy: macprod-ops IP :80 전달
    HAProxy->>Envoy: http_ingress -> k8s_gateway_workers (wk-1..3:30080 RR)
    Envoy->>eBPF: macprod-gateway -> HTTPRoute order-service-route (100/0 or 75/25)
    eBPF->>App: kube-proxy 없이 eBPF 소켓 맵으로 order-service-stable 파드 선택
    App->>App: metrics_and_chaos_middleware 타이머 + SIMULATE_ERROR_RATE 검사
    App->>PG: psycopg2 connect(DB_HOST=order-db-rw) INSERT/SELECT orders
    PG-->>PG: Standby Pod WAL 스트리밍 복제 (order-db-2/3)
    PG-->>S3: Barman WAL 아카이브 (cnpg-backups 버킷)
    PG-->>App: 커밋 결과 반환
    App-->>Envoy: HTTP 200 / 201 JSON (FastAPIInstrumentor + JSON stdout + metric +1)
    Envoy-->>HAProxy: HTTP 응답 반환
    HAProxy-->>Client: 최종 HTTP 응답 전달
```

#### 단계별 실제 동작 및 정의 위치
1. **클라이언트 → Tart `vmnet Softnet`**: 클라이언트는 `http://<OPS_IP>`에 `Host: order.macprod.internal` 헤더(또는 `/etc/hosts`·CoreDNS 매핑)를 실어 보낸다. Softnet 가상 스위치는 VM 자신의 DHCP MAC/IP만 허용하므로(`Bug #03`), 모든 외부 트래픽은 단일 진입점인 `macprod-ops`(`192.168.67.25`)로 수렴한다.
2. **`macprod-ops` `HAProxy 3.0` (`frontend http_ingress` → `backend k8s_gateway_workers`)**: [haproxy.cfg.j2](../infra/ansible/roles/ops-stack/templates/haproxy.cfg.j2#L35-L50) 설정에 따라 2초 간격으로 `wk-1..3:30080`의 `/healthz`(`Host: healthz.macprod.internal`, `200`/`404` 허용)를 감시하고 살아 있는 워커에 라운드로빈 분산한다. (`k6` 부하 시 HAProxy Stats 기준 `wk-1..3` 세션 수가 `1,319 / 1,318 / 1,318`로 균등 분산됨을 실측 확인했다.)
3. **워커 `hostNetwork :30080` `Cilium Envoy` (`macprod-gateway`)**: [install-core.sh](../platform/bootstrap/install-core.sh#L53-L59)와 [cilium-gateway.yaml](../platform/bootstrap/cilium-gateway.yaml)에 의해 `worker=true` 노드 3대에만 `hostNetwork :30080` 리스너가 열린다. `Host` 헤더를 읽어 `order` / `argocd` / `grafana` / `hubble` `HTTPRoute`를 분기한다([gateway-routes.yaml](../platform/gitops/components/platform-configs/gateway-routes.yaml), [httproute.yaml](../apps/order-service/k8s/base/httproute.yaml)).
4. **트래픽 분할 (`HTTPRoute order-service-route`) & Cilium eBPF 포워딩**: 평시에는 `order-service-stable:100` / `order-service-canary:0`이며, `Demo 2` 카나리 배포 중에는 Argo Rollouts가 Gateway API 플러그인(`v0.18.0`)을 통해 `weight`를 동적 조정(`25%` 등)한다. Cilium `kubeProxyReplacement: true`가 `iptables` 체인 없이 eBPF 맵으로 3개 워커에 분산된 `order-service` 파드(`10.244.x.y:8000`)로 직접 라우팅한다.
5. **FastAPI `order-service` (`apps/order-service/app/main.py`) 엔드포인트별 분기**:
   * `GET /livez`: 프로세스 생존만 확인(DB 미접속).
   * `GET /healthz`: `get_conn()` → `SELECT 1;` 실행 후 성공 시 `200`, DB 장애 시 `503` 반환(Readiness Probe).
   * `GET /api/v1/version`: Vault → ESO가 주입한 환경변수(`API_KEY` 존재 여부 및 앞 8자 prefix), `APP_VERSION`, `pod`명 반환(DB 미접속).
   * `GET /api/v1/orders`, `POST /api/v1/orders`: `SIMULATE_ERROR_RATE` 카오스 확률 검사 후 `ensure_schema()` + `psycopg2.connect(host=order-db-rw)`로 `orders` 테이블 조회·삽입.
6. **CloudNativePG (`order-db-rw` → Primary Pod → Standby/S3)**: K8s `order-db-rw` 서비스가 현재 Primary 파드(`order-db-1` 또는 장애 승격된 노드)의 `:5432`로 연결하고, 트랜잭션 WAL은 Standby 파드 2대와 SeaweedFS `cnpg-backups` 버킷(`:8333`)으로 복제된다([order-db.yaml](../platform/gitops/components/cnpg-cluster/order-db.yaml)).

---

### 1.2 Stream 2 — 단일 HTTP 요청이 병렬 생성하는 4갈래 관측성 스트림 (`Observability Streams`)

외부 요청 1건이 처리되는 순간, 애플리케이션과 커널 계층에서는 4개의 독립 텔레메트리 스트림이 비동기로 흘러간다.

```mermaid
flowchart LR
    Req["외부 HTTP 요청"] --> Envoy["Cilium Envoy (:30080)"]
    Envoy --> App["order-service (:8000)"]

    Envoy -- "eBPF L3/L4/L7 이벤트" --> Hubble["Hubble Relay -> Hubble UI"]
    App -- "GET /metrics (10s 스크랩)" --> Prom["Prometheus (kps 93.9.0)"]
    Prom --> Grafana["Grafana 통합 대시보드"]
    Prom -- "PromQL non-5xx-ratio" --> Rollouts["Argo Rollouts 자동 롤백"]
    App -- "JSON stdout 로그" --> Promtail["Promtail DaemonSet"]
    Promtail -- "HTTP Push (:3100)" --> Loki["Loki SingleBinary (5Gi PVC)"]
    Loki --> Grafana
    App -- "OTLP gRPC (:4317)" --> OTel["OTel Collector (0.182.0)"]
    OTel -- "batch processor (:4317)" --> Tempo["Tempo (5Gi PVC, 1536Mi)"]
    Tempo --> Grafana
```

* **메트릭 스트림 (`Prometheus`)**: `metrics_and_chaos_middleware`([main.py#L107-L133](../apps/order-service/app/main.py#L107-L133))가 `http_requests_total` 카운터와 `http_request_duration_seconds` 히스토그램을 갱신한다(`/metrics` 자체 호출은 집계 제외). [servicemonitor.yaml](../apps/order-service/k8s/base/servicemonitor.yaml)이 10초마다 파드 `/metrics`를 스크랩해 Prometheus에 저장하고, Argo Rollouts [analysis-template.yaml](../apps/order-service/k8s/base/analysis-template.yaml)이 이 지표를 읽어 카나리 중단 여부를 결정한다.
* **로그 스트림 (`Promtail → Loki`)**: 동일 미들웨어가 `{"service":"order-service","version":...,"method":...,"path":...,"status":...,"duration_ms":...,"pod":...}` JSON 한 줄을 표준출력에 남긴다. 각 노드의 `Promtail` DaemonSet이 컨테이너 로그 파일을 tail해 `loki.observability.svc.cluster.local:3100`으로 전송한다([10-promtail.yaml](../platform/gitops/apps/10-promtail.yaml)).
* **분산 트레이싱 스트림 (`OTel → Tempo`)**: `FastAPIInstrumentor`가 요청 진입 시 Span을 생성하고 `BatchSpanProcessor`가 `OTLPSpanExporter(..., insecure=true)`로 `otel-collector` `:4317`에 비동기 전달한다. Collector의 `memory_limiter`·`batch` 파이프라인이 `tempo.observability.svc.cluster.local:4317`로 적재한다([12-otel-collector.yaml](../platform/gitops/apps/12-otel-collector.yaml)).
* **eBPF 네트워크 플로우 스트림 (`Cilium → Hubble`)**: 커널 eBPF 훅이 `Ingress → order-service(:8000) → postgresql(:5432)` 및 `otel-collector(:4317)` 흐름의 Verdict(`forwarded`/`dropped`)를 Hubble Relay로 전송해 `hubble.macprod.internal`에서 실시간 토폴로지로 확인한다.

---

### 1.3 Stream 3 · Stream 4 — 제어 평면 · GitOps · Zero-Trust SSH 스트림

* **Stream 3A (Kubernetes API 스트림)**: `kubectl` / 운영 CLI → `macprod-ops` `HAProxy :6443` (TCP, `1s` 체크/`2 fall`) → `cp-1..3:6443` `kube-apiserver` → **Kyverno CEL Admission Webhook**(`disallow-latest-tag`, `require-resource-requests-limits`, `disallow-privilege-escalation`) 검증 → Stacked `etcd 3.5.24` Raft 합의 저장.
* **Stream 3B (GitOps 수렴 & 시크릿 스트림)**: 개발자/데모 `git push` → `Gitea :3000 (macprod/gitops)` → `ArgoCD repo-server` 30초 폴링 / refresh → Wave별 리소스 적용 (`Argo Rollouts` · `CNPG` · `Velero`); 병행해 `ESO`는 `Vault :8200` KV v2를 `30s/1m`마다 읽어 K8s `Secret`을 갱신한다.
* **Stream 4 (Zero-Trust SSH 스트림)**: 운영자 `make ssh VM=<대상>` → [ops-vm-ctl.sh](../scripts/ops-vm-ctl.sh)가 인증서 만료 확인 후 필요 시 `Vault :8200 /v1/ssh-client-signer/sign/macprod-admin`으로 `1~8h` 단기 OpenSSH 인증서 발급 → 대상 VM `:22` `sshd`가 `/etc/ssh/sshd_config.d/10-macprod-ssh-ca.conf`(`PasswordAuthentication no`, `TrustedUserCAKeys /etc/ssh/trusted-user-ca-keys.pem`)로 서명·Principal(`admin`)·유효시간 검증 후 로그인 허용.

---

## Part 2. 현재 시스템 면밀 검토 (`2026-11-28` 실측 헬스체크 & 심층 감사)

### 2.1 금일 헬스체크 발견 이슈 (`Bug #26`) 및 수정 후 실측 상태

`2026-11-28 09:57 KST` 최초 점검 시 Mac 절전 복귀 직후 **7대 VM 전체 시계가 호스트 UTC 대비 약 24시간 26분(`87,957.59초`) 지연**되어 있었으며, 이로 인해 컨트롤러 리더 리스 만료·재시작(`cnpg-cloudnative-pg` 25회 등) 및 `order-db` 일시 Failover가 관찰되었다. [roles/common/tasks/main.yml](../infra/ansible/roles/common/tasks/main.yml)과 [04-reconcile-ip-drift.yml](../infra/ansible/playbooks/04-reconcile-ip-drift.yml)에 **`makestep 1.0 -1`** 영구 설정과 즉시 동기화를 반영한 뒤 `make stop && make reconcile`을 수행해 아래 정상 상태를 검증했다 (`2026-11-28 10:06 KST`).

| 점검 영역 | 실측 결과 (`2026-11-28` 수정 후 최종) | 상태 |
|---|---|---|
| **호스트 & 7 VM 기동** | Apple M4 Max `968 Gi` SSD 여유(2% 사용), Swap `0`, `7/7` VM `running` | 정상 |
| **전 VM 시각 동기화 (`chrony`)** | 호스트 `2026-11-28 01:06:07 UTC` 기준 전 7대 VM `makestep 1.0 -1` 적용, NTP 오차 `< 0.6ms` | 해결 완료 (`Bug #26`) |
| **Kubernetes 노드 & 파드** | `6/6` 노드 `Ready` (`v1.32.13`), 전체 `TOTAL_PODS=85`, **`NON_READY=0`** | 정상 |
| **`etcd` 3-노드 Raft 쿼럼** | `3.5.24`, Term `21`, Index `920566` 3노드 일치, DB `69 MB`, 오류 `0` | 정상 |
| **`kubeadm` 제어평면 인증서** | `apiserver`, `etcd`, `admin.conf` 잔여 `361d` (`2027-11-23`), 루트 CA `9y` | 정상 |
| **ArgoCD & 애플리케이션** | **`14 / 14` `Synced / Healthy`** | 정상 |
| **`macprod-ops` 외부 스택** | Docker 5종 컨테이너 Up, `empty_sdx=0`, Vault `sealed=false`, Zot `apps/order-service` | 정상 |
| **HAProxy & Gateway HTTP** | `cp-1..3` `L4OK`, `wk-1..3` `L7OK`; `order /healthz`·`version`·`argocd`·`grafana`·`hubble` 모두 `200` | 정상 |
| **CNPG · Velero · 보안** | `order-db` `3/3 Healthy` (`order-db-1`), Velero BSL `Available`, Kyverno 3정책 `Ready`, ESO 2시크릿 `SecretSynced`, `make demo-ssh` 통과 | 정상 |

### 2.2 아키텍처 강점 (프로덕션 수준 설계)
1. **외부 관리 평면 격리 + 콜드 복구 자가치유**: Terraform State, S3, Git, OCI, Vault를 클러스터 밖에 두고 `make reconcile` 한 번으로 DHCP IP·`kubeadm` SAN·Vault Auto-Unseal·CoreDNS·Cilium·SeaweedFS `.sdx`·SSH CA·`chrony` 시계까지 자동 치유한다.
2. **표준 기반 트래픽/보안 제어**: `kube-proxy` 없는 Cilium eBPF + `Gateway API v1.6.3`, Kyverno `v1.20` CEL 정책, Vault SSH CA 단기 인증서(`PasswordAuthentication=no`), 파드별 최저 성공률 기반 카나리 자동 롤백이 일관되게 연동된다.

### 2.3 면밀 검토를 통해 식별된 구조적 리스크 & 개선 백로그 (`P0` / `P1` / `P2`)

실제 시스템과 매니페스트·코드를 전수 대조해 확인한 보완 사항이다.

| 우선순위 | 항목 & 근거 위치 | 현재 상태 / 리스크 | 권장 개선 방향 |
|---|---|---|---|
| **P0 (해결됨)** | Mac 절전 시 VM 시계 지연 ([common](../infra/ansible/roles/common/tasks/main.yml), [04-reconcile](../infra/ansible/playbooks/04-reconcile-ip-drift.yml)) | 절전 복귀 후 24시간 지연 시 리스 만료·Failover·차트/인증서 시각 불일치 발생 | `10-macprod-makestep.conf` (`makestep 1.0 -1`) 및 `make reconcile` 스텝 동기화로 해결 완료 |
| **P1 (고가용성)** | `macprod-ops` 단일 VM SPOF | `HAProxy`, `Vault`, `SeaweedFS`, `Gitea`, `Zot` 5종이 단일 VM에 집약되어 `macprod-ops` 장애 시 외부 API/Ingress/S3/시크릿 중단 | 본 프로젝트는 Mac 1대 로컬랩(안 A)이므로 VM 2중화 대신 **Mac 호스트 타임머신/외장 백업 + `ops` 볼륨(`/opt/macprod`) 스냅샷 아카이브** 추가 권장 |
| **P1 (암호화/TLS)** | 내부·인그레스 평문 HTTP/gRPC ([gateway-routes.yaml](../platform/gitops/components/platform-configs/gateway-routes.yaml), [12-otel-collector.yaml](../platform/gitops/apps/12-otel-collector.yaml)) | `cert-manager` (`ClusterIssuer: macprod-internal-ca`)는 설치됐으나 실제 발급된 `Certificate`가 `0개`이며 Gateway(`:30080`), Vault(`:8200`), SeaweedFS(`:8333`), OTel(`insecure: true`)이 평문 통신 | `cert-manager`로 `*.macprod.internal` TLS 인증서를 발급해 Envoy HTTPS Listener(`:30443`) 및 Vault/Zot TLS 적용 |
| **P1 (앱 성능)** | `order-service` 매 요청 DB 커넥션 생성 ([main.py#L55-L83](../apps/order-service/app/main.py#L55-L83)) | `GET/POST /api/v1/orders` 호출마다 `psycopg2.connect()` 신규 TCP/TLS 핸드셰이크를 맺고 `ensure_schema()`(`CREATE TABLE IF NOT EXISTS`)를 매번 실행 | `psycopg2.pool.ThreadedConnectionPool` 도입 및 스키마 초기화는 앱 `lifespan` 기동 시 1회로 한정 |
| **P1 (보안 하드닝)** | Vault Auto-Unseal 평문 키 & 부트스트랩 정적 키 잔존 ([bootstrap-ops.sh.j2](../infra/ansible/roles/ops-stack/templates/bootstrap-ops.sh.j2), [cluster.yaml](../infra/config/cluster.yaml)) | `macprod-ops:/opt/macprod/vault/init.json`에 unseal 키·root token이 저장되고, 초기 `macprod_ed25519` 키가 `authorized_keys`에 잔류, `MacprodGitOps2026!` 등 고정 패스워드 사용 | 데모 이후 운영 전환 시 Vault KMS Auto-Unseal 또는 수동 Unseal 선택지 제공, `authorized_keys` 정리 플레이북 옵션 및 랜덤 시크릿 생성기 적용 |
| **P1 (PSS 경고)** | `apps` 네임스페이스 PSS `baseline` ([demo-04](../scripts/demos/demo-04-vault-eso-kyverno.sh)) | PodSecurity `warn: restricted` 경고가 출력되며(`Demo 4`), `order-service` 역시 `restricted` 프로필 기준(`runAsNonRoot`, `drop ALL`, `seccompProfile`) 미명시 구간 존재 | `order-service` `securityContext`를 `restricted` 수준으로 강화하고 `apps` 네임스페이스 정책 정합성 상향 |
| **P2 (관측/HPA)** | `metrics-server` 미설치 | `kubectl top nodes` 실행 시 `Metrics API not available` 반환(리소스 실시간 CLI 조회 및 HPA 사용 불가) | 로컬 랩 경량 `metrics-server`(`--kubelet-insecure-tls`) 애드온 선택 설치 추가 |
| **P2 (OS 일관성)** | VM 간 커널 버전 불일치 (`Bug #10` 이전 흔적) | `macprod-cp-1`·`wk-2`는 `7.0.0-43-generic`, 나머지 4개 K8s 노드는 `6.17.0-14-generic` 실행 중 | 차기 재생성 시 초기 cloud-init에서 `unattended-upgrades` 즉시 차단으로 전 노드 커널 동일성 보장 |
| **P2 (CNPG 업그레이드)** | `barmanObjectStore` 지원 중단 예고 (`Demo 3` 경고) | CNPG `0.29.2` 로그상 `barmanObjectStore`는 향후 `1.32.0`에서 제거 예정이며 Barman Cloud Plugin 마이그레이션 경고 출력 | 장기 업그레이드 로드맵에 CNPG Barman Cloud Plugin 전환 반영 |
| **P2 (DR·알림 고도화)** | 단일 노드 `local-path` RWO 관측성 & 실제 `etcd` 복구 훈련 부재 | `Prometheus`, `Loki`, `Tempo`가 단일 워커 로컬 디스크에 고정되고 `otel-collector`도 1 replica; Alertmanager 외부 웹훅 및 `etcdutl snapshot restore` 실복원 자동화 스크립트 미구현 | `etcd` 스냅샷 실복원 검증 스크립트(`demo-07` 후보) 및 Alertmanager 웹훅(Slack/Webhook) 예시 추가 |
