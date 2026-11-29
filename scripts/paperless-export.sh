#!/usr/bin/env bash
# Keep a plain, browsable copy of Paperless on the NAS, outside restic.
#
# The document exporter writes originals, the PDF/A archive and a manifest.json
# that `document_importer` can restore into a fresh instance. That is why this
# mirrors the exporter's output instead of media/documents: those files are
# named by UUID, carry no metadata, and a copy taken mid-consume can catch a
# half-written file.
#
# The export is staged locally and mirrored afterwards, so a NAS outage fails
# the mirror without interrupting the exporter.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_root
require_cmd docker
require_cmd rsync

export_dir="${LIVE_DATA_DIR}/paperless/export"
manifest="${export_dir}/manifest.json"

[[ "$(docker inspect -f '{{.State.Running}}' paperless 2>/dev/null || true)" == "true" ]] \
  || die "paperless container is not running"

require_cifs_mount "${NAS_PAPERLESS_MOUNT}"
install -d -m 0755 -o 1000 -g 1000 "${export_dir}"

log "exporting paperless documents to ${export_dir}"
# -p   group files into originals/ archive/ json/ so the mirror is browsable
# -d   remove files whose document no longer exists, so the mirror stays true
# -nt  skip thumbnails: regenerable, and they churn on every archiver change
# --no-progress-bar keeps the journal readable
docker exec -u paperless paperless \
  document_exporter /usr/src/paperless/export -p -d -nt --no-progress-bar

[[ -s "${manifest}" ]] || die "export did not produce a manifest: ${manifest}"

count="$(find "${export_dir}/originals" -type f 2>/dev/null | wc -l)" || count=0
((count > 0)) || die "export contains no original documents; refusing to mirror"

log "mirroring ${count} documents to ${NAS_PAPERLESS_DIR}"
install -d -m 0755 "${NAS_PAPERLESS_DIR}"

# --max-delete is the guard against a broken export emptying the NAS copy: a
# deletion batch above the limit aborts the run (exit 25) instead of mirroring
# it. --no-perms/--no-owner/--no-group because cifs cannot apply POSIX metadata.
rsync -a --no-perms --no-owner --no-group \
  --delete --max-delete=100 \
  "${export_dir}/" "${NAS_PAPERLESS_DIR}/"

notify "Paperless export complete" \
  "${count} documents mirrored to ${NAS_PAPERLESS_DIR}" default
