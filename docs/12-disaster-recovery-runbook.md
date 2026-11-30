# 12. 전체 시스템 붕괴 대비 재해 복구 Runbook (Disaster Recovery)

본 문서는 `vol1_Infra` 전체 인프라(`ubuntu` 물리 서버 · `macprod-ops` 외부 관리 평면 · 3-Master HA K8s · DB · GitHub ARC)가 장애 단계별로 붕괴했을 때 **무엇을 먼저 확인하고 어떤 순서로 복구해야 하는지** 정의한 실전 재해 복구(DR) 시나리오이다.

---

## 1. 장애 등급별 복구 매트릭스 & 진단 트리

| 등급 | 장애 범위 / 시나리오 | 핵심 생존 자산 | 목표 RTO | 목표 RPO | 1차 핵심 복구 경로 |
|---|---|---|---|---|---|
| **Tier 1** | 정전 · 호스트 재부팅 · DHCP IP/시계 드리프트 | 7개 VM `qcow2` · 전체 데이터 생존 | **`~3~5분`** | **`0`** | `make reconcile` |
| **Tier 2A** | 특정 K8s 네임스페이스 / RWO PVC 삭제 | `macprod-ops` (`s3://velero-backups/`) | **`~2분`** | 최근 Velero 백업 | Velero Restore (`demo-05` 패턴) |
| **Tier 2B** | `order-db` 1대 장애 또는 PG 3대 전멸 | Standby 노드 / `s3://cnpg-backups/` | `4초` (1대) / `~10분` (PITR) | **`0`** (스트리밍/WAL) | CNPG 자동 Failover 또는 PITR 복구 |
| **Tier 2C** | K8s 6노드 전멸 / `etcd` 쿼럼 영구 상실 | `macprod-ops` (S3 · Gitea · Vault · Zot) | **`~20~35분`** | 최근 `etcd` 스냅샷(`02:15`) | `make k8s && bootstrap && platform && arc-install` |
| **Tier 3** | `macprod-ops` 단독 붕괴 (SPOF 장애) | K8s 6노드 런타임 / GitHub IaC 원본 | `~5분` (재기동) / `~25분` (재구축) | IaC 선언 기반 복구 | `make ops && make platform && make reconcile` |
| **Tier 4A** | `ubuntu` 서버 OS 붕괴 / 디스크 손실 | **GitHub (`iamywl/vol1_Infra`) IaC** 100% | **`~45~60분`** | IaC 재구축 기준 | 신규 Ubuntu OS → `make up && arc-install` |
| **Tier 4B** | `ubuntu` 장기간 불능 시 맥북 긴급 대체 기동 | 맥북 `Apple M4 Max` 로컬 Tart VM 7대 (`stopped`) | **`~5~10분`** | 맥북 마지막 `stop` 시점 | 맥북에서 `make reconcile && make arc-install` |

```mermaid
flowchart TD
    START["장애 감지 (API/서비스/ARC 응답 없음)"] --> Q1{"1. ssh ubuntu 접속 가능한가?"}
    Q1 -- "아니오 (OS 붕괴 / NVMe 전소)" --> T4["Tier 4 발동<br/>4A: 신규 Ubuntu 전면 재구축<br/>4B: 맥북 M4 Max Tart VM 긴급 기동"]
    Q1 -- "예" --> Q2{"2. macprod-ops (192.168.67.10)<br/>HAProxy/Vault/S3/Gitea 정상인가?"}
    Q2 -- "아니오" --> T3["Tier 3 발동<br/>macprod-ops 복구 / 재생성"]
    Q2 -- "예" --> Q3{"3. virsh 7대 VM 모두 running 이고<br/>K8s 6/6 Ready인가?"}
    Q3 -- "재부팅/IP/시계/일부 VM 정지" --> T1["Tier 1 발동<br/>make reconcile 멱등 복구"]
    Q3 -- "K8s 노드/etcd 전멸" --> T2C["Tier 2C 발동<br/>K8s 재구축 + etcd/GitOps 복구"]
    Q3 -- "클러스터 Ready, 앱/DB/PVC만 손실" --> T2AB["Tier 2A/2B 발동<br/>Velero Restore / CNPG PITR"]
```

---

## 2. Tier 1 — 정전 · 재부팅 · IP/시계 드리프트 (`RTO ~3~5분`, `RPO 0`)

우분투 서버가 정전이나 커널 업데이트로 재부팅되어 VM이 멈췄거나, 내부 IP·Vault 봉인(`sealed`)·VM 시계(`chrony`)가 어긋난 경우이다.

### 진단
```bash
ssh ubuntu 'cd ~/vol1_Infra && sudo virsh list --all && make status'
```

### 복구 절차
1. **멱등 일괄 복구 실행**:
   ```bash
   ssh ubuntu 'cd ~/vol1_Infra && make reconcile'
   ```
   * 7대 KVM VM 순차 기동 → 인벤토리/IP 갱신 → `/etc/hosts` · `chrony makestep` → HAProxy · CoreDNS · Cilium · Vault Auto-Unseal · SeaweedFS `.sdx` 치유 · SSH CA를 한 번에 복원한다.
