#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUNTIME_DIR="$PROJECT_ROOT/.runtime"
IP_DIR="$RUNTIME_DIR/vm-ips"
LOG_DIR="$RUNTIME_DIR/logs"

DEFAULT_CFG="$PROJECT_ROOT/infra/config/cluster.yaml"
if [[ "$(uname -s)" == "Linux" && -f "$PROJECT_ROOT/infra/config/cluster-libvirt.yaml" ]]; then
  DEFAULT_CFG="$PROJECT_ROOT/infra/config/cluster-libvirt.yaml"
fi
CLUSTER_CONFIG="${CLUSTER_CONFIG:-$DEFAULT_CFG}"

mkdir -p "$IP_DIR" "$LOG_DIR"

SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"

hypervisor_type() {
  python3 - "$CLUSTER_CONFIG" <<'PY'
import platform, sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
default_hv = "libvirt" if platform.system() == "Linux" else "tart"
print(cfg.get("hypervisor", default_hv))
PY
}

HYPERVISOR="$(hypervisor_type)"

lv_val() {
  python3 - "$CLUSTER_CONFIG" "$1" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
cur = cfg["libvirt"]
for part in sys.argv[2].split("."):
    cur = cur[part]
print(cur)
PY
}

LV_URI="qemu:///system"
if [[ "$HYPERVISOR" == "libvirt" ]]; then
  LV_URI="$(lv_val uri)"
fi

vctl_virsh() {
  if [[ -w /var/run/libvirt/libvirt-sock ]] || id -nG 2>/dev/null | grep -qw libvirt; then
    virsh -c "$LV_URI" "$@" </dev/null
  else
    sudo virsh -c "$LV_URI" "$@" </dev/null
  fi
}

vctl_sudo() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

vm_names() {
  python3 - "$CLUSTER_CONFIG" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
for n in cfg["nodes"]:
    print(n["name"])
PY
}

vm_is_running() {
  local vm="$1"
  if [[ "$HYPERVISOR" == "libvirt" ]]; then
    local st
    st="$(vctl_virsh domstate "$vm" 2>/dev/null | tr -d '\r\n' | awk '{print $1}' || true)"
    [[ "$st" == "running" ]]
  else
    tart list 2>/dev/null | awk -v name="$vm" '$1=="local" && $2==name {print $NF}' | grep -qx "running"
  fi
}

ensure_network() {
  [[ "$HYPERVISOR" == "libvirt" ]] || return 0
  local net_name bridge gateway netmask dhcp_start dhcp_end
  net_name="$(lv_val network)"
  bridge="$(lv_val bridge)"
  gateway="$(lv_val gateway)"
  netmask="$(lv_val netmask)"
  dhcp_start="$(lv_val dhcp_start)"
  dhcp_end="$(lv_val dhcp_end)"

  if ! vctl_virsh net-info "$net_name" >/dev/null 2>&1; then
    local tmp_xml
    tmp_xml="$(mktemp)"
    python3 - "$CLUSTER_CONFIG" "$tmp_xml" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
lv = cfg["libvirt"]
hosts = []
for n in cfg["nodes"]:
    if n.get("mac") and n.get("ip"):
        hosts.append(f"      <host mac='{n['mac']}' name='{n['name']}' ip='{n['ip']}'/>")
hosts_xml = "\n".join(hosts)
xml = f"""<network>
  <name>{lv['network']}</name>
  <forward mode='nat'/>
  <bridge name='{lv['bridge']}' stp='on' delay='0'/>
  <ip address='{lv['gateway']}' netmask='{lv['netmask']}'>
    <dhcp>
      <range start='{lv['dhcp_start']}' end='{lv['dhcp_end']}'/>
{hosts_xml}
    </dhcp>
  </ip>
</network>
"""
open(sys.argv[2], "w").write(xml)
PY
    echo "[vm-ctl] Defining libvirt network $net_name ($bridge, ${gateway}/24)..."
    vctl_virsh net-define "$tmp_xml" >/dev/null
    rm -f "$tmp_xml"
  fi

  vctl_virsh net-autostart "$net_name" >/dev/null 2>&1 || true
  local active
  active="$(vctl_virsh net-info "$net_name" 2>/dev/null | awk -F: '/^Active:/ {gsub(/ /,"",$2); print $2}' || true)"
  if [[ "$active" != "yes" ]]; then
    echo "[vm-ctl] Starting libvirt network $net_name..."
    vctl_virsh net-start "$net_name" >/dev/null
  fi
}

