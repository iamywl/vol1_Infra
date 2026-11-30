# 05. 기술스택별 사용 의도 · 역할 · 운영 영향 총람

본 문서는 `vol1_Infra`(**안 A: 단일 HA 코어 `Prod-in-a-Mac`**)를 구성하는 모든 기술 스택을 **최하위 하드웨어(L0)부터 워크로드(L6)까지 계층 순**으로 정리하고, 각 도구의 **도입 의도(Why)**, **핵심 역할(Role)**, **대안 비교**, **상주 VM·포트·정의 파일**, **장애 시 영향 및 복구 경로**를 실무 기준으로 기술한다. 모든 버전의 단일 진실 원천(SSOT)은 [cluster.yaml](../infra/config/cluster.yaml)이다.

> 시각적 요약 카드 슬라이드는 [Fig. 5 (L0~L4)](./diagrams/slide-05-tech-stack-roles-infra-core.png) · [Fig. 6 (L5~L6)](./diagrams/slide-06-tech-stack-roles-platform-app.png), 기술 선정 배경(ADR)은 [01-architecture-and-stack-adr.md](./01-architecture-and-stack-adr.md)를 참고한다.

---

## 1. 전체 기술스택 매트릭스 (L0 → L6 한눈에 보기)

| 계층 | 기술 스택 · 버전 | 상주 위치 | 핵심 역할 | Cloud Parity (AWS) |
|---|---|---|---|---|
| **L0** | **Apple M4 Max** (`ARM64`, 16C / 128 GB) | 물리 호스트 | 단일 호스트에 7 VM (`17 vCPU · 48 GB`) 수용 (`~80 GB` 여유) | Bare-metal / Nitro Host |
| **L1** | **Cirrus Labs Tart `v2.31.0`** | Mac 호스트 | `Apple Virtualization.framework` 기반 ARM64 VM 하이퍼바이저 | AWS Nitro Hypervisor |
| **L2** | **Ubuntu `24.04.4 LTS` ARM64** + **`chrony`** | 전 7 VM | 독립 Linux 커널(`6.17`/`7.0`), `systemd`, `makestep 1.0 -1` 시각 보정 | Amazon Linux 2023 ARM64 |
| **L2** | **Terraform `v1.5.7`** (2-Layer) | Mac 호스트 | L1(`local-m4` VM/SSH) + L2(`platform-state` S3/Vault/SSH CA) 선언 | Terraform AWS + EKS |
| **L2~L3** | **Ansible `2.18.14`** (Playbook `01~05`) | Mac → 전 7 VM | OS 튜닝, `ops` 스택, `kubeadm HA`, IP/시계 드리프트 복구, SSH CA | EC2 UserData / SSM |
| **L3** | **Docker Compose** + `macprod-ops-bootstrap` | `macprod-ops` | 클러스터 외부 5개 영속 컨테이너 기동·재기동 `.sdx` 자가치유 | AWS Managed Services |
| **L3** | **`containerd 2.2.1`** | `cp-1..3`, `wk-1..3` | Kubernetes CRI 런타임 및 Zot `:5000` TLS/mirror(`certs.d`) 처리 | `containerd` on EKS |
| **L3 (`ops`)** | **HAProxy `3.0-alpine`** | `macprod-ops` | L4 API HA(`:6443 → cp-1..3`) · HTTP Ingress(`:80 → wk:30080`) · `:8404` Stats | AWS NLB + ALB |
| **L3 (`ops`)** | **SeaweedFS `4.55`** (`S3` + `Filer`) | `macprod-ops` | `:8333` S3 버킷 5종 + `:8888` Filer 바이너리 캐시 (외부 영속 스토리지) | Amazon S3 |
| **L3 (`ops`)** | **CNCF Zot `v2.1.2`** + **Trivy CLI** | `macprod-ops` | `:5000` ARM64 사설 OCI 레지스트리 & 푸시 전 CVE 보안 게이트 | Amazon ECR + Inspector |
| **L3 (`ops`)** | **Gitea `1.22`** | `macprod-ops` | `:3000` HTTP / `:2222` SSH GitOps · 앱 소스 저장소 (Git 원본) | GitHub / CodeCommit |
| **L3 (`ops`)** | **HashiCorp Vault `1.18.3`** | `macprod-ops` | `:8200` KV v2 시크릿, K8s Auth, `ssh-client-signer` SSH CA (1~8h) | AWS Secrets Manager |
| **L3 (`ops`)** | **Grafana `k6 v2.4.0`** | `macprod-ops` | 클러스터 외부 Bastion 부하 테스트 (`30 VU`, SLO 게이트 검증) | 동일 (`k6`) |
| **L4** | **Kubernetes `v1.32.13`** + **`etcd 3.5.24`** | `cp-1..3`, `wk-1..3` | `kubeadm` 3-Master Stacked `etcd` HA 쿼럼 & 매일 `02:15` S3 백업 | Amazon EKS Control Plane |
| **L4** | **Cilium `1.20.5`** + **Hubble UI** | 전 K8s 노드 | `kube-proxy` 대체 eBPF 데이터플레인(`10.244.0.0/16`) + L3/L4/L7 플로우 관제 | Cilium CNI on EKS |
| **L4** | **Gateway API `v1.6.3`** + **Cilium Envoy** | `wk-1..3` | `worker=true` 전용 `hostNetwork :30080` L7 라우팅 & 카나리 분할 | AWS LB Controller / Gateway API |
| **L4** | **CoreDNS** · **cert-manager `v1.21.3`** · **local-path `v0.0.31`** | K8s 내부 / `wk-1..3` | `*.macprod.internal` 동적 DNS, `ClusterIssuer`, RWO 로컬 PVC 프로비저닝 | CoreDNS · ACM · EBS CSI |
| **L5** | **ArgoCD `10.18.2`** (`v3.6.2`) | `wk-1..3` | `macprod-root` App-of-Apps(`Wave 0~4`) 14개 애플리케이션 선언 수렴 | ArgoCD on EKS |
| **L5** | **Argo Rollouts `2.43.12`** | `wk-1..3` | Gateway API 플러그인 기반 카나리(25%→60%) & PromQL 자동 롤백 | 동일 |
| **L5** | **External Secrets `2.15.0`** (`ESO`) | `wk-1..3` | Vault `secret/apps/*` ↔ K8s `Secret` 30초/1분 주기 무중단 동기화 | ESO + Secrets Manager |
| **L5** | **Kyverno `3.10.0`** (`v1.20` CEL) | `wk-1..3` | `ValidatingPolicy`로 `:latest`·특권 상승·리소스 누락 파드 Admission 차단 | Kyverno / VAP |
| **L5** | **CloudNativePG `0.29.2`** (`PG 16.6`) | `wk-1..3` | 3-인스턴스(`3Gi`) 스트리밍 HA DB, 자동 Failover, Barman S3 백업 | Amazon RDS / Aurora Multi-AZ |
| **L5** | **Velero `12.2.5`** + **Kopia** | `wk-1..3` | 네임스페이스 리소스 및 `local-path` RWO PVC를 SeaweedFS S3로 백업·복원 | Velero EBS / AWS Backup |
| **L5** | **Prometheus + Alertmanager** (`kps 93.9.0`) | `wk-1..3` | `15s` 클러스터·앱(`ServiceMonitor 10s`) 시계열 수집 & 카나리 SLO 판정 | Amazon Managed Prometheus |
| **L5** | **Grafana `v13.3.1`** | `wk-1..3` | 메트릭(Prometheus)·로그(Loki)·트레이스(Tempo) 통합 대시보드 (`:80`) | Amazon Managed Grafana |
| **L5** | **Loki `7.7.0`** + **Promtail `6.17.1`** | `wk-1..3` + 전 K8s | 전 노드 컨테이너 JSON 로그 수집 및 영속 인덱싱 (`5Gi` + S3 버킷) | CloudWatch Logs / Loki |
| **L5** | **Tempo `1.24.4`** + **OTel `0.182.0`** | `wk-1..3` | OTLP gRPC(`:4317`) 수신 분산 트레이싱 저장(`5Gi`, `1536Mi` 상한) | AWS X-Ray / Tempo |
| **L6** | **FastAPI (`order-service v1.0.0`)** + **Kustomize** | `wk-1..3` | ARM64 3-레플리카 실증 MSA, CNPG 연동, `/metrics`·OTel·카나리 데모 앱 | ECS / EKS 마이크로서비스 |
| **L5~L6** | **GitHub ARC `v0.15.1`** (`Scale-to-Zero`, `DinD`) | `ubuntu` K8s (`arc-*`) | GitHub Actions 자체 호스팅 에페메럴 CI 러너 (상세: [09문서](./09-github-arc-and-s3-assets-guide.md)) | AWS CodeBuild / Self-Hosted ARC |