2. **상태 및 파생 서비스 확인**:
   ```bash
   ssh ubuntu 'cd ~/vol1_Infra && make status && make arc-status'
   ssh ubuntu 'tail -n 20 /var/log/macprod-correlation/cron.err.log'
   ```
3. **비정상 종료 후 재부팅된 컨테이너가 백오프에 걸렸다면**: ArgoCD에서 `platform-configs` 또는 `Init:Error` 파드 1회 삭제(`kubectl delete pod ...`)로 즉시 재수렴시킨다.

---

## 3. Tier 2 — Kubernetes 워크로드 · DB · 컨트롤 플레인 붕괴 (`macprod-ops` 생존)

클러스터 외부 관리 평면(`macprod-ops`: Gitea · SeaweedFS S3 · Vault · Zot)이 살아 있으므로 **모든 상태 백업과 선언 매니페스트가 온전한 상태**이다.

### Tier 2A — 네임스페이스 또는 `local-path` RWO PVC 실수 삭제 (`RTO ~2분`)
1. `macprod-ops` SeaweedFS `velero-backups`에 저장된 가용 백업 목록 확인:
   ```bash
   KUBECONFIG=~/vol1_Infra/.kube/config kubectl -n velero get backups.velero.io
   ```
2. 최신 정상 백업(`Completed`)으로 복원 리소스 생성 (예: `apps` 또는 대상 네임스페이스):
   ```bash
   cat <<'EOF' | KUBECONFIG=~/vol1_Infra/.kube/config kubectl apply -f -
   apiVersion: velero.io/v1
   kind: Restore
   metadata:
     name: emergency-restore-01
     namespace: velero
   spec:
     backupName: <COMPLETED_BACKUP_NAME>
     restorePVs: true
   EOF
   ```
   *(상세 검증 패턴: [scripts/demos/demo-05-velero-dr.sh](../scripts/demos/demo-05-velero-dr.sh))*

### Tier 2B — PostgreSQL `order-db` 장애 (`RTO 4초` 또는 `~10분 PITR`)
* **단일/일부 파드 장애**: `order-db`는 3-인스턴스 스트리밍 복제 HA이므로 `demo-03` 검증처럼 **약 `4초` 이내 Standby가 Primary로 자동 승격**하며 데이터 유실이 없다 (`RPO=0`).
* **3개 워커 DB PVC 동시 손실 (PITR 복구)**:
  1. `order-db`는 매일 `03:00` ScheduledBackup과 실시간 WAL 아카이브를 `s3://cnpg-backups/` (`http://s3.macprod.internal:8333`)에 저장한다([order-db.yaml](../platform/gitops/components/cnpg-cluster/order-db.yaml)).
  2. Gitea `macprod/gitops` 내 `order-db` 매니페스트의 `bootstrap`을 `recovery` (`barmanObjectStore` + `recoveryTarget.targetTime`) 모드로 전환 푸시하면 ArgoCD가 S3 Basebackup + WAL로부터 자동 복구한다.

### Tier 2C — K8s 6노드 전멸 / Stacked `etcd` 쿼럼 영구 상실 (`RTO ~20~35분`)
* **경로 A (`etcd` 스냅샷 직복원)**: `s3://terraform-state/etcd-backups/` (매일 `02:15` cron 저장)에서 최신 `.db`를 내려받아 `cp-1`에서 `etcdctl snapshot restore` 후 `cp-2`/`cp-3`를 재조인한다.
* **경로 B (권장: 선언적 GitOps 클린 재구축 — 가장 깔끔함)**:
  1. 손상된 K8s VM 6대(`cp-1..3`, `wk-1..3`)만 정리 후 재생성한다(`macprod-ops`는 유지).
     ```bash
     cd ~/vol1_Infra
     for vm in macprod-cp-1 macprod-cp-2 macprod-cp-3 macprod-wk-1 macprod-wk-2 macprod-wk-3; do
       sudo virsh destroy "$vm" || true
       sudo virsh undefine "$vm" --remove-all-storage || true
     done
     make tf-vms
     ```
  2. 클러스터·부트스트랩·플랫폼·ARC 순차 재배포:
     ```bash
     cd ~/vol1_Infra
     ansible-playbook -i infra/ansible/inventory/hosts.ini infra/ansible/playbooks/01-prepare-all.yml --limit k8s_cluster
     make k8s && make bootstrap && make platform && make arc-install
     ```
  3. Gitea `macprod/gitops`를 통해 ArgoCD `14/14` 앱이 자동 복원되며, 필요 시 Tier 2A/2B 절차로 DB/PVC 데이터를 S3에서 당겨온다.

---

## 4. Tier 3 — 외부 관리 평면 `macprod-ops` 단독 붕괴 (`SPOF`)

`macprod-ops`는 Vault · SeaweedFS S3 · Gitea · Zot · HAProxy가 집중된 단일 VM(`192.168.67.10`)이므로 중단 시 신규 `kubectl`, 외부 Ingress, 백업/시크릿 동기화가 정지한다.