ensure_base_image() {
  [[ "$HYPERVISOR" == "libvirt" ]] || return 0
  local pool_dir base_url base_name base_path
  pool_dir="$(lv_val pool_dir)"
  base_url="$(lv_val base_image_url)"
  base_name="$(lv_val base_image_name)"
  base_path="${pool_dir}/base/${base_name}"

  vctl_sudo mkdir -p "${pool_dir}/base" /root/.cache/virt-manager
  vctl_sudo chmod 0755 "$pool_dir" "${pool_dir}/base"
  if ! vctl_virsh pool-info macprod >/dev/null 2>&1; then
    vctl_virsh pool-define-as macprod dir --target "$pool_dir" >/dev/null 2>&1 || true
  fi
  vctl_virsh pool-autostart macprod >/dev/null 2>&1 || true
  vctl_virsh pool-start macprod >/dev/null 2>&1 || true
  if [[ ! -s "$base_path" ]]; then
    echo "[vm-ctl] Downloading Ubuntu base image -> $base_path ..."
    vctl_sudo curl -fSL "$base_url" -o "${base_path}.part"
    vctl_sudo mv "${base_path}.part" "$base_path"
    vctl_sudo chmod 0644 "$base_path"
  else
    echo "[vm-ctl] Base image already cached at $base_path"
  fi
}

create_vm() {
  local vm="$1"
  [[ "$HYPERVISOR" == "libvirt" ]] || return 0

  if vctl_virsh dominfo "$vm" >/dev/null 2>&1; then
    echo "[vm-ctl] Domain $vm already exists."
    return 0
  fi

  local pool_dir net_name base_name base_path
  pool_dir="$(lv_val pool_dir)"
  net_name="$(lv_val network)"
  base_name="$(lv_val base_image_name)"
  base_path="${pool_dir}/base/${base_name}"

  local cpu memory disk_gb mac ssh_user ssh_pass raw_key_path key_path pub_path pub_key
  read -r cpu memory disk_gb mac ssh_user ssh_pass raw_key_path < <(python3 - "$CLUSTER_CONFIG" "$vm" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
vm = sys.argv[2]
node = next(n for n in cfg["nodes"] if n["name"] == vm)
print(
    node["cpu"],
    node["memory"],
    node["disk_gb"],
    node["mac"],
    cfg["ssh"]["user"],
    cfg["ssh"]["default_password"],
    cfg["ssh"]["private_key_path"],
)
PY
)
  key_path="${raw_key_path/#\~/$HOME}"
  pub_path="${key_path}.pub"
  if [[ ! -s "$pub_path" ]]; then
    mkdir -p "$(dirname "$key_path")"
    ssh-keygen -t ed25519 -f "$key_path" -N "" -C "macprod-automation" >/dev/null
    chmod 600 "$key_path"
    chmod 644 "$pub_path"
  fi
  pub_key="$(cat "$pub_path")"

  local qcow_path="${pool_dir}/${vm}.qcow2"
  local seed_iso="${pool_dir}/${vm}-seed.iso"
  vctl_sudo rm -f "$qcow_path" "$seed_iso"
  vctl_sudo qemu-img create -f qcow2 -F qcow2 -b "$base_path" "$qcow_path" "${disk_gb}G" >/dev/null

  local tmp_ci
  tmp_ci="$(mktemp -d)"
  cat >"$tmp_ci/meta-data" <<EOF
instance-id: ${vm}
local-hostname: ${vm}
EOF
  cat >"$tmp_ci/user-data" <<EOF
#cloud-config
hostname: ${vm}
manage_etc_hosts: false
ssh_pwauth: true
groups:
  - ${ssh_user}
users:
  - default
  - name: ${ssh_user}
    primary_group: ${ssh_user}
    groups: [sudo, adm]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    plain_text_passwd: ${ssh_pass}
    ssh_authorized_keys:
      - ${pub_key}
ssh_authorized_keys:
  - ${pub_key}
chpasswd:
  expire: false
growpart:
  mode: auto
  devices: ['/']
  ignore_growroot_disabled: false
EOF

  vctl_sudo cloud-localds "$seed_iso" "$tmp_ci/user-data" "$tmp_ci/meta-data"
  rm -rf "$tmp_ci"
  vctl_sudo chown libvirt-qemu:kvm "$qcow_path" "$seed_iso" 2>/dev/null || true
  vctl_sudo chmod 0664 "$qcow_path" "$seed_iso"

  local os_var="ubuntu24.04"
  if command -v osinfo-query >/dev/null 2>&1; then
    if osinfo-query os 2>/dev/null | awk '{print $1}' | grep -qx "ubuntu24.04"; then
      os_var="ubuntu24.04"
    elif osinfo-query os 2>/dev/null | awk '{print $1}' | grep -qx "ubuntu22.04"; then
      os_var="ubuntu22.04"
    else
      os_var="linux2022"
    fi
  fi

  echo "[vm-ctl] Creating KVM VM $vm (${cpu} vCPU, ${memory} MiB, ${disk_gb}G, MAC ${mac})..."
  vctl_sudo env "XDG_CACHE_HOME=/tmp/virt-cache-${vm}" virt-install \
    --connect "$LV_URI" \
    --name "$vm" \
    --virt-type kvm \
    --cpu host-passthrough \
    --vcpus "$cpu" \
    --memory "$memory" \
    --osinfo "$os_var" \
    --disk "path=${qcow_path},format=qcow2,bus=virtio,cache=writeback" \
    --disk "path=${seed_iso},device=cdrom" \
    --network "network=${net_name},model=virtio,mac=${mac}" \
    --graphics none \
    --console pty,target_type=serial \
    --noautoconsole \
    --import >/dev/null
}