---

## 2. L0~L2 물리 · 하이퍼바이저 · OS · IaC 계층

### Apple M4 Max (`16 Core ARM64 / 128 GB RAM / macOS 15.7.4`)
* **도입 의도**: 클라우드 비용(`$0/월`) 없이 단일 워크스테이션 위에서 3-Master HA와 전체 관측성 스택(Prometheus/Loki/Tempo/CNPG 3노드)을 동시 구동하려면 충분한 메모리 대역폭과 코어 수가 필요하다.
* **핵심 역할**: 7개 가상 머신에 `17 vCPU · 48 GB RAM · 260 GB Sparse Disk`를 할당하고도 호스트 여유 메모리 약 `80 GB`(Swap `0`)를 보존하는 물리 실행 기반이다.

### Cirrus Labs Tart `v2.31.0` (`Apple Virtualization.framework`)
* **도입 의도**: `Kind`나 `Docker Desktop`처럼 단일 리눅스 VM 내부에 컨테이너로 노드를 흉내 내는 방식으로는 실제 `systemd`, 커널 `sysctl`, 멀티 커널 장애(`tart stop`), `sshd` 보안 정책을 검증할 수 없다.
* **핵심 역할**: macOS 커널의 **Apple HVF(Virtualization.framework)** 를 직접 호출해 `x86` 에뮬레이션 손실 없이 독립 리눅스 커널 7대를 네이티브 ARM64 속도로 구동한다. 가상 스위치 `vmnet Softnet`(`192.168.67.0/24`)을 통해 VM 간 L2 통신과 Mac 호스트 브리지를 제공한다.
* **대안 비교**: `UTM/QEMU`(에뮬레이션 오버헤드·CLI 자동화 불편), `Multipass`(다중 노드 K8s·OCI 이미지 캐시/제어 스크립트 연동성에서 `Tart` 우위).
* **정의 및 장애 영향**: [ops-vm-ctl.sh](../scripts/ops-vm-ctl.sh)가 `cluster.yaml`에 정의된 `macprod-*` 7대만 제어하며, `vmnet Softnet`은 비DHCP VIP와 Gratuitous ARP를 차단한다(`Bug #03` → 외부 HAProxy로 해결).

