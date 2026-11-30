# 11. 맥북 ↔ 우분투 서버 연결 · 네트워크 토폴로지 가이드

한 줄로 요약하면 **맥북(`ywlee-macbookpro`)은 작업용 리모컨이고, 우분투 서버(`2404`)가 실제 24시간 가동 인프라 본체**이다. 두 장비는 단일 클러스터로 묶여 있지 않으며, **Tailscale VPN(SSH)** 과 **GitHub**를 매개로 연결되어 독립적으로 동작한다.

---

## 1. 한눈에 보는 역할 분담 (`2026-11-30` 실측 기준)

| 구분 | 호스트 / 사양 | 네트워크 IP | 현재 가동 상태 | 담당 역할 |
|---|---|---|---|---|
| **맥북 (리모컨 / 개발 PC)** | `ywlee-macbookpro`<br>Apple M4 Max (16C / 128 GB) | Tailscale `100.117.4.8` | 로컬 Tart VM 7대 **전부 `stopped`** | 코드·문서 편집, `git push`, `ssh ubuntu` 원격 CLI 제어 (맥 자원 미사용) |
| **우분투 서버 (인프라 본체)** | `2404` (`ssh ubuntu`)<br>Intel i5-8500 (6C / 31 GiB) | Tailscale `100.82.92.115`<br>LAN `192.168.0.12`<br>Bridge `192.168.67.1` | 7-VM KVM **running**<br>K8s 6노드 **`Ready`**<br>ARC 리스너 **3개 `Running`** | 3-Master HA K8s(`v1.32.13`), ArgoCD 14앱, SeaweedFS 5버킷, GitHub ARC 러너 24시간 운영 |
| **GitHub (외부 제어/저장소)** | `github.com/iamywl` | HTTPS `:443` | Public / Private 저장소 | 소스코드 호스팅 + Actions 워크플로 큐 + Scale Set API 중개 |

---

## 2. 전체 연결 토폴로지

```mermaid
flowchart LR
    subgraph MAC["맥북 (ywlee-macbookpro · M4 Max)"]
        M_WORK["코드 작성 · git push · CLI 제어<br/>Tailscale IP: 100.117.4.8"]
        M_TART["로컬 Tart VM 7대<br/>(전부 stopped · 꺼져 있음)"]
    end

    GH["GitHub (github.com/iamywl)<br/>소스 저장소 + Actions 큐"]

    subgraph UBU["우분투 서버 (호스트명 2404 · i5-8500 / 31 GiB)"]
        U_HOST["Ubuntu 24.04 호스트<br/>Tailscale: 100.82.92.115 / LAN: 192.168.0.12<br/>~/vol1_Infra"]
        subgraph NET["내부 가상망 virbr-macprod (192.168.67.0/24 · 외부 격리)"]
            OPS["macprod-ops (.10)<br/>HAProxy · SeaweedFS S3 · Vault · Zot · Gitea"]
            CP["macprod-cp-1..3 (.11~.13)<br/>3-Master HA K8s v1.32.13 (Ready)"]
            WK["macprod-wk-1..3 (.21~.23)<br/>ArgoCD 14앱 + GitHub ARC 리스너 3개 가동 중"]
        end
    end

    M_WORK -- "① ssh ubuntu (Tailscale 암호화 터널)" --> U_HOST
    M_WORK -- "② git push / workflow 실행" --> GH
    U_HOST -- "③ git pull 동기화" --> GH
    WK <-- "④ Outbound HTTPS 443 Long-Poll<br/>(잡 당겨와서 실행 후 파드 0개 회수)" --> GH
```

---

## 3. 3대 연결 경로 상세

### 3-1. 경로 ① — 맥 ↔ 우분투 직접 연결 (`Tailscale VPN + SSH`)
* **VPN 오버레이**: 맥북(`100.117.4.8`)과 우분투(`100.82.92.115`)가 Tailscale 사설 메시 망으로 연결되어 집 밖(카페·외부망)에서도 별도 DDNS 없이 동일 호스트명으로 접속한다.
* **SSH 클라이언트 설정** (맥북 `~/.ssh/config`):
  ```sshconfig
  Host ubuntu
      HostName 100.82.92.115
      User ywlee
      IdentityFile ~/.ssh/id_ed25519
      ServerAliveInterval 60
  ```
* **내부망 격리 주의**: 우분투 내부의 7개 KVM VM(`192.168.67.10~23`)은 `virbr-macprod` 사설 NAT 브리지 뒤에 격리되어 있다. 따라서 맥북에서 `192.168.67.10`으로 직접 접속할 수 없으며, `ssh ubuntu` 진입 후 제어하거나 `ssh -L` 로컬 포트포워딩으로 연결한다.

### 3-2. 경로 ② — 맥 → GitHub → 우분투 간접 연결 (`Git + ARC`)
* **코드 동기화**: 맥에서 작업 후 `git push origin main`을 실행하면 GitHub에 반영되고, 우분투 `~/vol1_Infra`는 `git pull --ff-only`로 동일 커밋 SHA를 맞춘다.
* **CI 실행 (`GitHub ARC`)**: 맥북이 워크플로를 트리거하면 우분투 K8s `arc-systems` 리스너 3개(`arc-vol1-infra`, `arc-k-startup`, `arc-noveler`)가 **우분투 → GitHub 방향 아웃바운드 HTTPS `:443` Long-Poll**로 잡을 당겨와 워커 파드(`dind`)에서 실행 후 `0`개로 회수한다.

### 3-3. 경로 ③ — 우분투 호스트 내부 가상망 (`virbr-macprod`, `192.168.67.0/24`)

