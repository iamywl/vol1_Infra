# 08. ARM64(Apple Silicon) vs x86_64(Ubuntu KVM) 아키텍처 차이 & 이식 가이드

본 문서는 `vol1_Infra` 플랫폼을 **Apple M4 Max (`ARM64` · `macOS` · `Tart HVF`)** 에서 **Ubuntu 24.04 (`x86_64` · `Linux` · `libvirt/KVM`)** 로 실제 이식·검증한(`2026-11-30`) 경험을 바탕으로, 양 환경의 차이를 **① CPU 명령어 집합(ISA)**, **② 호스트 OS·하이퍼바이저**, **③ 물리 자원 예산** 3가지 축으로 분리해 정리한 이식 기준서이다.

> [!IMPORTANT]
> **핵심 결론 (30초 요약)**
> * 실제로 아키텍처·플랫폼 분기가 필요했던 영역은 **`L0~L3` 하부 인프라 및 아티팩트 다운로드 4개 지점뿐**이다.
> * **`L4~L6`(Kubernetes v1.32.13, Cilium eBPF, ArgoCD 14대 앱, Vault/ESO, Kyverno, CloudNativePG, Velero, LGTM, FastAPI 앱)** 은 단 한 줄의 매니페스트 수정 없이 **양쪽 모두에서 100% 동일하게 동작**했다.
> * 이식 중 발생한 대부분의 트러블은 CPU(`arm64` ↔ `amd64`) 자체가 아니라 **호스트 툴체인 차이(`dash`/`Make 4.3`/`Terraform 1.17`)와 RAM 비율(`31 GiB` 환경의 CP 메모리 고갈)** 에서 비롯되었다.

---