destroy_vm() {
  local vm="$1"
  [[ "$HYPERVISOR" == "libvirt" ]] || return 0
  local pool_dir
  pool_dir="$(lv_val pool_dir)"
  vctl_virsh destroy "$vm" >/dev/null 2>&1 || true
  vctl_virsh undefine "$vm" --nvram >/dev/null 2>&1 || vctl_virsh undefine "$vm" >/dev/null 2>&1 || true
  vctl_sudo rm -f "${pool_dir}/${vm}.qcow2" "${pool_dir}/${vm}-seed.iso"
}

start_vm() {
  local vm="$1"
  if ! vm_is_running "$vm"; then
    echo "[vm-ctl] Starting $vm..."
    if [[ "$HYPERVISOR" == "libvirt" ]]; then
      vctl_virsh start "$vm" >/dev/null
    else
      nohup tart run "$vm" --no-graphics --net-softnet-allow=0.0.0.0/0 \
        </dev/null >"$LOG_DIR/${vm}.log" 2>&1 &
    fi
  fi
}

stop_vm() {
  local force=0
  if [[ "${1:-}" == "--force" ]]; then
    force=1
    shift
  fi
  local vm="$1"
  vm_is_running "$vm" || return 0
  echo "[vm-ctl] Stopping $vm..."
  if [[ "$HYPERVISOR" == "libvirt" ]]; then
    if [[ "$force" -eq 1 ]]; then
      vctl_virsh destroy "$vm" >/dev/null 2>&1 || true
    else
      vctl_virsh shutdown "$vm" >/dev/null 2>&1 || true
      for _ in $(seq 1 15); do
        vm_is_running "$vm" || return 0
        sleep 2
      done
      vctl_virsh destroy "$vm" >/dev/null 2>&1 || true
    fi
  else
    tart stop "$vm" || true
  fi
}

vm_ip() {
  local vm="$1"
  if [[ "$HYPERVISOR" == "libvirt" ]]; then
    local ip=""
    ip="$(vctl_virsh domifaddr "$vm" --source lease 2>/dev/null | awk '/ipv4/ {split($4,a,"/"); print a[1]; exit}' || true)"
    if [[ -n "$ip" ]]; then
      echo "$ip"
      return 0
    fi
    local static_ip
    static_ip="$(python3 - "$CLUSTER_CONFIG" "$vm" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
node = next((n for n in cfg["nodes"] if n["name"] == sys.argv[2]), {})
print(node.get("ip", ""))
PY
)"
    if [[ -n "$static_ip" ]]; then
      if python3 - "$static_ip" <<'PY' >/dev/null 2>&1
