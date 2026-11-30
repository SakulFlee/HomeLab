#!/usr/bin/env bash
# Pull the deploy branch, validate and apply every stack, then health-check.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_root
require_cmd git
require_cmd docker
require_cmd jq

FORCE=0
OFFLINE=0
for arg in "$@"; do
  case "${arg}" in
    --force) FORCE=1 ;;
    --offline) OFFLINE=1 ;;
    *) die "unknown argument: ${arg} (expected --force or --offline)" ;;
  esac
done

# DEPLOY_SKIP_FETCH is the environment equivalent for the timer/manual runs.
if [[ "${DEPLOY_SKIP_FETCH:-0}" == "1" ]]; then
  OFFLINE=1
fi
# An offline run cannot know whether origin moved, so it always applies the
# current HEAD. This is the recovery path when Forgejo itself is down.
if (( OFFLINE )); then
  FORCE=1
fi

cd "${REPO_ROOT}"

# deploy.sh runs as root while /opt/homelab is owned by the operator, so git
# refuses with "dubious ownership" unless safe.directory is configured. Export
# the override for every git call in this script instead of relying on a
# hand-added entry in root's ~/.gitconfig, which is easy to lose.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=safe.directory
export GIT_CONFIG_VALUE_0="${REPO_ROOT}"

# The AI network must not be called `ai`: Docker's embedded DNS resolves
# <container>.<network>, so `opencode` on `ai` answers for `opencode.ai` and
# hijacks the OpenCode API host.
for network in proxy homelab-ai; do
  if ! docker network inspect "${network}" >/dev/null 2>&1; then
    log "creating external Docker network ${network}"
    docker network create "${network}" >/dev/null
  fi
done

exec 9>/run/lock/homelab-deploy.lock
if ! flock -n 9; then
  log "another deploy is already running; skipping"
  exit 0
fi

changed=0
if (( OFFLINE )); then
  log "offline mode: skipping git fetch; deploying current HEAD $(git rev-parse --short HEAD)"
elif git fetch origin "${DEPLOY_BRANCH}" --quiet; then
  target="$(git rev-parse "origin/${DEPLOY_BRANCH}")"
  current="$(git rev-parse HEAD)"
  if [[ "${current}" != "${target}" ]]; then
    log "fast-forwarding ${current} -> ${target}"
    git merge --ff-only "origin/${DEPLOY_BRANCH}" \
      || die "cannot fast-forward; local changes or divergence (commit/stash them, or use --offline)"
    changed=1
  elif [[ "${HOMELAB_DEPLOY_PENDING:-0}" == "1" ]]; then
    # Set by the re-exec below: the merge happened in the previous process.
    changed=1
  else
    log "already at ${current}"
  fi
else
  # A failed fetch (network, Forgejo down, dubious ownership) must not abort a
  # recovery run. Continue with the current HEAD; a normal timer run still
  # exits below as a no-op, so an outage does not reapply every stack every 30
  # minutes. --force or --offline is the explicit "reapply anyway" path.
  log "WARN: git fetch failed; current HEAD unchanged (use --force or --offline to re-apply)"
  stamp="${STATE_DIR}/deploy-fetch-failed.last"
  now="$(date +%s)"
  last="$(cat "${stamp}" 2>/dev/null || echo 0)"
  install -d -m 0755 "${STATE_DIR}" 2>/dev/null || true
  if (( now - last >= 3600 )); then
    notify "Deploy fetch failed" \
      "git fetch failed on $(hostname); current HEAD unchanged (re-run with --force or --offline to re-apply)" high
    printf '%s\n' "${now}" > "${stamp}" 2>/dev/null || true
  fi
fi

if (( ! FORCE && ! changed )); then
  log "no new commits; nothing to deploy (use --force or --offline to re-apply)"
  exit 0
fi

# A merge can replace this script while it is running; the shell may have
# buffered the previous version, which is how a new stack was pulled but never
# applied. Re-exec once so the new code runs, keeping the pending flag.
if (( changed )) && [[ "${HOMELAB_DEPLOY_REEXEC:-0}" != "1" ]]; then
  export HOMELAB_DEPLOY_REEXEC=1 HOMELAB_DEPLOY_PENDING=1 HOMELAB_DEPLOY_FROM="${current}"
  exec "$0" "$@"
fi