| 노드 / 인터페이스 | 고정 IP (`virbr-macprod`) | 주요 노출 포트 / 역할 |
|---|---|---|
| **우분투 호스트 브리지** | `192.168.67.1` | KVM NAT 게이트웨이 (SSH CA 프록시, `virsh`, `.kube/config` 보유) |
| **`macprod-ops`** | `192.168.67.10` | `HAProxy` (`:80`, `:6443`, `:8404`), `SeaweedFS` (`:8333`, `:8888`), `Zot` (`:5000`), `Gitea` (`:3000`), `Vault` (`:8200`) |
| **`macprod-cp-1..3`** | `192.168.67.11 ~ .13` | 3-Master HA Kubernetes Control Plane + Stacked `etcd` |
| **`macprod-wk-1..3`** | `192.168.67.21 ~ .23` | `Cilium Envoy :30080`, ArgoCD 14앱, CNPG PG, LGTM 관측성, ARC 에페메럴 파드 |

---

## 4. 독립 동작 특성 & 다층 보안 경계

* **완전 독립 가동**: 맥북을 덮어 잠자기 모드로 두거나 전원을 꺼도 우분투 서버(`2404`)의 7개 KVM VM과 GitHub ARC 러너는 **24시간 중단 없이 계속 동작**한다.
* **3중 보안 경계**:
  1. **공유기 인바운드 포트 개방 `0`개**: K8s·SSH·GitHub ARC 모두 인바운드 포트를 열지 않고 Tailscale과 Outbound `:443`만 사용한다.
  2. **맥 → 우분투 구간**: Tailscale WireGuard 암호화 + Ed25519 키 인증(`Host ubuntu`).
  3. **우분투 → 7개 KVM VM 구간**: 격리 브리지(`192.168.67.0/24`) + Vault SSH CA(`1~8h` 단기 인증서, `PasswordAuthentication no`).

---

## 5. 실전 원격 제어 & 웹 UI 터널링 치트시트 (맥북 기준)

```bash
# 1) 맥북에서 우분투 클러스터 & ARC 상태 원격 점검
ssh ubuntu 'cd ~/vol1_Infra && make status'
ssh ubuntu 'cd ~/vol1_Infra && make arc-status'

# 2) 맥북 브라우저에서 우분투 내부 웹 UI 열기 (SSH 로컬 포트포워딩)
ssh -N \
  -L 8080:192.168.67.10:80 \
  -L 8404:192.168.67.10:8404 \
  -L 8200:192.168.67.10:8200 \
  -L 8888:192.168.67.10:8888 \
  ubuntu
# 접속 예시:
# - HAProxy Stats : http://127.0.0.1:8404/stats
# - Vault UI      : http://127.0.0.1:8200/ui
# - SeaweedFS UI  : http://127.0.0.1:8888/buckets/
# - Grafana / ArgoCD / Order : 맥북 /etc/hosts 에 "127.0.0.1 grafana.macprod.internal argocd.macprod.internal order.macprod.internal" 등록 후 :8080 접속
```

---

## 6. 호스트 ↔ 클러스터 CPU·메모리 장기 상관관계 크론 로깅 (1년 보관 + S3 백업)

우분투 물리 호스트(`ubuntu`)와 KVM K8s 클러스터의 CPU·메모리 관계를 1년(365일) 이상 왜곡 없이 추적하기 위해 구간 정렬(Window-aligned) 크론 로거를 운영한다.

* **왜 단순 타임스탬프가 아닌 구간 정렬을 쓰는가**:
  * 호스트 `/proc/stat` 누적 틱과 QEMU 프로세스 틱을 직전 실행(`.state.json`)과 차분해 **직전 `window_sec`(1분) 전체 평균 CPU** 를 계산함으로써 Prometheus `rate(...[1m])` 창과 일치시킨다.
  * 매 행에 `ts_epoch`, `ts_utc`, `window_sec`, `sample_mode`(`window`/`bootstrap`), 그리고 **`prom_lag_sec`(Prometheus 스크랩 시차)** 를 함께 기록해 시차 왜곡을 통제한다.
* **저장소 · 주기 · 1년 보관 & 자동 S3 백업**:
  * 수집 크론(`* * * * *`): [collect_host_cluster_corr.py](../scripts/host-metrics/collect_host_cluster_corr.py)가 `/var/log/macprod-correlation/corr-YYYY-MM.{csv,jsonl}`에 1분 단위로 누적한다.
  * 백업·아카이빙 크론(`03:15` 매일): [archive_and_backup_s3.py](../scripts/host-metrics/archive_and_backup_s3.py)가 지난 달 로그를 `.gz`로 압축(13개월 보관)하고 `macprod-ops` **SeaweedFS `s3://assets-storage/host-correlation/`** 으로 자동 업로드한다.
* **운영 명령 (`ubuntu` 호스트 `~/vol1_Infra`)**:
  ```bash
  make host-corr-install          # 1분 수집 + 매일 03:15 S3 백업 크론 등록 & 초기 1건 기록
  make host-corr-report           # 최근 7일 요약·피어슨 상관계수(r)·ARC 활성/유휴 비교
  DAYS=30 make host-corr-report   # 최근 30일 장기 분석
  make host-corr-backup           # SeaweedFS S3 즉시 동기화
  ```

---

* 관련 문서: [08. ARM64 vs x86_64 이식 가이드](./08-arm64-vs-x86-migration-guide.md) · [09. GitHub ARC & S3 가이드](./09-github-arc-and-s3-assets-guide.md) · [10. GitHub 비용 분석 & 절감 추산서](./10-github-cost-and-savings-analysis.md)