import socket, sys
with socket.create_connection((sys.argv[1], 22), timeout=1):
    pass
PY
      then
        echo "$static_ip"
        return 0
      fi
    fi
    return 0
  else
    tart ip "$vm" 2>/dev/null || true
  fi
}

wait_ip() {
  local vm="$1"
  local ip=""
  for _ in $(seq 1 90); do
    ip="$(vm_ip "$vm")"
    if [[ -n "$ip" ]]; then
      echo -n "$ip" >"$IP_DIR/${vm}.ip"
      echo "$ip"
      return 0
    fi
    sleep 2
  done
  echo "[vm-ctl] ERROR: Timeout waiting for IP on $vm" >&2
  return 1
}

wait_ssh() {
  local vm="$1"
  local ip="$2"
  local ssh_user ssh_key
  read -r ssh_user ssh_key < <(python3 - "$CLUSTER_CONFIG" <<'PY'
import os, sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
print(cfg["ssh"]["user"], os.path.expanduser(cfg["ssh"]["private_key_path"]))
PY
)
  for _ in $(seq 1 90); do
    if [[ -f "$ssh_key" ]]; then
      if ssh -n -i "$ssh_key" $SSH_OPTS -o BatchMode=yes "${ssh_user}@${ip}" "true" >/dev/null 2>&1; then
        return 0
      fi
    else
      if python3 - "$ip" <<'PY' >/dev/null 2>&1
import socket, sys
with socket.create_connection((sys.argv[1], 22), timeout=2):
    pass
PY
      then
        return 0
      fi
    fi
    sleep 2
  done
  echo "[vm-ctl] ERROR: Timeout waiting for SSH on $vm ($ip)" >&2
  return 1
}

ensure_vm() {
  local vm="$1"
  local ssh_user="$2"
  local ssh_pass="$3"
  local raw_key_path="$4"
  local key_path="${raw_key_path/#\~/$HOME}"
  local pub_path="${key_path}.pub"

  start_vm "$vm"
  local ip
  ip="$(wait_ip "$vm")"
  echo "[vm-ctl] $vm -> IP $ip"

  local ready=0
  for _ in $(seq 1 90); do
    if ssh -i "$key_path" $SSH_OPTS -o BatchMode=yes "${ssh_user}@${ip}" "echo ok" >/dev/null 2>&1; then
      ready=1
      break
    fi
    if command -v sshpass >/dev/null 2>&1 && \
       sshpass -p "$ssh_pass" ssh $SSH_OPTS "${ssh_user}@${ip}" "echo ok" >/dev/null 2>&1; then
      local pub
      pub="$(cat "$pub_path")"
      sshpass -p "$ssh_pass" ssh $SSH_OPTS "${ssh_user}@${ip}" \
        "mkdir -p ~/.ssh && chmod 700 ~/.ssh && grep -qxF '$pub' ~/.ssh/authorized_keys 2>/dev/null || echo '$pub' >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys"
      ready=1
      break
    fi
    sleep 2
  done

  if [[ "$ready" -ne 1 ]]; then
    echo "[vm-ctl] ERROR: SSH did not become ready on $vm ($ip)" >&2
    return 1
  fi
}

cmd="${1:-help}"
shift || true

SSH_CERT_DIR="$RUNTIME_DIR/ssh"
USER_SSH_KEY="$HOME/.ssh/macprod_user_ed25519"
USER_SSH_CERT="${USER_SSH_KEY}-cert.pub"
VAULT_SSH_TOKEN_FILE="$RUNTIME_DIR/vault-ssh-token"