# Mirror the rest of the run to the self-hosted relay. Only actual deploys get
# here, so no-op timer runs stay quiet.
DEPLOY_LOG="$(mktemp /tmp/homelab-deploy.XXXXXX)"
exec > >(tee -a "${DEPLOY_LOG}") 2>&1
send_deploy_log() {
  local rc=$?
  sleep 0.2
  local body
  body="$(printf '[tail of deploy output]\n%s' "$(tail -c 2900 "${DEPLOY_LOG}" 2>/dev/null || true)")"
  if (( rc == 0 )); then
    notify_local "Deploy ok" "${body}" default
  else
    notify_local "Deploy FAILED" "${body}" high
  fi
  rm -f "${DEPLOY_LOG}"
}
trap send_deploy_log EXIT

"${SCRIPT_DIR}/prepare-data.sh" >/dev/null
"${SCRIPT_DIR}/render-secrets.sh"

# A dockerd restart (package upgrade, manual restart) replaces the socket inode.
# Containers that mount /var/run/docker.sock keep the old one, so the runner
# fails every job with "Cannot connect to the Docker daemon" and Dockge cannot
# list stacks. Run before the "no stack changes" exit below so a timer tick
# without a deploy still repairs them.
"${SCRIPT_DIR}/docker-socket-refresh.sh"

# Start in dependency order. Caddy is last so its upstreams exist first.
ordered_stacks=(
  coredns
  wg-easy
  dockge
  cloudflare-ddns
  forgejo
  fluxer
  minecraft
  hytale
  ollama
  paperless
  firefly
  firefly-fints
  media
  opencode
  openchamber
  syncthing
  homeassistant
  website
  forgejo-runner
  ntfy
  caddy
)

# Staging can restrict the set, e.g.
#   DEPLOY_STACKS="forgejo minecraft hytale fluxer" scripts/deploy.sh --force
if [[ -n "${DEPLOY_STACKS:-}" ]]; then
  read -r -a ordered_stacks <<< "${DEPLOY_STACKS}"
fi

# Work out what actually changed. Re-applying every stack on a one-line script
# edit restarts Fluxer, Caddy and Hytale for nothing.
deploy_from="${HOMELAB_DEPLOY_FROM:-}"
changed_files=""
apply_all=0
recreate=0
if (( FORCE )) || [[ -z "${deploy_from}" ]]; then
  apply_all=1
  recreate=1
else
  changed_files="$(git diff --name-only "${deploy_from}" HEAD || true)"
  # Rendered secrets are bind-mounted files: Compose sees no configuration
  # change and leaves the container running with the old file. A secrets change
  # therefore has to force-recreate every stack that consumes them.
  if grep -qE '^(secrets/secrets\.yaml|scripts/render-secrets\.sh)$' <<< "${changed_files}"; then
    apply_all=1
    recreate=1
  fi
fi

selected=()
for stack in "${ordered_stacks[@]}"; do
  stack_exists "${stack}" || continue
  if (( apply_all )) || grep -q "^stacks/${stack}/" <<< "${changed_files}"; then
    selected+=("${stack}")
  fi
done

