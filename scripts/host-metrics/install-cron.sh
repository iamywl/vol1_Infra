#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOG_DIR="${LOG_DIR:-/var/log/macprod-correlation}"
CRON_INTERVAL="${CRON_INTERVAL:-* * * * *}"
BACKUP_SCHEDULE="${BACKUP_SCHEDULE:-15 3 * * *}"

if ! command -v flock >/dev/null 2>&1; then
  echo "[host-corr] ERROR: 'flock' is required." >&2
  exit 1
fi
if ! command -v crontab >/dev/null 2>&1; then
  echo "[host-corr] ERROR: 'crontab' is required." >&2
  exit 1
fi

echo "[host-corr] Preparing log directory: ${LOG_DIR}"
if [[ ! -d "${LOG_DIR}" ]]; then
  if mkdir -p "${LOG_DIR}" 2>/dev/null; then
    :
  else
    sudo mkdir -p "${LOG_DIR}"
    sudo chown "$(id -un):$(id -gn)" "${LOG_DIR}"
  fi
fi

COLLECT_SCRIPT="${ROOT_DIR}/scripts/host-metrics/collect_host_cluster_corr.py"
BACKUP_SCRIPT="${ROOT_DIR}/scripts/host-metrics/archive_and_backup_s3.py"
chmod +x "${COLLECT_SCRIPT}" "${BACKUP_SCRIPT}" "${ROOT_DIR}/scripts/host-metrics/report_correlation.py"

TMP_CRON="$(mktemp)"
crontab -l 2>/dev/null | awk '
  /^# BEGIN MACPROD_HOST_CORR$/ { skip=1; next }
  /^# END MACPROD_HOST_CORR$/   { skip=0; next }
  !skip { print }
' > "${TMP_CRON}" || true

cat >> "${TMP_CRON}" <<EOF
# BEGIN MACPROD_HOST_CORR
${CRON_INTERVAL} /usr/bin/flock -n /tmp/macprod-host-corr.lock env LOG_DIR="${LOG_DIR}" /usr/bin/python3 "${COLLECT_SCRIPT}" >> "${LOG_DIR}/cron.err.log" 2>&1
${BACKUP_SCHEDULE} /usr/bin/flock -n /tmp/macprod-host-corr-backup.lock env LOG_DIR="${LOG_DIR}" /usr/bin/python3 "${BACKUP_SCRIPT}" >> "${LOG_DIR}/backup.log" 2>&1
# END MACPROD_HOST_CORR
EOF

crontab "${TMP_CRON}"
rm -f "${TMP_CRON}"

echo "[host-corr] Installed crontab entries:"
crontab -l | sed -n '/# BEGIN MACPROD_HOST_CORR/,/# END MACPROD_HOST_CORR/p'

echo "[host-corr] Running initial bootstrap collection..."
env LOG_DIR="${LOG_DIR}" python3 "${COLLECT_SCRIPT}"
echo "[host-corr] Initial files in ${LOG_DIR}:"
ls -lh "${LOG_DIR}"