ensure_vault_ssh_token() {
  local ops_ip="$1"
  local tok=""
  if [[ -s "$VAULT_SSH_TOKEN_FILE" ]]; then
    tok="$(tr -d '\n\r ' < "$VAULT_SSH_TOKEN_FILE")"
    if curl -fsS -H "X-Vault-Token: $tok" "http://${ops_ip}:8200/v1/auth/token/lookup-self" >/dev/null 2>&1; then
      echo "$tok"
      return 0
    fi
  fi

  local auto_key="$HOME/.ssh/macprod_ed25519"
  local root_tok
  root_tok="$(ssh -i "$auto_key" $SSH_OPTS -o BatchMode=yes "admin@${ops_ip}" \
    "sudo jq -r '.root_token' /opt/macprod/vault/init.json")"
  tok="$(curl -fsS -X POST \
    -H "X-Vault-Token: $root_tok" \
    -H "Content-Type: application/json" \
    -d "{\"policies\":[\"ssh-client-sign\"],\"ttl\":\"24h\",\"display_name\":\"${USER:-engineer}\"}" \
    "http://${ops_ip}:8200/v1/auth/token/create" | jq -r '.auth.client_token')"
  if [[ -z "$tok" || "$tok" == "null" ]]; then
    echo "[vm-ctl] ERROR: Failed to create scoped ssh-client-sign token from Vault" >&2
    return 1
  fi
  umask 077
  printf "%s" "$tok" >"$VAULT_SSH_TOKEN_FILE"
  echo "$tok"
}

write_ssh_config() {
  mkdir -p "$SSH_CERT_DIR"
  chmod 700 "$SSH_CERT_DIR"
  local cfg="$SSH_CERT_DIR/config"
  local v_name ip_file ip
  : >"$cfg"
  chmod 600 "$cfg"
  while IFS= read -r v_name; do
    ip_file="$IP_DIR/${v_name}.ip"
    ip=""
    if [[ -s "$ip_file" ]]; then
      ip="$(tr -d '\n\r ' < "$ip_file")"
    elif vm_is_running "$v_name"; then
      ip="$(wait_ip "$v_name")"
    fi
    [[ -n "$ip" ]] || continue
    cat >>"$cfg" <<EOF
Host $v_name
  HostName $ip
  User admin
  IdentityFile $USER_SSH_KEY
  CertificateFile $USER_SSH_CERT
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR

EOF
  done < <(vm_names)
  echo "$cfg"
}

issue_ssh_cert() {
  local ttl="${1:-1h}"
  local ops_ip
  ops_ip="$(cat "$IP_DIR/macprod-ops.ip" 2>/dev/null || wait_ip macprod-ops)"

  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  if [[ ! -f "$USER_SSH_KEY" ]]; then
    ssh-keygen -t ed25519 -f "$USER_SSH_KEY" -N "" -C "${USER:-engineer}@macprod-ca" >/dev/null
    chmod 600 "$USER_SSH_KEY"
    chmod 644 "${USER_SSH_KEY}.pub"
  fi

  local tok pub payload signed_key
  tok="$(ensure_vault_ssh_token "$ops_ip")"
  pub="$(cat "${USER_SSH_KEY}.pub")"
  payload="$(jq -nc --arg pk "$pub" --arg ttl "$ttl" '{public_key: $pk, valid_principals: "admin", ttl: $ttl}')"
  signed_key="$(curl -fsS -X POST \
    -H "X-Vault-Token: $tok" \
    -H "Content-Type: application/json" \
    -d "$payload" \
    "http://${ops_ip}:8200/v1/ssh-client-signer/sign/macprod-admin" | jq -r '.data.signed_key // empty')"
  if [[ -z "$signed_key" ]]; then
    echo "[vm-ctl] ERROR: Vault did not return signed SSH certificate" >&2
    return 1
  fi
  umask 077
  printf "%s\n" "$signed_key" >"$USER_SSH_CERT"
  chmod 600 "$USER_SSH_CERT"

  local cfg
  cfg="$(write_ssh_config)"
  echo "[ssh-ca] Issued short-lived Vault SSH certificate -> $USER_SSH_CERT"
  ssh-keygen -Lf "$USER_SSH_CERT" | grep -E "Type:|Public key:|Signing CA:|Key ID:|Valid:"
  ssh-keygen -Lf "$USER_SSH_CERT" | grep -A1 "Principals:"
  echo "[ssh-ca] SSH config updated -> $cfg (use: ssh -F $cfg <vm>)"
}

cert_needs_refresh() {
  [[ ! -s "$USER_SSH_CERT" ]] && return 0
  python3 - "$USER_SSH_CERT" <<'PY'
import datetime, re, subprocess, sys
out = subprocess.check_output(["ssh-keygen", "-Lf", sys.argv[1]], text=True)
m = re.search(r"Valid:\s+from\s+\S+\s+to\s+(\S+)", out)
if not m:
    sys.exit(0)
end = datetime.datetime.fromisoformat(m.group(1))
now = datetime.datetime.now()
sys.exit(0 if (end - now).total_seconds() < 60 else 1)
PY
}