if ((${#selected[@]} == 0)); then
  log "no stack changes; nothing to apply"
  notify "Deploy complete" "No stack changes in $(git rev-parse --short HEAD)" default
  exit 0
fi
log "stacks to apply: ${selected[*]}"

# Validate before changing anything.
for stack in "${selected[@]}"; do
  log "validating ${stack}"
  compose "${stack}" config -q || die "invalid compose configuration: ${stack}"
done

# Refuse to snapshot or pull into a nearly full root. The snapshot shares the
# live data's filesystem, and a failed deploy on a full disk is worse than a
# skipped one. Override with DEPLOY_MIN_FREE_MB in /etc/homelab/host.env.
min_free_mb="${DEPLOY_MIN_FREE_MB:-10240}"
[[ "${min_free_mb}" =~ ^[0-9]+$ ]] || min_free_mb=10240
avail_mb="$(df -Pm "${LIVE_DATA_DIR}" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
if [[ -n "${avail_mb}" ]] && (( avail_mb < min_free_mb )); then
  notify "Deploy aborted" \
    "only ${avail_mb} MiB free on ${LIVE_DATA_DIR}; need ${min_free_mb} MiB" critical
  die "insufficient free space on ${LIVE_DATA_DIR}: ${avail_mb} MiB available, ${min_free_mb} MiB required"
fi

# Local rollback point. /srv/docker is expected to be a btrfs subvolume.
if command -v btrfs >/dev/null 2>&1 && btrfs subvolume show /srv/docker >/dev/null 2>&1; then
  install -d -m 0755 /srv/snapshots
  snap="/srv/snapshots/deploy-$(date +%Y%m%dT%H%M%S)"
  btrfs subvolume snapshot -r /srv/docker "${snap}"
  log "created rollback snapshot ${snap}"

  # Every deploy used to leave another snapshot behind. Keep a short rollback
  # window; the snapshots share extents with the live data but pin whatever
  # changed afterwards, and /srv/docker now holds hundreds of GB of Syncthing,
  # runner and model data.
  keep="${DEPLOY_SNAPSHOT_KEEP:-3}"
  [[ "${keep}" =~ ^[0-9]+$ ]] && (( keep > 0 )) || keep=3
  mapfile -t old_snaps < <(ls -1dt /srv/snapshots/deploy-* 2>/dev/null | tail -n +$((keep + 1)))
  for old_snap in "${old_snaps[@]}"; do
    log "pruning old rollback snapshot ${old_snap}"
    btrfs subvolume delete "${old_snap}" >/dev/null \
      || log "WARN: could not delete ${old_snap}"
  done
else
  log "WARN: /srv/docker is not a btrfs subvolume; skipping deploy snapshot"
fi

# Pull first, but do not abort the whole deploy if a build-only stack has no
# remote image to pull.
for stack in "${selected[@]}"; do
  case "${stack}" in
    caddy|hytale|ollama|opencode|openchamber)
      log "skipping pull for build-only stack ${stack}"
      continue
      ;;
  esac
  log "pulling ${stack}"
  if ! compose "${stack}" pull; then
    log "WARN: pull failed for ${stack}; continuing with local images"
  fi
done

# Home Assistant's YAML is owned by the repository. The stack bind-mounts the
# directory, so writing the file here is visible inside the container at once,
# but HA only reads configuration.yaml at startup and Compose cannot detect a
# bind-mounted file's content change. Install the repo copy and remember to
# restart afterwards.
ha_config_changed=0
if stack_exists homeassistant; then
  ha_src="${STACKS_DIR}/homeassistant/configuration.yaml"
  ha_dst="${LIVE_DATA_DIR}/homeassistant/configuration.yaml"
  if [[ -f "${ha_src}" ]]; then
    install -d -m 0755 "${LIVE_DATA_DIR}/homeassistant"
    if ! cmp -s "${ha_src}" "${ha_dst}"; then
      install -m 0644 -o root -g root "${ha_src}" "${ha_dst}"
      log "installed homeassistant configuration.yaml"
      ha_config_changed=1
    fi
  fi
fi

for stack in "${selected[@]}"; do
  log "applying ${stack}"
  up_args=(-d --build --remove-orphans --wait)
  if (( recreate )); then
    up_args+=(--force-recreate)
  fi
  if ! compose "${stack}" up "${up_args[@]}"; then
    notify "Deploy failed" "Stack ${stack} failed to start" critical
    exit 1
  fi
done

# HA 2026.x migrates the http: block into .storage/http on first boot and
# ignores YAML for it afterwards, so the reverse-proxy settings are reconciled
# in the store. Stop first: a running instance may flush its in-memory copy.
# This runs after the apply loop so the store exists on a fresh install.
ha_store="${LIVE_DATA_DIR}/homeassistant/.storage/http"
if [[ -f "${ha_store}" ]] && ! jq -e '(.data.stable.use_x_forwarded_for == true) and (.data.stable.trusted_proxies == ["172.16.0.0/12"])' \
    "${ha_store}" >/dev/null 2>&1; then
  log "reconciling homeassistant proxy settings in .storage/http"
  docker stop -t 30 homeassistant >/dev/null 2>&1 || true
  if jq '.data.stable.use_x_forwarded_for = true
         | .data.stable.trusted_proxies = ["172.16.0.0/12"]' \
      "${ha_store}" > "${ha_store}.tmp"; then
    install -m 0600 -o root -g root "${ha_store}.tmp" "${ha_store}"
    ha_config_changed=1
  else
    log "WARN: could not update ${ha_store}"
  fi
  rm -f "${ha_store}.tmp"
fi

if ((ha_config_changed)) && docker inspect homeassistant >/dev/null 2>&1; then
  log "homeassistant configuration changed; restarting it"
  docker restart homeassistant >/dev/null
fi

# Dockge derives a stack's state from every container in the project, so a
# finished one-shot init container makes the whole stack read as "exited" even
# though every long-running service is healthy. Fluxer's seaweedfs-init has
# done its job once the stack is up, so drop the container.
if stack_exists fluxer; then
  compose fluxer rm -f seaweedfs-init >/dev/null 2>&1 || true
fi

if [[ "${SKIP_HEALTHCHECK:-0}" != "1" ]]; then
  if ! "${SCRIPT_DIR}/healthcheck.sh"; then
    notify "Deploy health check failed" "Review the host logs" critical
    exit 1
  fi
fi

notify "Deploy complete" "All stacks applied and healthy" default