### Ubuntu `24.04.4 LTS` ARM64 + `chrony` (`10-macprod-makestep.conf`)
* **도입 의도**: `Talos Linux` 같은 불변 OS보다 실제 실무 Linux 서버(`systemd`, `containerd`, `kubelet`, `sshd_config.d`, `/etc/hosts`) 트러블슈팅 역량과 재현성을 직접 다루기 위해 범용 LTS를 채택했다.
* **핵심 역할**: 전 7개 VM의 게스트 OS로 동작한다. 커널 모듈(`overlay`, `br_netfilter`), `swapoff -a`, DNS 장애를 유발하던 `apt-daily-upgrade.timer` 마스킹(`Bug #10`), 그리고 **Mac 절전 복귀 시 24시간 시계 지연을 즉시 보정하는 `makestep 1.0 -1` 설정(`Bug #26`)** 을 포함한다.
* **정의 파일**: [roles/common/tasks/main.yml](../infra/ansible/roles/common/tasks/main.yml), [04-reconcile-ip-drift.yml](../infra/ansible/playbooks/04-reconcile-ip-drift.yml).

### Terraform `v1.5.7` (2-Layer IaC 분리)
* **도입 의도**: VM 생성과 클러스터 내부/외부 플랫폼 상태(S3/Vault/K8s)를 단일 State에 넣으면 부트스트랩 순환 의존성이 발생한다.
* **핵심 역할**:
  * **Layer 1 (`infra/terraform/local-m4`)**: `macprod-*` 7개 Tart VM 생성·리소스 할당(`tart set`), 초기 SSH 키(`~/.ssh/macprod_ed25519`) 생성, Ansible 인벤토리(`hosts.ini`, `generated.yml`) 렌더링([local-m4/main.tf](../infra/terraform/local-m4/main.tf)).
  * **Layer 2 (`infra/terraform/platform-state`)**: `macprod-ops` SeaweedFS `terraform-state` 버킷에 원격 State를 저장하면서 Vault KV v2(`secret/apps/order-service`), Kubernetes Auth, SSH CA(`ssh-client-signer`), K8s 네임스페이스·Quota/LimitRange를 선언한다([platform-state/main.tf](../infra/terraform/platform-state/main.tf)).