case "$cmd" in
  ensure-network)
    ensure_network
    ;;
  ensure-base-image)
    ensure_base_image
    ;;
  create-vm)
    create_vm "$@"
    ;;
  destroy-vm)
    destroy_vm "$@"
    ;;
  start-vm)
    start_vm "$@"
    ;;
  stop-vm)
    stop_vm "$@"
    ;;
  ensure-vm)
    ensure_vm "$@"
    ;;
  start-all)
    if [[ "$HYPERVISOR" == "libvirt" ]]; then
      ensure_network
    fi
    while IFS= read -r vm; do
      start_vm "$vm"
    done < <(vm_names)
    while IFS= read -r vm; do
      ip="$(wait_ip "$vm")"
      wait_ssh "$vm" "$ip"
      echo "$vm -> $ip (ssh ready)"
    done < <(vm_names)
    ;;
  stop-all)
    # Stop worker & control-plane VMs first so cluster workloads stop writing S3/Zot/Gitea
    while IFS= read -r vm; do
      if [[ "$vm" != "macprod-ops" ]] && vm_is_running "$vm"; then
        stop_vm "$vm"
      fi
    done < <(vm_names)
    if vm_is_running "macprod-ops"; then
      ops_ip="$(vm_ip macprod-ops || true)"
      if [[ -n "$ops_ip" ]] && [[ -f "$HOME/.ssh/macprod_ed25519" ]]; then
        echo "[vm-ctl] Gracefully flushing macprod-ops containers before VM stop..."
        ssh -n -i "$HOME/.ssh/macprod_ed25519" $SSH_OPTS -o BatchMode=yes "admin@${ops_ip}" \
          "sudo docker compose -f /opt/macprod/docker-compose.yml stop -t 25 >/dev/null 2>&1 || true" || true
      fi
      stop_vm "macprod-ops"
    fi
    ;;
  status)
    printf "%-16s %-10s %-16s\n" "VM" "STATE" "IP"
    while IFS= read -r vm; do
      if [[ "$HYPERVISOR" == "libvirt" ]]; then
        state="$(vctl_virsh domstate "$vm" 2>/dev/null | tr -d '\r\n' | awk '{print $1}' || true)"
        state="${state:-missing}"
      else
        state="$(tart list 2>/dev/null | awk -v name="$vm" '$1=="local" && $2==name {print $NF}')"
        state="${state:-missing}"
      fi
      ip="-"
      if [[ "$state" == "running" ]]; then
        ip="$(vm_ip "$vm" || echo pending)"
        ip="${ip:-pending}"
      fi
      printf "%-16s %-10s %-16s\n" "$vm" "$state" "$ip"
    done < <(vm_names)
    ;;
  sync-ips)
    while IFS= read -r vm; do
      if vm_is_running "$vm"; then
        ip="$(wait_ip "$vm")"
        echo "$vm -> $ip"
      fi
    done < <(vm_names)
    ;;
  sync-resources)
    if [[ "$HYPERVISOR" != "libvirt" ]]; then
      echo "[vm-ctl] sync-resources is only supported for libvirt." >&2
      exit 1
    fi
    while IFS=$' ' read -r vm mem_mib cpu_cnt; do
      if vm_is_running "$vm"; then
        echo "[vm-ctl] WARN: $vm is running; stop VMs first before sync-resources" >&2
        continue
      fi
      mem_kb=$(( mem_mib * 1024 ))
      vctl_virsh setmaxmem "$vm" "${mem_kb}KiB" --config >/dev/null 2>&1 || true
      vctl_virsh setmem "$vm" "${mem_kb}KiB" --config >/dev/null
      vctl_virsh setmaxmem "$vm" "${mem_kb}KiB" --config >/dev/null
      vctl_virsh setvcpus "$vm" "$cpu_cnt" --config --maximum >/dev/null 2>&1 || true
      vctl_virsh setvcpus "$vm" "$cpu_cnt" --config >/dev/null 2>&1 || true
      echo "[vm-ctl] $vm -> ${cpu_cnt} vCPU, ${mem_mib} MiB (${mem_kb} KiB) configured"
    done < <(python3 - "$CLUSTER_CONFIG" <<'PY'
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1]))
for n in cfg["nodes"]:
    print(n["name"], n["memory"], n["cpu"])