## 목차
* [1. 한눈에 보는 계층별(L0→L6) 비교표](#1-한눈에-보는-계층별l0l6-비교표)
* [2. 축 1 — 순수 CPU 아키텍처(`arm64` vs `x86_64`) 차이](#2-축-1--순수-cpu-아키텍처arm64-vs-x86_64-차이)
* [3. 축 2 — 호스트 OS · 하이퍼바이저(`macOS/Tart` vs `Linux/libvirt`) 차이](#3-축-2--호스트-os--하이퍼바이저macostart-vs-linuxlibvirt-차이)
* [4. 축 3 — 하드웨어 자원 예산 & 메모리 튜닝 (`128 GB` vs `31 GiB` + KSM)](#4-축-3--하드웨어-자원-예산--메모리-튜닝-128-gb-vs-31-gib--ksm)
* [5. 실전 이식 과정의 어려움 & 오류 해결 9건 (`Bug #27` ~ `Bug #35`)](#5-실전-이식-과정의-어려움--오류-해결-9건-bug-27--bug-35)
* [6. 최적화 메트릭 정량화 & 실물 캡처 증빙 (`x86-01` ~ `x86-04`)](#6-최적화-메트릭-정량화--실물-캡처-증빙-x86-01--x86-04)
* [7. 양쪽 환경 실측 검증 대조표 & 운영 치트시트](#7-양쪽-환경-실측-검증-대조표--운영-치트시트)

---

## 1. 한눈에 보는 계층별(L0→L6) 비교표

`Makefile`과 [ops-vm-ctl.sh](../scripts/ops-vm-ctl.sh)가 호스트 OS(`Darwin` vs `Linux`)를 감지해 하부 VM 프로비저닝만 교체하고, 그 위 `Ansible → Kubernetes → GitOps` 계층은 단일 파이프라인으로 합류한다.

```mermaid
flowchart TB
    subgraph ARM["ARM64 경로 (macOS · local-m4)"]
        A0["L0: Apple M4 Max (16C / 128 GB RAM)"]
        A1["L1: Tart v2.31.0 + Apple HVF + vmnet Softnet"]
        A2["L2: cluster.yaml (48 GiB 할당 · 동적 DHCP)"]
        A0 --> A1 --> A2
    end

    subgraph X86["x86_64 경로 (Ubuntu · local-libvirt)"]
        X0["L0: Intel i5-8500 (6C / 31 GiB RAM + KSM)"]
        X1["L1: libvirt/QEMU-KVM + macprod-net NAT + UFW"]
        X2["L2: cluster-libvirt.yaml (26.5 GiB · 정적 MAC/IP)"]
        X0 --> X1 --> X2
    end

    ADAPTER["공통 어댑터: Makefile + scripts/ops-vm-ctl.sh + uname -m 동적 분기"]
    A2 --> ADAPTER
    X2 --> ADAPTER

    subgraph COMMON["L3~L6 공통 플랫폼 (100% 동일 코드 · 무수정 이식)"]
        C3["L3: Ubuntu 24.04 VM × 7 (ops + cp-1..3 + wk-1..3) · Ops 5종 컨테이너"]
        C4["L4: kubeadm v1.32.13 Stacked etcd HA · Cilium 1.20.5 eBPF · Gateway API"]
        C5["L5: ArgoCD 14대 앱 · Vault/ESO · Kyverno · CNPG · Velero · LGTM"]
        C6["L6: order-service FastAPI (네이티브 아키텍처 Zot 빌드) · 6대 데모"]
        C3 --> C4 --> C5 --> C6
    end

    ADAPTER --> COMMON
```

| 계층 | Apple Silicon (`ARM64` · `local-m4`) | Ubuntu Server (`x86_64` · `local-libvirt`) | 이식 변경 여부 |
| :--- | :--- | :--- | :--- |
| **L0 · 하드웨어** | `Apple M4 Max` (16C · `128 GB` RAM · NVMe) | `Intel Core i5-8500` (6C · `31 GiB` RAM + `8 GiB` Swap + KSM) | 하드웨어 제약에 맞춘 자원 배분 조정 |
| **L1 · 하이퍼바이저** | `Tart v2.31.0` ([local-m4](../infra/terraform/local-m4/main.tf)) | `libvirt` + `QEMU/KVM` ([local-libvirt](../infra/terraform/local-libvirt/main.tf)) | Layer-1 Terraform 모듈 병렬 추가 |
| **L1 · 네트워크** | Apple `vmnet Softnet` (동적 DHCP, 비DHCP VIP 차단) | `macprod-net` (`virbr-macprod` NAT, 정적 MAC-IP 고정) | bridge UFW 허용 규칙 추가 |
| **L2 · VM 규격** | [cluster.yaml](../infra/config/cluster.yaml) (`17 vCPU · 48.0 GiB · 260 GiB`) | [cluster-libvirt.yaml](../infra/config/cluster-libvirt.yaml) (`14 vCPU · 26.5 GiB · 245 GiB`) | VM 수(7대)와 역할 동일, RAM·디스크 재분배 |
| **L3 · 호스트 툴** | `zsh`, BSD 유틸, `Make 3.81`, `Terraform v1.5.7` | `bash`/`dash`, GNU 유틸, `Make 4.3`, `Terraform v1.17.2` | `SHELL := /bin/bash`, S3 STS 플래그 추가 |
| **L3 · 게스트 OS** | `ghcr.io/cirruslabs/ubuntu:latest` (`arm64`) | `noble-server-cloudimg-amd64.img` (`x86_64`) | `cloud-localds` NoCloud ISO 신설 |
| **L3~L4 · 바이너리** | `k6` & `gatewayapi-plugin` `linux-arm64` | `k6` & `gatewayapi-plugin` `linux-amd64` | `uname -m` 및 노드 arch 자동 분기 |
| **L4~L6 · 플랫폼/앱** | `kubeadm v1.32.13`, `Cilium`, ArgoCD 14앱, `order-service` | **완전 동일** (`kubeadm v1.32.13`, 동일 Helm/GitOps 14앱) | **변경 없음 (100% 공통)** |

---

## 2. 축 1 — 순수 CPU 아키텍처(`arm64` vs `x86_64`) 차이

순수하게 CPU 명령어 집합(`aarch64`/`arm64` ↔ `x86_64`/`amd64`)이 달라서 수정이 필요했던 지점은 저장소 전체에서 **단 4곳**이다.

| # | 대상 | 기존 (`ARM64` 고정) | 변경 후 (동적 멀티아키텍처 분기) | 정의 파일 |
| :--- | :--- | :--- | :--- | :--- |
| **1** | **게스트 OS 베이스 이미지** | `ghcr.io/cirruslabs/ubuntu:latest` (Apple Tart OCI `arm64`) | Ubuntu Cloud Image `noble-server-cloudimg-amd64.img` 자동 다운로드 | [cluster-libvirt.yaml](../infra/config/cluster-libvirt.yaml#L16-L17) · [ops-vm-ctl.sh](../scripts/ops-vm-ctl.sh#L133-L156) |
| **2** | **`k6` 부하 생성기** | `k6-v2.4.0-linux-arm64.tar.gz` 고정 URL | `uname -m` 검사 후 `linux-amd64` / `linux-arm64` 자동 선택 | [ops-stack/tasks/main.yml](../infra/ansible/roles/ops-stack/tasks/main.yml#L129-L144) |
| **3** | **Argo Rollouts Gateway API 플러그인** | `gatewayapi-plugin-linux-arm64` 고정 캐싱·주입 | `macprod-ops`에서 `uname -m` 기준 Filer 캐싱 + 클러스터 노드 `status.nodeInfo.architecture` 읽어 주입 | [bootstrap-ops.sh.j2](../infra/ansible/roles/ops-stack/templates/bootstrap-ops.sh.j2#L132-L146) · [install-core.sh](../platform/bootstrap/install-core.sh#L147-L164) |
| **4** | **`order-service:v1.0.0` 이미지** | `macprod-ops`(`arm64`)에서 Docker 빌드 | 각 환경 `macprod-ops` VM에서 네이티브 `docker build` → Zot 푸시 (자연 분기) | [bootstrap-all.sh](../scripts/bootstrap-all.sh#L141-L153) · [Dockerfile](../apps/order-service/Dockerfile) |

### 변경이 전혀 필요 없었던 영역
* **플랫폼 핵심 OCI 이미지 전체**: `HAProxy`, `SeaweedFS`, `Zot`, `Gitea`, `Vault`, `Cilium`, `ArgoCD`, `Kyverno`, `CloudNativePG`, `PostgreSQL 16.6`, `Velero`, `Prometheus`, `Loki`, `Tempo`, `OTel` 등 모든 공식 이미지는 OCI Manifest List(`linux/amd64` + `linux/arm64`)를 제공해 수정 없이 그대로 풀링되었다.
* **K8s 패키지 & 매니페스트**: `pkgs.k8s.io` apt 저장소와 Helm 차트, Kustomize 오버레이([apps/order-service/k8s/base/](../apps/order-service/k8s/base/)) 역시 아키텍처 독립적이라 손대지 않았다.

> [!NOTE]
> **Cross-build 주의점**: `order-service` 컨테이너는 Docker Hub에서 가져온 `python:3.12-slim` 위에 `pip install`로 `amd64`/`arm64` 네이티브 휠(`psycopg2-binary`, `grpcio`, `pydantic-core`)을 빌드한다. 각 호스트의 `macprod-ops` 내부에서 직접 `docker build`를 실행하므로 QEMU 에뮬레이션(`buildx`) 없이 네이티브 아키텍처로 빌드된다.

---

## 3. 축 2 — 호스트 OS · 하이퍼바이저(`macOS/Tart` vs `Linux/libvirt`) 차이

같은 Linux 게스트(`Ubuntu 24.04`)를 띄우더라도 **호스트 OS와 가상화 스택**이 다르면 네트워크·권한·프로비저닝·기본 셸 동작이 크게 달라진다.

| 비교 항목 | `macOS` · `Tart` (`local-m4`) | `Ubuntu 24.04` · `libvirt/KVM` (`local-libvirt`) | 설계·코드 반영 포인트 |
| :--- | :--- | :--- | :--- |
| **VM 이미지 & 클론** | OCI 레이지 풀 + APFS CoW `tart clone` | `qcow2` Backing File(`qemu-img create -b`) + `cloud-localds` Seed ISO | `cloud-localds`로 호스트명·`admin` 키/비번·`growpart` 즉시 주입 |
| **네트워크 & IP 할당** | `vmnet Softnet` 동적 DHCP(재부팅마다 IP 변경 가능) + 비DHCP VIP 차단 | `macprod-net` NAT(`virbr-macprod` `192.168.67.1/24`) + `<host mac=... ip=.../>` 정적 DHCP 고정 | `x86_64`에서도 `HAProxy` 진입 구조 유지 및 재부팅 IP 고정 |
| **호스트 방화벽** | macOS 애플리케이션 방화벽(`Softnet` 허용 플래그 `--net-softnet-allow=0.0.0.0/0`) | `UFW` active 시 기본 `FORWARD=DROP` 정책이 브리지 트래픽 차단 | `ufw allow in on virbr-macprod` 및 `ufw route allow in/out on virbr-macprod` 필수 |
| **파일 접근 보안** | 사용자 홈 디렉터리 아래 Tart VM 번들 자유 접근 | **AppArmor(`libvirt-qemu`)** 가 `/home/<user>`(`0750`) 하위 이미지 읽기 차단 | 이미지 풀을 `/var/lib/libvirt/images/macprod`(`0755`, 소유 `libvirt-qemu:kvm`)에 배치 |
| **기본 `/bin/sh` & `Make`** | macOS `/bin/sh`가 `pipefail` 허용, `Make 3.81` | Ubuntu `/bin/sh` = **`dash`** (`pipefail` 불가), **`Make 4.3`** (`SHELL := /usr/bin/env bash` 공백 파싱 오류) | `Makefile` `SHELL := /bin/bash` 변경 및 Terraform `local-exec`에 `interpreter = ["bash", "-c"]` 명시 |
| **Terraform 버전 차** | 로컬 Mac `v1.5.7` | Ubuntu apt `v1.17.2` (`s3` 백엔드 기본 STS 계정 확인 강제) | `platform-state/main.tf`에 `skip_requesting_account_id = true` 추가 |

---

## 4. 축 3 — 하드웨어 자원 예산 & 메모리 튜닝 (`128 GB` vs `31 GiB` + KSM)

이번 이식에서 가장 큰 아키텍처적 학습 포인트는 **CPU 코어(16C → 6C)와 메모리(128 GB → 31 GiB) 축소에 따른 Control Plane vs Worker 메모리 균형**이었다.

### 4.1 3단계 메모리 배분 변화 비교

| VM (역할) | Mac M4 (`128 GB`) | 1차 `libvirt` (실패: CP 스래싱) | **최종 `libvirt` (안정화)** | 실측 VM 내부 사용량 (`used / avail`) |
| :--- | :---: | :---: | :---: | :--- |
| **`macprod-ops`** (`ops`) | `6,144 MiB` (`6.0 GiB`) | `3,072 MiB` (`3.0 GiB`) | **`2,560 MiB` (`2.5 GiB`)** | `1,537 MiB / 930 MiB` 여유 |
| **`macprod-cp-1`** (`CP`) | `4,096 MiB` (`4.0 GiB`) | `2,560 MiB` (`2.5 GiB` ❌) | **`3,840 MiB` (`3.75 GiB`)** | `2,178 MiB / 1,485 MiB` 여유 |
| **`macprod-cp-2`** (`CP`) | `4,096 MiB` (`4.0 GiB`) | `2,560 MiB` (`2.5 GiB` ❌) | **`3,840 MiB` (`3.75 GiB`)** | `1,646 MiB / 2,017 MiB` 여유 |
| **`macprod-cp-3`** (`CP`) | `4,096 MiB` (`4.0 GiB`) | `2,560 MiB` (`2.5 GiB` ❌) | **`3,840 MiB` (`3.75 GiB`)** | `2,073 MiB / 1,590 MiB` 여유 |
| **`macprod-wk-1`** (`WK`) | `10,240 MiB` (`10.0 GiB`) | `5,120 MiB` (`5.0 GiB`) | **`4,352 MiB` (`4.25 GiB`)** | `1,775 MiB / 2,386 MiB` 여유 |
| **`macprod-wk-2`** (`WK`) | `10,240 MiB` (`10.0 GiB`) | `5,120 MiB` (`5.0 GiB`) | **`4,352 MiB` (`4.25 GiB`)** | `1,650 MiB / 2,511 MiB` 여유 |
| **`macprod-wk-3`** (`WK`) | `10,240 MiB` (`10.0 GiB`) | `5,120 MiB` (`5.0 GiB`) | **`4,352 MiB` (`4.25 GiB`)** | `2,140 MiB / 2,021 MiB` 여유 |
| **합계 (7대 VM)** | **`48.0 GiB`** (`17 vCPU`) | `25.5 GiB` (`14 vCPU`) | **`26.5 GiB`** (`14 vCPU`) | **호스트 실사용 `18.92 GiB` · 가용 `12.36 GiB`** |

### 4.2 왜 `cp-1..3` 2,560 MiB에서는 멈추고, 3,840 MiB + KSM에서는 쾌적한가?
1. **Control Plane의 숨은 메모리 점유**:
   * K8s 노드는 스왑이 꺼져 있다(`swapoff -a`). `2,560 MiB`를 할당하면 커널 제외 가용 총량이 `2.4 GiB`에 불과하다.
   * **`etcd` + `kube-apiserver`(Cilium·Gateway API·ArgoCD·Kyverno·CNPG·Prometheus 등 14개 앱 CRD watch 캐시)** 와 컨트롤 플레인 상주 파드(`controller-manager`, `scheduler`, `cilium`, `promtail`, `node-exporter`)가 동시에 뜨자 `cp-1..3` 가용 메모리가 **`34 MiB`** 까지 고갈되었다.
   * 페이지 캐시가 사라지자 디스크 재읽기·페이지 폴트 루프가 발생해 `load average 16.99`, `TLS handshake timeout`, SSH 배너 타임아웃으로 연쇄 정체되었다.
2. **워커 유휴분 이전 + Linux KSM(Kernel Samepage Merging)**:
   * 워커 3대는 각각 `3.3 GiB`씩 남아 있었으므로 워커와 `ops`의 유휴 할당분을 떼어 `cp-1..3`에 `+1,280 MiB`씩 추가했다.
   * 동시에 7개 VM이 **동일한 Ubuntu 24.04 커널·glibc·containerd 바이너리 페이지**를 적재한다는 점에 착안해 Linux 호스트 KSM 스캔 속도를 높였다(`/etc/tmpfiles.d/ksm.conf`: `run=1`, `pages_to_scan=2000`, `sleep_millisecs=50`).
   * **실측 결과**: KSM `pages_sharing=1,993,442` (`7,786.9 MiB ≈ 7.60 GiB` 중복 제거 절감, 공유당 절감 배율 `3.79×` / 가상 매핑 압축 배율 `4.79×`)가 동작해 QEMU 프로세스별 RSS 단순 합산(`25.11 GiB`, 공유 페이지 중복 포함)보다 `6.20 GiB`(`6,343.8 MiB`) 적은 호스트 물리 RAM **`18.92 GiB`**(호스트 OS·데몬 약 `1.4 GiB` 포함, 가용 **`12.36 GiB`**, Swap `21 MiB`)만으로 전체 7-VM 클러스터를 안정 구동했다.

---

## 5. 실전 이식 과정의 어려움 & 오류 해결 9건 (`Bug #27` ~ `Bug #35`)

Mac 구축·운영 단계의 환경 제약 `26건`(`Bug #01`~`#26`)은 [03. 트러블슈팅 & 버그 로그](./03-troubleshooting-buglog.md)의 전반부에 수록되어 있으며, **Apple Silicon(`ARM64`) → Ubuntu KVM(`x86_64`) 이식 과정에서 새로 겪은 어려움과 오류 해결 과정 `9건`(`Bug #27`~`#35`)** 은 동일 문서 하단에도 정식 버그 로그로 추가했다.

### 한눈에 보는 이식 난관 요약표 (9건)

| Bug # | 커밋 / 단계 | 발생 단계 | 증상 | 근본 원인 | 영구 해결책 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`#27`** | `2df4b19` | `make doctor` | `make` 미설치 및 `/usr/bin/env bash: No such file` (`Error 127`) | Ubuntu `GNU Make 4.3`이 공백이 포함된 `SHELL` 문자열을 단일 실행파일로 해석 | [Makefile](../Makefile#L1) `SHELL := /bin/bash`로 변경 |
| **`#28`** | `13005aa` | `make tf-vms` | `/bin/sh: Illegal option -o pipefail` | Terraform `local-exec` 기본 셸인 Ubuntu `dash`가 `pipefail` 미지원 | [local-libvirt/main.tf](../infra/terraform/local-libvirt/main.tf#L31) 모든 `local-exec`에 `interpreter = ["bash", "-c"]` 명시 |
| **`#29`** | `51f6d7f` | `make tf-vms` | `pool 'macprod' already exists` & `/root/.cache/virt-manager` 충돌 | Terraform의 7개 `virt-install` 병렬 호출이 스토리지 풀·캐시 생성 경합 | `ensure_base_image()`에서 `macprod` 풀 선(先)생성 + `create_vm()`에서 `vm`별 `XDG_CACHE_HOME` 격리 |
| **`#30`** | `74c2556` | `make tf-vms` | `admin` SSH 키·비밀번호 로그인 모두 실패(`Login incorrect`) | Ubuntu 24.04 이미지에 `admin` 시스템 그룹이 이미 존재해 `useradd admin`이 `--gid` 없이 실패 | `cloud-init` `user-data`에 최상위 `groups: [admin]` + 사용자 `primary_group: admin` 명시 |
| **`#31`** | — (호스트 설정) | VM 네트워크·권한 | active `UFW` 브리지 차단 위험 & `AppArmor` `/home` 이미지 차단 | Ubuntu 기본 `FORWARD=DROP` 정책 및 `libvirt-qemu` AppArmor 경로 제한 | `virbr-macprod` UFW 허용 규칙 + `/var/lib/libvirt/images/macprod` 격리 |
| **`#32`** | `42c3bb9` | `make platform` | `STS GetCallerIdentity: 403 InvalidClientTokenId` | Ubuntu apt `Terraform v1.17.2`가 S3 백엔드에서 AWS 계정 ID 조회를 기본 강제 | [platform-state/main.tf](../infra/terraform/platform-state/main.tf#L13) `skip_requesting_account_id = true` 추가 |
| **`#33`** | `c51ff29` | ArgoCD 14앱 수렴 | `TLS handshake timeout`, CP `load 16.99`, `avail 34Mi` | `2,560 MiB` CP에서 14앱 watch 캐시로 메모리 고갈·스래싱 | `cp-1..3` `3,840 MiB` 상향 + [ops-vm-ctl.sh](../scripts/ops-vm-ctl.sh#L638-L662) `sync-resources` + KSM 튜닝 |
| **`#34`** | `e7311be` | `make reconcile` | `start-all`이 `macprod-ops` 이후 `cp`/`wk`를 건너뜀 | `while IFS= read -r vm` 내부의 `ssh`가 표준 입력에서 남은 VM 목록을 소비 | [ops-vm-ctl.sh](../scripts/ops-vm-ctl.sh#L381-L386) `ssh -n` 및 `vctl_virsh` `</dev/null` 적용 |
| **`#35`** | — (수동 복구) | `platform-configs` / DB | `platform-configs OutOfSync` & `order-db-1-initdb PodInitializing` 정체 | 초기 스래싱 중 ArgoCD `retry.limit: 5` 소진 및 `kubelet` 시크릿 백오프 고착 | 수동 ArgoCD sync 트리거 + `order-db-1-initdb` 파드 1회 재생성 |

### 단계별 어려움과 진단·해결 과정

#### 5.1 호스트 툴체인 · 권한 전환 단계 (`#27`, `#28`, `#31`)
* **어려움**: macOS에서는 당연하게 통과되던 `Makefile`과 Terraform `local-exec` 셸, 네트워크/디스크 경로가 Ubuntu 리눅스 환경에서는 `GNU Make 4.3`과 POSIX `dash`, `UFW`, `AppArmor`의 엄격한 규칙에 걸려 시작 단계부터 연쇄 차단되었다.
* **해결**: `Makefile`은 `/bin/bash`로 단일화하고, Terraform은 `bash -c` 인터프리터를 강제했으며, UFW는 `virbr-macprod` 인터페이스에 한정한 포워딩만 열고 KVM 디스크 풀은 `/var/lib/libvirt/images/macprod`로 격리해 호스트 보안을 해치지 않으면서 이식성을 확보했다.

#### 5.2 KVM VM 프로비저닝 · `cloud-init` 부트스트랩 단계 (`#29`, `#30`)
* **어려움**: `make tf-vms`에서 7대 VM이 동시에 IP까지 할당받고 콘솔에 `login:` 프롬프트까지 떴지만, SSH와 콘솔 로그인이 모두 거부되어 원인 파악이 까다로웠다.
* **진단과 해결**: 먼저 7개 병렬 `virt-install`의 풀 정의 레이스를 풀 선(先)생성으로 제거한 뒤, 시리얼 콘솔 로그와 `ubuntu` 이미지 내부 `/etc/group` 및 `cloud-init` 소스(`Distro.add_user`)를 대조해 Ubuntu 24.04 기본 이미지의 기존 `admin` 그룹 충돌을 밝혀냈고 `primary_group: admin`으로 즉시 해결했다.

#### 5.3 Terraform S3 · `31 GiB` 메모리 스래싱 · 연쇄 수렴 정체 (`#32`, `#33`, `#35`)
* **어려움**: 구축 스크립트가 모두 성공(`make k8s` → `make bootstrap` → `make platform`)한 뒤 14개 ArgoCD 앱이 동시에 기동되는 시점에 API 서버가 `TLS handshake timeout`으로 응답 불능에 빠졌다. 처음에는 `31 GiB` 호스트 RAM 전체가 부족한 것처럼 보였으나, 실측 결과 호스트(`avail 약 5.5 GiB`)와 워커(`avail 3.3 GiB × 3`)는 충분했고 **컨트롤 플레인 3대만 가용 RAM `34 MiB`로 고갈**되어 있었다.
* **진단과 해결**: 워커의 여유 메모리를 떼어 컨트롤 플레인을 `3,840 MiB`로 늘리고 `sync-resources` 비파괴 리사이즈 + Linux KSM(`full_scans=46` 기준 `pages_sharing=1,993,442`, 해결 직후 `1,603,858`)을 결합해 호스트 여유 RAM을 **`12.36 GiB`** 까지 회복했다. 이후 초기 스래싱 당시 재시도 한도(5회)에 멈춘 `platform-configs`를 1회 재동기화하고 백오프에 걸린 `order-db-1-initdb` 파드를 재생성하자 2분 이내 `14/14 Synced/Healthy`로 완전 수렴했다.

#### 5.4 `make reconcile` 운영 복구 루프 안정화 (`#34`)
* **어려움**: 재기동 복구 검증 중 `start-all`이 첫 VM인 `macprod-ops`만 기다리고 곧바로 빠져나가 뒤따르던 Ansible 플레이북이 부팅 중인 워커 노드에서 `Connection refused`를 맞았다.
* **원인·해결**: Bash `while read` 루프 안의 `ssh`가 표준 입력에서 나머지 VM 목록을 삼키는 고전적 함정을 확인하고 `ssh -n`과 `virsh </dev/null`로 차단해 7대 VM 전원 SSH 준비 후 `04-reconcile-ip-drift.yml`이 무오류 통과하도록 고정했다.

---

## 6. 최적화 메트릭 정량화 & 실물 캡처 증빙 (`x86-01` ~ `x86-04`)

이식 완료 후 `ubuntu` (`x86_64`) 클러스터에서 동일 조건 재현(`2026-11-30`)으로 수집한 **4대 영역 정량 지표**와 **실물 캡처 4종**이다.

### 6.1 4대 최적화 영역 정량 지표

#### ① 메모리 집적화 & Linux KSM 중복 제거 효과
| 측정 항목 | 비교 기준값 | 최적화 후 (`x86_64` + KSM, `x86-02`) | 개선율 · 계산 근거 |
| :--- | :---: | :---: | :--- |
| **7-VM 총 RAM 할당량** | `(Mac M4)` `48.0 GiB` (`49,152 MiB`) | **`26.5 GiB`** (`27,136 MiB`) | **`-44.8%` 축소** (`-21.5 GiB`) |
| **7-VM QEMU RSS 단순 합산** | — | `25,714.8 MiB` (`25.11 GiB`) | KSM 공유 페이지 중복 매핑 포함 합계 |
| **호스트 실제 물리 RAM 사용 (`free -m`)** | — | **`19,371 MiB` (`18.92 GiB`)** | QEMU RSS 합산 대비 **`-6.20 GiB` (`-24.7%`)** (OS 약 `1.4 GiB` 포함) · Mac 할당 대비 **`-60.6%`** |
| **KSM 절감량 (`pages_sharing × 4 KiB`)** | `(1차 x86_64)` `0` (`pages_sharing=0`) | **`7,786.9 MiB` (`7.60 GiB`)** | `1,993,442 pages` 병합 (`pages_shared=526,255`, **공유당 절감 `3.79×` / 압축 `4.79×`**) |
| **호스트 잔여 가용 메모리 / Swap** | `(1차 x86_64)` `avail ~5.5 GiB / Swap 1.0 GiB` | **`12,658 MiB` (`12.36 GiB`) / `21 MiB`** | `32,030 MiB` 중 **`39.5%` 여유 확보** |

#### ② Control Plane 메모리 리밸런싱 전/후 비교 (`Bug #33`)
| 지표 | Before (`cp=2,560 MiB`, KSM 기본) | After (`cp=3,840 MiB`, KSM 튜닝) | 개선 배수 · 변화 |
| :--- | :---: | :---: | :--- |
| **Control Plane 최소 가용 RAM** | `34 MiB` (페이지 캐시 고갈) | **`1,485 ~ 2,017 MiB`** | **`43.7×` ~ `59.3×` 향상** |
| **호스트 1분 Load Average** | `18.21` (6C 대비 `303.5%` 과부하) | **`3.92`** (`-78.5%`) | API/SSH 타임아웃 완전 해소 |
| **K8s API · ArgoCD 수렴률** | `TLS handshake timeout` (`11/14`) | **`100%` (`14/14` Healthy, `NON_READY=0`)** | `82`개 파드(`81 Running + 1 Completed`) 정상 |

#### ③ 스토리지 `qcow2` Backing File 씬 프로비저닝 집적도
| 항목 | 용량 | 비고 · 계산식 |
| :--- | :---: | :--- |
| **7대 VM 가상 디스크 총 할당량** | **`245 GiB`** | `ops 35G + cp-1..3 (30G×3) + wk-1..3 (40G×3)` |
| **실물 NVMe 점유량 (`du -sh`)** | **`41 GiB`** | Base(`593 MiB`) + CP 3대(`11.2G`) + Ops(`4.3G`) + WK 3대(`24.7G`) |
| **스토리지 절감률 / 오버커밋 집적도** | **`-83.3%` 절감 · `5.98×` 집적** | `(245 - 41) / 245 = 83.27%`, `245 / 41 = 5.98×` |

#### ④ 동일 `k6` 부하 벤치마크 비교 (`k6 run --vus 30 --duration 45s`, `canary-load.js`)
| 지표 | Apple M4 Max (`ARM64` · 16C) | Intel i5-8500 (`x86_64` · 6C) | 비교 분석 |
| :--- | :---: | :---: | :--- |
| **총 요청 / 체크 성공률** | `3,796 req` / **`100.00%`** (`0.00%` 실패) | `1,296 req` / **`100.00%`** (`0.00%` 실패) | 무손실 처리 (`0 out of 1296`) |
| **처리량 (RPS) & 코어당 RPS** | `83.77 req/s` · **`5.24 req/s·core`** | `28.29 req/s` · **`4.72 req/s·core`** | 물리 코어 `-62.5%` 축소 조건에서 **코어당 효율 `90.1%` 유지** |
| **응답 지연 (`avg` / `med` / `p95`)** | `196.35ms` / `196.93ms` / `297.35ms` | `890.05ms` / `871.43ms` / `1.12s` | `main.py` 요청당 신규 DB 연결(커넥션 풀 미사용, `ensure_schema` + 본 쿼리) + 6C CPU(`2.33×` vCPU) 병목 노출 |
| **HAProxy `wk-1..3` 세션 분산** | `1,319 / 1,318 / 1,318` | **`+432 / +432 / +432` (`33.3%` 균등)** | 라운드로빈 편차 **`0.0%`** |

### 6.2 실물 캡처 증빙 (`docs/captures/x86-*`)

1. **KVM/libvirt 7-VM · K8s 6-Node (`v1.32.13`) · ArgoCD `14/14` · `NON_READY=0`**
   ![x86 KVM Cluster and ArgoCD](./captures/x86-01-kvm-cluster-and-argocd.png)
2. **호스트 메모리 · KSM (`1,993,442 pages_sharing`) · QEMU RSS · `qcow2` 실사용 (`41G / 245G`)**
   ![x86 Host Memory KSM QEMU RSS and qcow2](./captures/x86-02-ksm-memory-and-qcow2-metrics.png)
3. **`macprod-ops` `k6` 동일 부하 (`30 VU · 45s`, `1,296/1,296` 0% 실패) & HAProxy `432×3` 분산**
   ![x86 k6 Load Benchmark and HAProxy Session Delta](./captures/x86-03-k6-load-benchmark.png)
4. **`make demo-ssh` (Vault SSH CA) & `make demo-ha` (3-Master HA + `etcd` 77 MB S3 백업)**
   ![x86 Demo 6 Vault SSH CA and Demo 1 3-Master HA](./captures/x86-04-demos-ha-and-ssh-ca.png)

---

## 7. 양쪽 환경 실측 검증 대조표 & 운영 치트시트

### 7.1 실측 검증 결과 비교

| 검증 항목 | Mac M4 (`ARM64` · `2026-11-28`) | Ubuntu KVM (`x86_64` · `2026-11-30`) |
| :--- | :--- | :--- |
| **VM / K8s 노드 상태** | `7/7 VM running`, `6/6 K8s v1.32.13 Ready` | `7/7 VM running`, `6/6 K8s v1.32.13 Ready` (전 노드 `6.8.0-147-generic` 통일) |
| **ArgoCD & 파드 수렴** | `14/14 Synced/Healthy` · `85/85` 파드 Ready | **`14/14 Synced/Healthy` · `TOTAL_PODS=82, NON_READY=0`** |
| **`order-service` E2E & `k6`** | `/healthz 200` · `3,796 req` (`83.77 req/s`, `p95=297.35ms`, `0%` 실패) | `/healthz 200` · `POST/GET /orders` 통과 · `1,296 req` (`28.29 req/s`, `p95=1.12s`, `0%` 실패) |
| **Demo 6 (Vault SSH CA)** | 비등록 키/패스워드 거부 · 5분 인증서 3종 VM 통과 | 비등록 키/패스워드 거부 · 5분 인증서 `wk-1`/`cp-1`/`ops` 통과 |
| **Demo 1 (3-Master HA)** | `cp-2` 강제 정지 시 `200 OK=38 / Non-200=2` · `69 MB` `etcd` S3 업로드 | `cp-2` 강제 정지 시 **`200 OK=38 / Non-200=2` · `77 MB` `etcd` S3 업로드** |
| **호스트 자원 여력 & 절감** | M4 `128 GB` 중 `48.0 GiB` 할당 | `31 GiB` 중 **`18.92 GiB` 사용 · `12.36 GiB` 가용** (KSM `7.60 GiB` · 디스크 `-83.3%`) |

### 7.2 환경별 일상 운영 치트시트

```bash
# [공통] 최초 구축 (Makefile이 Darwin=Tart / Linux=libvirt 자동 분기)
make doctor && make up

# [공통] 7개 VM 및 K8s · ArgoCD · 파드 전체 상태 확인
make status

# [공통] 안전 정지 / 호스트 재부팅 후 IP·시계·Vault·S3 멱등 복구
make stop
make reconcile

# [Linux libvirt 전용] cluster-libvirt.yaml 메모리·vCPU 변경분 기존 VM에 비파괴 반영
make stop
./scripts/ops-vm-ctl.sh sync-resources
make reconcile
```

### 관련 문서
* 전체 계층 아키텍처 & 인계 가이드: [00. 인프라 인수인계 & 운영 가이드](./00-handover-guide.md)
* 스택 선정 근거 & Cloud EKS Parity: [01. 아키텍처 및 기술 스택 선정 근거 (ADR)](./01-architecture-and-stack-adr.md)
* Mac(`26건`) + x86_64 이식(`9건`) 통합 `35건` 버그 해결 이력: [03. 트러블슈팅 & 버그 로그](./03-troubleshooting-buglog.md)
* `2026-11-28` 요청 스트림 해부 & 시스템 검토: [06. 외부 요청 스트림 & 현재 시스템 심층 검토](./06-request-stream-and-system-review.md)
* 관점 Q&A & 대규모 장애 GameDay 5선: [07. 아키텍처 관점 Q&A · 시스템 검토 요약 & SRE GameDay 로드맵](./07-architecture-qa-and-gameday-roadmap.md)