* **Case 3A — VM 다운 / 컨테이너 오류 (디스크 데이터 생존)**:
  ```bash
  ssh ubuntu 'sudo virsh start macprod-ops || true'
  ssh ubuntu 'cd ~/vol1_Infra && make ops && make reconcile'
  ```
* **Case 3B — `macprod-ops` 디스크 완전 유실 (K8s 6노드는 생존)**:
  1. `macprod-ops` VM 재생성 후 `make ops`로 HAProxy·SeaweedFS(버킷 5종 자동 생성)·Zot·Gitea·Vault 초기화.
  2. `make platform`으로 Vault KV/K8s Auth/SSH CA·Gitea `gitops`/`order-service`·Zot 이미지를 재주입하고 `make reconcile && make arc-install` 실행 (`0`부터 외부 평면 재동기화).

---

## 5. Tier 4 — `ubuntu` 물리 서버 OS 붕괴 / 전면 재구축 (`Zero-to-Ready`)

전체 인프라 IaC, Ansible, GitOps 매니페스트, ARC 스크립트는 **GitHub(`iamywl/vol1_Infra`)에 100% 코드로 보관**되어 있으므로 서버가 완전히 초기화되어도 아래 절차로 동일 환경을 처음부터 그대로 재현할 수 있다.

### 경로 4A — 신규 Ubuntu 24.04에서 Zero-to-Ready 전면 재구축 (`RTO ~45~60분`)

1. **호스트 OS 필수 패키지 & 커널 튜닝 준비** (신규 Ubuntu 24.04 x86_64):
   ```bash
   sudo apt-get update && sudo apt-get install -y \
     qemu-kvm libvirt-daemon-system libvirt-clients virtinst cloud-image-utils \
     ansible make jq python3-yaml python3-boto3 git curl gh flock cron
   # Terraform, kubectl, helm 설치 + UFW virbr-macprod 허용 + Linux KSM 활성화
   printf 'w /sys/kernel/mm/ksm/run - - - - 1\nw /sys/kernel/mm/ksm/pages_to_scan - - - - 2000\nw /sys/kernel/mm/ksm/sleep_millisecs - - - - 50\n' \
     | sudo tee /etc/tmpfiles.d/ksm.conf
   sudo systemd-tmpfiles --create /etc/tmpfiles.d/ksm.conf
   ```
   *(상세 사전 구성 레퍼런스: [08. ARM64 vs x86_64 이식 가이드](./08-arm64-vs-x86-migration-guide.md))*
2. **저장소 복제 & GitHub 인증**:
   ```bash
   git clone https://github.com/iamywl/vol1_Infra.git ~/vol1_Infra
   cd ~/vol1_Infra && gh auth login
   ```
3. **전체 플랫폼 Zero-to-Ready 구축 + ARC + 상관관계 크론 복원**:
   ```bash
   make doctor && make up
   make arc-install
   make host-corr-install
   ```

### 경로 4B — `ubuntu` 장기 불능 시 맥북(`Apple M4 Max`) 긴급 페일오버 (`RTO ~5~10분`)

현재 맥북(`ywlee-macbookpro`)에는 로컬 **Tart VM 7대가 `stopped` 상태로 대기**하고 있다. `ubuntu` 수리·교체 동안 맥북에서 플랫폼과 GitHub ARC를 즉시 임시 인계받을 수 있다.

```bash
# 맥북(/Users/ywlee/sideproejct/INFRA/vol1_Infra)에서 실행
make reconcile        # 대기 중인 Tart VM 7대 기동 + IP/Vault/SSH CA 일괄 동기화
make arc-install      # (ubuntu 리스너 정지 확인 후) 맥북 K8s로 ARC 러너 임시 전환
```
*(주의: `ubuntu`가 살아 있을 때는 동일 GitHub Scale Set 이름 충돌 방지를 위해 양쪽에서 동시에 `arc-install` 상태를 유지하지 않는다.)*

---

## 6. 복구 완료 후 최종 검증 체크리스트

복구 작업이 끝나면 아래 6단계가 모두 통과해야 정상 서비스 복귀로 판정한다.

1. **VM · 노드 · 파드 수렴**: `make status` → `7/7 VM running`, `6/6 Nodes Ready`, 비정상 파드(`NON_READY`) `0`건.
2. **GitOps · 앱 · DB**: ArgoCD **`14/14` `Synced / Healthy`**, `curl -H "Host: order.macprod.internal" http://192.168.67.10/healthz` HTTP `200`.
3. **외부 평면 건전성**: Vault `sealed: false`, SeaweedFS S3 **5개 버킷**(`assets-storage`, `cnpg-backups`, `loki-chunks`, `terraform-state`, `velero-backups`) 존재.
4. **GitHub ARC 검증**: `make arc-status` → Controller + 3개 리스너 `Running`, `gh workflow run arc-ci-verify.yml -R iamywl/vol1_Infra` `success`.
5. **호스트 관측성**: `make host-corr-report` 정상 출력 및 `/var/log/macprod-correlation/cron.err.log` 오류 `0`건.
6. **핵심 HA / 보안 시나리오**: `make demo-ha && make demo-ssh` 통과.
