#!/usr/bin/env bash
# Copy the local restic repository to the NAS.
#
# The NAS is the on-site copy: it survives an NVMe or host failure, and a
# restore does not depend on a remote host being awake. The off-box copy is a
# separate mechanism — Dendra pulls with the scripts in scripts/dendra/ — with
# different credentials and a different failure domain, so the two are not
# merged here.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_root
require_cmd restic
require_cmd jq

export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-${BACKUP_DIR}/restic}"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-${RUNTIME_SECRETS_DIR}/restic-password}"

STALE_SECONDS="${STALE_SECONDS:-259200}" # 72h
LAST_COPY_FILE="${STATE_DIR}/restic-copy-nas.last"

[[ -r "${RESTIC_PASSWORD_FILE}" ]] || die "missing restic password file"
[[ -r "${RESTIC_NAS_PASSWORD_FILE}" ]] || die "missing NAS restic password file"
install -d -m 0755 "${STATE_DIR}"

exec 9>/run/lock/homelab-restic-copy.lock
if ! flock -n 9; then
  log "another restic copy is already running; skipping"
  exit 0
fi

stale_check() {
  if [[ -r "${LAST_COPY_FILE}" ]]; then
    local last now
    last="$(cat "${LAST_COPY_FILE}")"
    now="$(date +%s)"
    if ((now - last > STALE_SECONDS)); then
      notify "NAS backup copy is stale" \
        "Last successful restic copy to the NAS was $(date -d "@${last}" -Is)" critical
    fi
  else
    notify "NAS backup copy has never run" "No successful restic copy to the NAS yet" high
  fi
}

# The mount guard matters: an unmounted share is an empty directory on the root
# filesystem, and a repository would be created there instead of on the NAS.
if ! is_cifs_mount "${NAS_RESTIC_MOUNT}"; then
  log "${NAS_RESTIC_MOUNT} is not mounted; skipping the NAS copy"
  stale_check
  exit 0
fi

if ! restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
    cat config >/dev/null 2>&1; then
  log "initializing NAS restic repository ${NAS_RESTIC_REPO}"
  restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
    init --copy-chunker-params \
    --from-repo "${RESTIC_REPOSITORY}" \
    --from-password-file "${RESTIC_PASSWORD_FILE}"
fi

log "copying ${RESTIC_REPOSITORY} -> ${NAS_RESTIC_REPO}"
before="$(restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
  snapshots --json | jq 'length')"

restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
  copy --from-repo "${RESTIC_REPOSITORY}" \
       --from-password-file "${RESTIC_PASSWORD_FILE}"

after="$(restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
  snapshots --json | jq 'length')"

date +%s > "${LAST_COPY_FILE}"

# The timer runs every 30 minutes; only speak up when the copy actually moved,
# so the channel stays useful.
if ((after > before)); then
  notify "Backup copied" "restic copy to the NAS: $((after - before)) new snapshot(s), ${after} total" default
else
  log "NAS copy is up to date (${after} snapshots)"
fi