### Ansible `2.18.14` (Playbook `01~05`)
* **도입 의도**: VM이 부팅된 이후 OS 수준 설정, 컨테이너 구성, `kubeadm` HA 클러스터링, 그리고 DHCP IP가 바뀌었을 때의 멱등 복구는 선언적 구성 관리 도구로 분리해야 반복 실행(`reconcile`)이 안전하다.
* **핵심 역할**:
  * [01-prepare-all.yml](../infra/ansible/playbooks/01-prepare-all.yml)(공통 OS·시계 튜닝), [02-ops-node.yml](../infra/ansible/playbooks/02-ops-node.yml)(`ops` 스택 + `k6` 배포)
  * [03-k8s-cluster.yml](../infra/ansible/playbooks/03-k8s-cluster.yml)(3-Master `kubeadm` HA + 워커 조인 + `etcd` S3 백업 cron)
  * [04-reconcile-ip-drift.yml](../infra/ansible/playbooks/04-reconcile-ip-drift.yml)(재부팅 IP·SAN·Vault·CoreDNS·Cilium·`chrony` 복구)
  * [05-configure-ssh-ca.yml](../infra/ansible/playbooks/05-configure-ssh-ca.yml)(Vault SSH CA 신뢰 및 패스워드 인증 차단)

---

## 3. L3 컨테이너 런타임 & `macprod-ops` 외부 관리 평면 (`2C / 6 GB / 35 GB`)

`macprod-ops`는 Kubernetes에 가입하지 않는 **외부 관리 평면(Out-of-Cluster Management Plane)** 이다. 클러스터가 전소하거나 API 서버가 중단돼도 Git 저장소, OCI 이미지, Vault 시크릿, Terraform 상태, `etcd`·PG·Velero 백업을 보전하기 위해 분리했다.

### Docker Compose + `macprod-ops-bootstrap.service` & `containerd 2.2.1`
* **Docker Compose & systemd (`macprod-ops`)**: `HAProxy`, `SeaweedFS`, `Zot`, `Gitea`, `Vault` 5개 컨테이너를 단일 호스트 스택으로 구동한다([docker-compose.yml.j2](../infra/ansible/roles/ops-stack/templates/docker-compose.yml.j2)). 재부팅 시 `macprod-ops-bootstrap.service`가 0바이트 `.sdx` 정리 → `docker compose up -d` → Vault Auto-Unseal → S3 버킷 확인을 수행한다.
* **`containerd 2.2.1` (`cp-1..3`, `wk-1..3`)**: Kubernetes v1.32 CRI 런타임(`SystemdCgroup = true`)이며, `/etc/containerd/certs.d/<OPS_IP>:5000/hosts.toml`을 통해 Zot 사설 레지스트리를 신뢰·조회한다([k8s-node](../infra/ansible/roles/k8s-node/tasks/main.yml)).

