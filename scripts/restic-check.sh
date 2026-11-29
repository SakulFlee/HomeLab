#!/usr/bin/env bash
# Verify the local restic repository, and the NAS copy when it is mounted.
# The timer runs this weekly.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_root
require_cmd restic

export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-${BACKUP_DIR}/restic}"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-${RUNTIME_SECRETS_DIR}/restic-password}"

[[ -r "${RESTIC_PASSWORD_FILE}" ]] || die "missing restic password file"

subset="${RESTIC_CHECK_SUBSET:-10%}"
log "checking ${RESTIC_REPOSITORY} with read-data-subset=${subset}"
restic check --read-data-subset="${subset}"

# The NAS repository is the copy that survives an NVMe failure, so it is
# verified too. A missing mount is reported but not fatal: the weekly check
# must not page for an outage that the copy timer already reports.
if is_cifs_mount "${NAS_RESTIC_MOUNT}" && [[ -r "${RESTIC_NAS_PASSWORD_FILE}" ]]; then
  log "checking ${NAS_RESTIC_REPO} with read-data-subset=${subset}"
  restic -r "${NAS_RESTIC_REPO}" --password-file "${RESTIC_NAS_PASSWORD_FILE}" \
    check --read-data-subset="${subset}"
else
  log "WARN: ${NAS_RESTIC_MOUNT} is not mounted or its password is missing; skipping the NAS repository"
  notify "NAS verification skipped" \
    "${NAS_RESTIC_REPO} was not checked: ${NAS_RESTIC_MOUNT} is not mounted" low
fi

# Dead-man's-switch: the weekly check pings on success only.
ping_healthchecks "${HEALTHCHECKS_CHECK_URL:-}"
notify "Backup verification passed" "restic check completed with subset ${subset}" default