PY
)
    ;;
  doctor)
    if [[ "$HYPERVISOR" == "libvirt" ]]; then
      echo "=== Prod-in-Ubuntu (KVM / libvirt) Prerequisite Check ==="
      echo "CPU:        $(lscpu | awk -F: '/Model name/{gsub(/^ +/,"",$2); print $2; exit}') ($(nproc) cores)"
      echo "RAM:        $(free -h | awk '/^Mem:/{print $2}') (26.5 GiB allocated for 7 VMs)"
      echo "Disk avail: $(df -h / | awk 'NR==2{print $4}')"
      echo "OS:         $(. /etc/os-release && echo "$PRETTY_NAME") ($(uname -m))"
      missing=0
      if [[ -r /dev/kvm && -w /dev/kvm ]] || sudo test -c /dev/kvm; then
        echo "  [OK]      /dev/kvm"
      else
        echo "  [MISSING] /dev/kvm (enable VT-x/AMD-V in BIOS)"
        missing=1
      fi
      if systemctl is-active --quiet libvirtd; then
        echo "  [OK]      libvirtd   active"
      else
        echo "  [MISSING] libvirtd   inactive"
        missing=1
      fi
      for c in virsh virt-install qemu-img cloud-localds terraform ansible helm kubectl sshpass jq python3 git curl openssl; do
        if command -v "$c" >/dev/null 2>&1; then
          printf "  [OK]      %-13s %s\n" "$c" "$(command -v "$c")"
        else
          printf "  [MISSING] %-13s (install via apt/binary)\n" "$c"
          missing=1
        fi
      done
    else
      echo "=== Mac Prod-in-a-Mac Prerequisite Check ==="
      echo "CPU:        $(sysctl -n machdep.cpu.brand_string) ($(sysctl -n hw.ncpu) cores)"
      echo "RAM:        $(( $(sysctl -n hw.memsize) / 1073741824 )) GB (48 GB allocated for 7 VMs)"
      echo "Disk avail: $(df -h / | awk 'NR==2{print $4}')"
      echo "macOS:      $(sw_vers -productVersion)"
      missing=0
      for c in tart terraform ansible helm kubectl sshpass jq python3 git curl openssl; do
        if command -v "$c" >/dev/null 2>&1; then
          printf "  [OK]      %-10s %s\n" "$c" "$(command -v "$c")"
        else
          printf "  [MISSING] %-10s (install via brew)\n" "$c"
          missing=1
        fi
      done
    fi
    if python3 -c "import yaml" >/dev/null 2>&1; then
      echo "  [OK]      pyyaml"
    else
      echo "  [MISSING] pyyaml"
      missing=1
    fi
    if command -v trivy >/dev/null 2>&1; then
      echo "  [OK]      trivy      $(command -v trivy)"
    fi
    if [[ "$missing" -ne 0 ]]; then
      exit 1
    fi
    echo "All required prerequisites passed."
    ;;
  ssh-cert)
    issue_ssh_cert "${1:-1h}"
    ;;
  ssh-config)
    cfg="$(write_ssh_config)"
    echo "[ssh-ca] Wrote $cfg"
    ;;
  ssh)
    vm="${1:-}"
    if [[ -z "$vm" ]]; then
      echo "Usage: $0 ssh <vm-name> [command...]" >&2
      exit 1
    fi
    shift
    if cert_needs_refresh; then
      issue_ssh_cert "1h"
    else
      write_ssh_config >/dev/null
    fi
    exec ssh -F "$SSH_CERT_DIR/config" "$vm" "$@"
    ;;
  *)
    echo "Usage: $0 {doctor|ensure-network|ensure-base-image|create-vm <vm>|destroy-vm <vm>|start-vm <vm>|stop-vm [--force] <vm>|ensure-vm <vm> <user> <pass> <key>|start-all|stop-all|status|sync-ips|sync-resources|ssh-cert [ttl]|ssh-config|ssh <vm> [cmd...]}"
    exit 1
    ;;
esac
