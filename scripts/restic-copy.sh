#!/usr/bin/env bash
# Copy the local restic repository to the NAS and to Dendra when reachable.
# This is a repository-aware copy, not a file sync.
#
# Two destinations with different purposes: the NAS is the fast on-site copy
# that survives an NVMe failure, Dendra is the off-box copy that survives the
# house. The NAS copy runs first because it does not depend on the network
# being up, and a NAS failure must not prevent the off-box copy.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_root
require_cmd restic
require_cmd ssh

export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-${BACKUP_DIR}/restic}"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-${RUNTIME_SECRETS_DIR}/restic-password}"

DENDRA_HOST="${DENDRA_HOST:-dendra}"
DENDRA_REPO="${DENDRA_REPO:-sftp:${DENDRA_HOST}:/srv/restic/homelab}"
DENDRA_PASSWORD_FILE="${DENDRA_PASSWORD_FILE:-${RUNTIME_SECRETS_DIR}/restic-dendra-password}"
# Set DENDRA_ENABLED=0 in /etc/homelab/host.env to drop the off-box push
# without touching the NAS copy, which shares this timer.
DENDRA_ENABLED="${DENDRA_ENABLED:-1}"
STALE_SECONDS="${STALE_SECONDS:-259200}" # 72h
LAST_COPY_FILE="${STATE_DIR}/restic-copy.last"
NAS_LAST_COPY_FILE="${STATE_DIR}/restic-copy-nas.last"

[[ -r "${RESTIC_PASSWORD_FILE}" ]] || die "missing restic password file"
[[ -r "${RESTIC_NAS_PASSWORD_FILE}" ]] || die "missing NAS restic password file"
install -d -m 0755 "${STATE_DIR}"

exec 9>/run/lock/homelab-restic-copy.lock
if ! flock -n 9; then
  log "another restic copy is already running; skipping"
  exit 0
fi

copy_to_nas() {
  # The mount guard matters: an unmounted share is an empty directory on the
  # root filesystem, and a repository would be created there instead of on the
  # NAS. Returns 2 for "not mounted" so the caller can leave the unit healthy
  # and let the staleness check report a longer outage.
  if ! is_cifs_mount "${NAS_RESTIC_MOUNT}"; then
    log "${NAS_RESTIC_MOUNT} is not mounted; skipping the NAS copy"
    return 2
  fi

  if ! restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
      cat config >/dev/null 2>&1; then
    log "initializing NAS restic repository ${NAS_RESTIC_REPO}"
    restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
      init --copy-chunker-params \
      --from-repo "${RESTIC_REPOSITORY}" \
      --from-password-file "${RESTIC_PASSWORD_FILE}" || return 1
  fi

  log "copying ${RESTIC_REPOSITORY} -> ${NAS_RESTIC_REPO}"
  restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
    copy --from-repo "${RESTIC_REPOSITORY}" \
         --from-password-file "${RESTIC_PASSWORD_FILE}" || return 1

  date +%s > "${NAS_LAST_COPY_FILE}"
}

nas_stale_check() {
  if [[ -r "${NAS_LAST_COPY_FILE}" ]]; then
    local last now
    last="$(cat "${NAS_LAST_COPY_FILE}")"
    now="$(date +%s)"
    if ((now - last > STALE_SECONDS)); then
      notify "NAS backup copy is stale" "Last successful restic copy to the NAS was $(date -d "@${last}" -Is)" critical
    fi
  else
    notify "NAS backup copy has never run" "No successful restic copy to the NAS yet" high
  fi
}

stale_check() {
  if [[ -r "${LAST_COPY_FILE}" ]]; then
    local last now
    last="$(cat "${LAST_COPY_FILE}")"
    now="$(date +%s)"
    if ((now - last > STALE_SECONDS)); then
      notify "Backup copy is stale" "Last successful restic copy to ${DENDRA_HOST} was $(date -d "@${last}" -Is)" critical
    fi
  else
    notify "Backup copy has never run" "No successful restic copy to ${DENDRA_HOST} yet" high
  fi
}

copy_to_dendra() {
  # Copy from the live repository. An earlier version preferred the read-only
  # btrfs snapshot in repo-snapshots/, but restic needs to create a lock even in
  # the source repository, which a read-only subvolume rejects ("read-only file
  # system") and it retries for minutes before failing.
  local source_repo="${RESTIC_REPOSITORY}"

  if ! restic -r "${DENDRA_REPO}" --password-file "${DENDRA_PASSWORD_FILE}" cat config >/dev/null 2>&1; then
    log "initializing Dendra restic repository ${DENDRA_REPO}"
    restic -r "${DENDRA_REPO}" --password-file "${DENDRA_PASSWORD_FILE}" init
  fi

  log "copying ${source_repo} -> ${DENDRA_REPO}"
  if restic copy --help 2>&1 | grep -q -- '--from-repo'; then
    # restic 0.19+: destination is --repo, source is --from-repo.
    restic -r "${DENDRA_REPO}" --password-file "${DENDRA_PASSWORD_FILE}" \
      copy --from-repo "${source_repo}" \
           --from-password-file "${RESTIC_PASSWORD_FILE}"
  else
    # Older restic: source is -r, destination is --repo2.
    restic -r "${source_repo}" --password-file "${RESTIC_PASSWORD_FILE}" \
      copy --repo2 "${DENDRA_REPO}" --password-file2 "${DENDRA_PASSWORD_FILE}"
  fi

  date +%s > "${LAST_COPY_FILE}"
  notify "Backup copied" "restic copy to ${DENDRA_HOST} completed" default
}

nas_status=0
copy_to_nas || nas_status=$?
if ((nas_status == 1)); then
  notify "NAS backup copy failed" "restic copy to ${NAS_RESTIC_REPO} failed" high
elif ((nas_status == 2)); then
  nas_stale_check
fi

if ((DENDRA_ENABLED)); then
  [[ -r "${DENDRA_PASSWORD_FILE}" ]] || die "missing Dendra restic password file"
  if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "${DENDRA_HOST}" true >/dev/null 2>&1; then
    log "${DENDRA_HOST} is not reachable; leaving the local copy in place"
    stale_check
  else
    copy_to_dendra
  fi
else
  log "Dendra copy disabled (DENDRA_ENABLED=${DENDRA_ENABLED})"
fi

if ((nas_status == 1)); then
  exit 1
fi