### HAProxy `3.0-alpine` (외부 L4/L7 로드밸런서)
* **도입 의도**: `vmnet Softnet`의 비DHCP VIP 차단 제약(`Bug #03`) 때문에 MetalLB/Keepalived 대신 클러스터 외부 단일 진입점 프록시가 필요했다.
* **핵심 역할 및 포트**:
  * `:6443` (`k8s_api`, TCP mode): `macprod-cp-1..3:6443` 라운드로빈 분산 및 `1s` 간격 2회 실패 시 `DOWN` 격리(Demo 1 무중단 장애 우회).
  * `:80` (`http_ingress`, HTTP mode): `macprod-wk-1..3:30080` Envoy 리스너로 HTTP `/healthz`(`200,404`) 헬스체크 후 분산.
  * `:8404` (`stats`): 실시간 백엔드 상태·세션 대시보드 제공.
* **장애 시 영향**: HAProxy 중단 시 외부 `kubectl`, `.kube/config`, 외부 HTTP Ingress 접근이 모두 끊긴다(내부 파드 간 CNI 통신은 유지).

### SeaweedFS `4.55` (`S3 :8333` + `Filer :8888`)
* **도입 의도**: `MinIO` 커뮤니티 이미지·바이너리 배포 중단(`Bug #01`)에 따라 공식 `linux/arm64` 멀티아키텍처 Apache 2.0 S3 호환 스토리지를 채택했다.
* **핵심 역할 및 포트**:
  * `:8333` S3 API: `terraform-state`(State + `etcd` 스냅샷), `cnpg-backups`(CNPG Basebackup/WAL), `velero-backups`(Velero Kopia), `loki-chunks`(Loki 청크), `assets-storage`(Git LFS 대체 에셋) 5개 버킷 호스팅.
  * `:8888` Filer: `/assets/gatewayapi-plugin-linux-arm64` 캐싱을 제공해 오프라인/재부팅 시 Argo Rollouts 플러그인 51회 재시도 장애(`Bug #17`)를 제거했다.
* **장애 시 영향**: 중단 시 신규 Terraform Apply, `etcd`/CNPG/Velero 백업·복구 및 Rollouts 재기동 시 플러그인 다운로드가 실패한다(`bootstrap-ops.sh`가 0바이트 `.sdx` 자동 복구).

### CNCF Zot `v2.1.2` + `Trivy CLI` (`:5000`)
* **도입 의도**: `Harbor` 공식 이미지가 `linux/amd64` 전용(`Bug #02`)이므로 경량 ARM64 네이티브 CNCF OCI 레지스트리가 필요했다.
* **핵심 역할**: `:5000`에서 `apps/order-service` ARM64 이미지를 호스팅하며, [bootstrap-all.sh](../scripts/bootstrap-all.sh) 빌드 파이프라인에서 `Trivy CLI`가 푸시 전 `HIGH/CRITICAL` CVE 스캔 게이트를 수행해 취약 이미지 유입을 사전 차단한다.

### Gitea `1.22` (`:3000` HTTP / `:2222` SSH)
* **도입 의도**: 외부 GitHub PAT나 인터넷 장애와 무관하게 로컬에서 GitOps Push → Webhook/Sync → Revert 롤백 데모(`Demo 2`)를 완결하기 위함이다.
* **핵심 역할**: `macprod/gitops`(클러스터 14개 애플리케이션 선언)와 `macprod/order-service` 소스 저장소를 호스팅한다.

### HashiCorp Vault `1.18.3` (`:8200`)
* **도입 의도**: 평문 Kubernetes `Secret` Git 커밋을 막고, 별도 SSH Bastion/Teleport 데몬 증설 없이 중앙 시크릿·동적 인증서 체계를 일원화하기 위함이다.
* **핵심 역할**: File Backend(`/vault/file`) 기반 영속 KMS로서 (1) `secret/` KV v2 저장 + `kubernetes` Auth를 통한 ESO 연동, (2) **`ssh-client-signer` SSH CA 엔진**으로 1~8시간 유효 단기 `ed25519` 사용자 인증서 발급을 담당한다.
* **장애 시 영향**: Vault가 `sealed` 상태이면 `Demo 4` 시크릿 회전·ESO 신규 동기화·`make ssh-cert` 인증서 신규 발급이 실패한다(기존 발급된 K8s Secret과 유효 시간 내 SSH 인증서는 유지; `make reconcile`로 자동 Unseal).

### Grafana `k6 v2.4.0` (`macprod-ops` CLI)
* **도입 의도**: 클러스터 내부 파드로 부하를 주면 측정 대상(`order-service`)과 워커 CPU·CNI 대역폭을 경합하므로 외부 Bastion 단일 Go 바이너리로 경량 부하를 인가해야 한다([canary-load.js](../tests/k6/canary-load.js)).
* **핵심 역할**: `macprod-ops`에서 `127.0.0.1:80`(HAProxy)을 거쳐 `order.macprod.internal` 엔드포인트(`GET` + 25% `POST`)를 타격해 `http_req_failed < 5%`, `p(95) < 500ms` SLO 게이트를 검증한다.

---

## 4. L4 Kubernetes HA 코어 & eBPF 네트워킹 계층

### Kubernetes `v1.32.13` (`kubeadm`, `kubelet`) + `etcd 3.5.24` (`cp-1..3`)
* **도입 의도**: `k3s` 대신 실제 프로덕션에서 마주하는 `kubeadm` 인증서 SAN 관리, `etcdctl` 쿼럼 진단, 컨트롤 플레인 Static Pod 복구를 그대로 검증하기 위함이다.
* **핵심 역할**: 3개 Control Plane(`cp-1` Bootstrap 리더, `cp-2`/`cp-3` HA)이 Stacked `etcd 3.5.24` Raft 쿼럼을 구성해 1대 강제 종료 시에도 `2/3` 쓰기 가용성을 유지하며(`Demo 1`), 매일 `02:15` cron([etcd-s3-backup.sh.j2](../infra/ansible/roles/k8s-ha-cluster/templates/etcd-s3-backup.sh.j2))으로 `etcd` 스냅샷(`69 MB`)을 SeaweedFS `terraform-state/etcd-backups/`에 업로드한다.

### Cilium `1.20.5` (`eBPF CNI`) + Hubble UI (`kube-system`)
* **도입 의도**: 전통적 `iptables` 기반 `kube-proxy` 대신 커널 `eBPF`로 `O(1)` 서비스 라우팅을 수행하고, 별도 패킷 덤프 없이 L3/L4/L7 플로우를 시각화하기 위함이다([install-core.sh#L41-72](../platform/bootstrap/install-core.sh#L41-L72)).
* **핵심 역할**: `kubeProxyReplacement: true`, `cluster-pool` IPAM(`10.244.0.0/16`)으로 전 노드 파드 네트워킹을 처리하며, `Hubble Relay + UI`가 `http://hubble.macprod.internal`에서 서비스 간 통신(`forwarded`/`dropped`)과 포트를 실시간 가시화한다.

### Gateway API `v1.6.3` + Cilium Envoy (`wk-1..3 hostNetwork :30080`)
* **도입 의도**: `Ingress-Nginx`의 유지보수 축소와 표준 `Gateway API` 전환 추세를 따르고, `vmnet Softnet`에서 별도 L2 LoadBalancer IP 없이 멀티 워커 인그레스 HA를 구현하기 위함이다.
* **핵심 역할**: 워커 전용 라벨(`node-role.kubernetes.io/worker=true`) 노드의 호스트 `:30080` 포트에 `cilium-envoy`를 바인딩해(`DaemonSet`), `*.macprod.internal` `HTTPRoute`(`argocd`, `grafana`, `hubble`, `order`) 라우팅과 Argo Rollouts 가중치 분할(`stable:100 / canary:0` ↔ `75 / 25`)을 집행한다([cilium-gateway.yaml](../platform/bootstrap/cilium-gateway.yaml)).

### CoreDNS · `cert-manager v1.21.3` · `local-path-provisioner v0.0.31`
* **CoreDNS (`kube-system`)**: `install-core.sh`와 `04-reconcile-ip-drift.yml`이 `# BEGIN MACPROD HOSTS` 블록으로 `*.macprod.internal` 10개 도메인을 현재 `ops_ip`로 자동 패치해, 클러스터 내부 파드(ESO, ArgoCD, Rollouts)가 IP 변경 시에도 도메인으로 `macprod-ops`에 접속하게 한다.
* **`cert-manager v1.21.3` (`cert-manager`)**: `ClusterIssuer`(`macprod-internal-ca`, `selfSigned`) 기반 내부 TLS 인증서 발급 인프라를 제공한다([cert-manager-issuer.yaml](../platform/gitops/components/platform-configs/cert-manager-issuer.yaml)). *(현재 `Certificate` 리소스 발급 확대는 향후 개선 과제로 남아 있다 — [06문서](./06-request-stream-and-system-review.md) 참고.)*
* **`local-path-provisioner v0.0.31` (`local-path-storage`)**: 기본 `StorageClass`(`local-path`, `ReadWriteOnce`)로서 각 워커 노드의 `/opt/local-path-provisioner` 디렉터리를 CNPG(3Gi×3), Loki(5Gi), Tempo(5Gi), Velero 테스트 PVC로 동적 바인딩한다.

---

## 5. L5 플랫폼 서비스 (GitOps · 보안 · DB/DR · 관측성)

### ArgoCD `10.18.2` (`v3.6.2`) & Argo Rollouts `2.43.12`
* **ArgoCD (`argocd`)**: `macprod-root` App-of-Apps(`Sync Wave 0~4`)를 통해 Gitea `macprod/gitops` 저장소와 클러스터 상태를 자동 동기화(`prune: true`, `selfHeal: true`)하는 14개 애플리케이션의 단일 제어 엔진이다([root-app.yaml](../platform/gitops/root-app.yaml)).
* **Argo Rollouts (`argo-rollouts`)**: `gatewayAPI` 플러그인(`v0.18.0`, SeaweedFS Filer 캐시)으로 Envoy `HTTPRoute` 가중치를 점진 조정하고, [analysis-template.yaml](../apps/order-service/k8s/base/analysis-template.yaml)의 활성 파드 기준 `min` non-5xx 성공률(`< 0.90`) 감지 시 즉시 `RolloutAborted` 및 100% 안정 버전 롤백을 자동 집행한다(`Demo 2`).

### External Secrets Operator `2.15.0` & Kyverno `3.10.0` (`v1.20` CEL)
* **External Secrets (`external-secrets`)**: `ClusterSecretStore(vault-backend)`를 통해 `order-service-env`(30s 주기) 및 `order-db-app-creds`(1m 주기)를 Vault KV v2로부터 가져와 K8s `Secret`으로 무중단 동기화한다([vault-cluster-secret-store.yaml](../platform/gitops/components/platform-configs/vault-cluster-secret-store.yaml)).
* **Kyverno (`kyverno`)**: Kyverno `v1.20`에서 레거시 `ClusterPolicy`가 제거됨에 따라(`Bug #12`) 네이티브 CEL `ValidatingPolicy` 3종을 사용한다([kyverno-policies.yaml](../platform/gitops/components/platform-configs/kyverno-policies.yaml)). `disallow-latest-tag`, `require-resource-requests-limits`, `disallow-privilege-escalation` 규칙을 `apps` 네임스페이스에만 적용한다.

### CloudNativePG `0.29.2` (`PostgreSQL 16.6` × 3) & Velero `12.2.5` (`Kopia`)
* **CloudNativePG (`cnpg-system` / `apps`)**: `order-db` 3-노드 HA 클러스터(워커 3대 분산, 각 `3Gi local-path`)를 운영하며 `Primary` 장애 시 자동 `Standby` 승격 및 `barmanObjectStore`를 통해 SeaweedFS `cnpg-backups` S3 버킷에 Basebackup/WAL 아카이브를 저장한다([order-db.yaml](../platform/gitops/components/cnpg-cluster/order-db.yaml)).
* **Velero + Kopia (`velero`)**: 클러스터 매니페스트와 `local-path` RWO 호스트 경로 데이터(`node-agent` DaemonSet + Kopia 파일시스템 백업)를 `velero-backups` S3 버킷으로 백업·복원해 네임스페이스 단위 재해 복구를 보장한다([07-velero.yaml](../platform/gitops/apps/07-velero.yaml)).

### LGTM + OpenTelemetry 통합 관측성 (`observability`)
* **Prometheus + Alertmanager (`kube-prometheus-stack 93.9.0`)**: `15s` 클러스터/노드 메트릭 및 `ServiceMonitor`(`order-service` `/metrics` `10s`)를 스크랩해 시계열 저장하며, Argo Rollouts 카나리 자동 판정의 근거 데이터를 공급한다([08-kube-prometheus-stack.yaml](../platform/gitops/apps/08-kube-prometheus-stack.yaml)).
* **Grafana `v13.3.1`**: Prometheus · Loki · Tempo 데이터소스를 단일 포털(`http://grafana.macprod.internal`)로 통합 시각화한다.
* **Loki `7.7.0` + Promtail `6.17.1`**: 전 6개 K8s 노드에서 컨테이너 JSON 표준출력 로그를 `Promtail` DaemonSet이 수집해 `Loki`(`SingleBinary`, `512Mi`, `5Gi` RWO PVC)에 저장한다([09-loki.yaml](../platform/gitops/apps/09-loki.yaml), [10-promtail.yaml](../platform/gitops/apps/10-promtail.yaml)).
* **Tempo `1.24.4` + OTel Collector `0.182.0`**: 앱이 보낸 OTLP gRPC(`:4317`) 트레이스를 `otel-collector`가 배치·메모리 제어 후 `Tempo`(`1536Mi` OOM 해소, `5Gi` RWO PVC)로 전달한다([11-tempo.yaml](../platform/gitops/apps/11-tempo.yaml), [12-otel-collector.yaml](../platform/gitops/apps/12-otel-collector.yaml)).

---

## 6. L6 실증 워크로드 & 멀티환경 이식성

### FastAPI `order-service v1.0.0` & Kustomize (`local-m4` ↔ `cloud-eks`)
* **도입 의도**: 단순 `nginx` 정적 컨테이너 대신 **DB 읽기/쓰기 · Vault 동적 시크릿 소비 · Prometheus 메트릭 · JSON 구조 로그 · OTel 분산 트레이싱 · 카나리 오류율 카오스 주입(`SIMULATE_ERROR_RATE`)** 이 모두 결합된 실증 마이크로서비스가 필요했다([main.py](../apps/order-service/app/main.py)).
* **핵심 역할**:
  * `topologySpreadConstraints`(`maxSkew: 1`) + `PodDisruptionBudget`(`minAvailable: 2`)을 적용해 워커 3대에 1파드씩 균등 배치된다([rollout.yaml](../apps/order-service/k8s/base/rollout.yaml)).
  * `apps/order-service/k8s/base/`를 공유한 채 `overlays/local-m4`(Zot `:5000` 이미지)와 `overlays/cloud-eks`(AWS ECR 경로)만 분리해 클라우드 이식성(Cloud Parity)을 검증한다.
