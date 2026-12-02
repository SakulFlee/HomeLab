# Operations

How the host is put together, how changes reach it, and what to check when
something breaks.

## Architecture

```text
Debian 13
├── NVMe, LUKS2 + btrfs (@rootfs)      /            OS
│   ├── /srv/docker                     bind mounts for every stack
│   └── /var/lib/docker                 Docker data root
└── SATA, LUKS2 + btrfs, keyfile        /srv/backup   restic repository
```

- `/opt/homelab` is the git checkout; `deploy.sh` runs as root.
- `/etc/homelab/host.env` holds non-secret host settings (ports, bind IPs,
  optional `DEPLOY_STACKS`/`SKIP_HEALTHCHECK`). `scripts/lib.sh` sources it.
- `/etc/homelab/notify.env` holds the optional notification endpoints. It is
  rendered from sops by `render-secrets.sh`.
- The backup disk unlocks at boot through `/etc/luks/backup.key` on the root
  filesystem, so one passphrase (dropbear or console) brings up everything.

## Deploy

```bash
git push origin main
```

`homelab-deploy.timer` runs `deploy.sh` every 30 minutes. It fetches `main`,
renders secrets, then works out which stacks actually changed since the
previous commit (`git diff --name-only`) and applies only those. A change to
`secrets/secrets.yaml` or `render-secrets.sh` recreates every stack, because the
rendered environment changes. Before applying it checks free space, takes a
btrfs snapshot of `/srv/docker` under `/srv/snapshots`, pulls images, applies
each selected stack with `--build --wait`, then runs `healthcheck.sh`. A failure
sends a notification and stops before the next stack.

- `--force` applies everything, even with no new commit.
- `--offline` (or `DEPLOY_SKIP_FETCH=1`) skips `git fetch` and applies the
  current HEAD. Use it when Forgejo is down. A normal timer run whose fetch
  fails still exits as a no-op rather than restarting every stack every 30
  minutes.
- `DEPLOY_MIN_FREE_MB` (default `10240`) makes the deploy refuse to snapshot or
  pull when `/srv/docker` has less free space than that.
- `DEPLOY_SNAPSHOT_KEEP` (default `3`) keeps the most recent deploy snapshots
  and deletes older ones.

Do not rsync the repository onto the host. If the checkout is ahead of
`origin/main`, every timer run re-applies all stacks.

### Deploy snapshots

A deploy snapshot is a read-only btrfs snapshot of `/srv/docker`, taken before
the stacks are applied. It is a local rollback point for bind-mounted app data,
not a backup: it lives on the same NVMe, and `backup.sh`/restic is the off-box
copy.

The snapshot covers **everything** under `/srv/docker`, including the Forgejo
runner cache/workspaces, OpenCode and the Ollama model store. Those
directories are much larger than the actual app state; changes in them create
exclusive extents in older snapshots. Before the retention was added, 39
snapshots accumulated and pinned enough of the root filesystem to fill it.
`deploy.sh` now keeps the last three (`DEPLOY_SNAPSHOT_KEEP`), and its
free-space check aborts below `DEPLOY_MIN_FREE_MB`.

When isolating OpenCode, keep `/srv/docker/opencode/home` — the sessions
database — in the parent snapshot. Only `/srv/docker/opencode/workspace` is
bulky and re-clonable. The restic backup includes both paths, so sessions are
also safe outside the deploy rollback.

`du -sh /srv/snapshots/*` counts shared extents and looks far larger than the
space actually used; use `btrfs filesystem usage /` for the real number.

### Splitting bulk data into subvolumes

A nested btrfs subvolume is excluded from the parent `/srv/docker` snapshot.
The helper makes a reflink copy, so the data blocks are shared and the copy does
not need free space equal to the directory size:

```bash
sudo /opt/homelab/scripts/promote-subvolume.sh /srv/docker/<path>
```

It creates `/srv/docker/<path>.new`, verifies the byte/entry counts, and stops.
The original is untouched until you finalize.

The order below starts with the smallest, easiest win. Stop the owning stack
first; the helper does not stop services.

1. **Ollama** (`/srv/docker/ollama`) — stop `stacks/ollama`; AI calls from
   Paperless/OpenCode fail while it is down. Models are re-downloadable.
2. **OpenCode workspace** (`/srv/docker/opencode/workspace`) — stop both
   `stacks/opencode` and `stacks/openchamber`. Do **not** touch
   `/srv/docker/opencode/home`; that holds the sessions database.
3. **Forgejo runner** (`/srv/docker/forgejo-runner`) — stop
   `stacks/forgejo-runner`. Run the weekly cache cleanup first so the copy is
   smaller.

For a single path:

```bash
cd /opt/homelab
sudo docker compose -f stacks/<stack>/compose.yaml stop
sudo /opt/homelab/scripts/promote-subvolume.sh /srv/docker/<path>
# verify the helper's source/copy counts, then finalize:
sudo rm -rf /srv/docker/<path>
sudo mv /srv/docker/<path>.new /srv/docker/<path>
sudo btrfs subvolume show /srv/docker/<path>
sudo docker compose -f stacks/<stack>/compose.yaml up -d --force-recreate
```

For OpenCode, stop/start both stacks; for Ollama, Paperless will reconnect on
its next AI request.

After the conversion, the parent snapshot shows that path as an empty
directory. A rollback of the parent subvolume therefore does **not** restore the
nested data: keep using restic for the real copies, and do not expect
`btrfs subvolume snapshot` rollback to cover the runner caches or Ollama
models.

Rollback of a bad deploy:

```bash
sudo btrfs subvolume list /srv/snapshots
# stop the affected stack, swap the subvolume back, start it again
```

## PostgreSQL upgrades

Forgejo, Fluxer, Paperless and Firefly each run their own `postgres:19-alpine`
under `/srv/docker/<stack>/postgres*`. A PostgreSQL major is a data migration,
not an image bump: from 18 on, the cluster lives in
`/var/lib/postgresql/<major>/docker` and the mount must be the parent
`/var/lib/postgresql`. Bumping the tag against an older cluster makes the
entrypoint refuse to start:

```text
Counter to that, there appears to be PostgreSQL data in:
  /var/lib/postgresql/18/docker
```

Renovate proposes these majors like any other update. Merging the PR is fine;
the stack only breaks when it is next recreated, which is why a merged major
should be either migrated soon or pinned back. Note that Renovate bumps all
four stacks in one branch.

Procedure, per database:

1. Record the source: `cat <mount>/<old>/docker/PG_VERSION`, `du -sh` of the
   cluster, the extension list (`\dx`) and per-table `count(*)` for the
   comparison in step 5.
2. Stop `homelab-deploy.timer`, or hold `/run/lock/homelab-deploy.lock`, so a
   tick cannot recreate the stack mid-way.
3. `compose <stack> stop`, then start the old major in a throwaway container on
   the same mount:
   `docker run -d --name <stack>-pgold -v /srv/docker/<stack>/postgres:/var/lib/postgresql postgres:18-alpine`
   and `pg_dump -Fc -U <user> -d <db> > /srv/backup/dumps/<stack>-pre19-<stamp>.dump`.
   For a pre-18 layout (Fluxer was cloned with the cluster at the mount root),
   mount the directory that actually contains `PG_VERSION`.
4. Prove the dump before touching the live data: restore it into a throwaway
   new-major container and diff the per-table counts.
5. `mv /srv/docker/<stack>/postgres/<old> /srv/docker/<stack>/postgres-<old>-pre<new>`,
   then start only the stack's `db`; `initdb` creates `<new>/docker`.
6. `pg_restore --no-owner --no-acl --exit-on-error`, diff the row counts against
   step 1, then start the rest of the stack and run `healthcheck.sh`.
7. Keep the old cluster until you are confident, then move it out of
   `/srv/docker` into `/srv/backup/<stack>-postgres-<old>-pre<new>`. That name
   matters twice: `backup.sh` only excludes the exact mount path, so anything
   else under the mount's parent is uploaded to restic and lands in every
   deploy snapshot; and dropping the stack prefix collides with another stack's
   archive because the cluster directories are all called `<major>`.

`pg_upgrade --link` is the alternative that avoids the dump; it needs the old
binaries mounted into the new container (`--old-bindir`, `--old-libdir`) and is
worth it only for a database where a full restore would take minutes. Below a
few GB, dump and restore is simpler and verifies itself.

Rollback is the mirror image: stop the stack, move `<new>` aside, move the
archive back to `<old>`, put the old image tag back and start. The dump is in
`/srv/backup/dumps` (restic) and the old cluster is on the same LUKS volume, so
a failed restore loses nothing.

## Backups

```text
homelab  02:00   backup.sh       dumps + restic backup + photo snapshot + repo snapshot + prune
homelab  03:30   paperless-export.sh  document_exporter + rsync mirror to the NAS
homelab  30 min  restic-copy     restic copy to the NAS
homelab  Sun     restic-check    restic check on the local and NAS repositories
Dendra   disabled  pull         restic copy from the homelab (read-only sftp)
Dendra   disabled  prune        forget --keep-daily 14 --keep-weekly 8 --keep-monthly 12
Dendra   disabled  check        restic check --read-data-subset=10%
```

- `backup.sh` stops Forgejo and Minecraft while it runs, dumps the
  Forgejo, Fluxer, Paperless and Firefly PostgreSQL databases, asks Hytale for
  its own archive, then backs up `/srv/docker` and the dumps.
- Excluded: Forgejo's generated archive cache and PGDATA, Fluxer's Postgres and
  search/NATS/Valkey data, Paperless's PGDATA, derived search index and NAS
  export mirror, Firefly's PGDATA, the FinTS importer's credential config,
  Ollama's re-downloadable model store, Minecraft's own backups, Hytale logs,
  the runner, and Renovate.
- The NAS photo library is a second, separately tagged snapshot (`--tag nas`).
  It runs only when `/mnt/nas/personal` is a live cifs mount: an unmounted
  share is an ordinary directory on the root filesystem, and a snapshot of it
  would record that every photo had been deleted.
- Retention: `--keep-daily 14 --keep-weekly 8 --keep-monthly 12` on every
  repository.
- `restic-copy.sh` copies the local repository to `/mnt/nas/restic/homelab`
  every 30 minutes (`homelab-restic-copy.timer`). It is the on-site copy: it
  survives an NVMe or host failure and a restore does not need a remote host.
- The off-box leg is Dendra **pulling** with `scripts/dendra/` (restricted
  read-only sftp key on the homelab, `--no-lock`), not the homelab pushing. Its
  timers are currently disabled while a new mirror location is chosen; until
  one exists there is no copy outside the house.
- `paperless-export.sh` runs `document_exporter -p -d -nt`, checks the
  manifest, and mirrors the result to `/mnt/nas/paperless-backup/paperless`
  with `rsync --delete --max-delete=100`. That directory is a plain, browsable
  copy with a manifest `document_importer` can restore from; it is not in
  restic and would not deduplicate there.
- Dendra's copy sits on the btrfs RAID1 array:
  `/mnt/btrfs-raid1/backups/homelab/restic`. The pull, prune and check scripts
  are versioned in `scripts/dendra/` and installed to `~/.local/bin` on Dendra
  with `scripts/dendra/install.sh`. They take the path from
  `homelab-restic-common.sh`, which all three source — the earlier layout
  hardcoded it in each script and they drifted apart.
- `/mnt/btrfs-raid1` is an `x-systemd.automount` (5 minute idle timeout).
  `require_repo` in `common.sh` triggers the mount and then checks that the
  path resolves to that mountpoint, so a mount failure aborts the pull instead
  of letting restic create a mirror on Dendra's root filesystem. Because keep-daily keeps one snapshot per day, a same-day
  manual backup supersedes the nightly one.
- The Dendra copy is pulled by Dendra, using a dedicated key restricted to
  read-only sftp (`command="internal-sftp -R",restrict`). The homelab has no
  credential that can reach Dendra.
- `restic copy` does not propagate deletions; every destination prunes its own
  repository.

Restore drill (safe, read-only):

```bash
sudo restic -r /srv/backup/restic \
  --password-file /run/homelab/secrets/restic-password \
  restore latest --target /tmp/restore-test --include "<some path>"
```

See [restore.md](restore.md) for the full procedure.

## NAS

The UGREEN DH2300 is a storage appliance, not a second server: 2x 4 TB in a
btrfs mirror, 4 GB RAM, one 1GbE port, no Docker and no SSH. It runs UGOS, the
UGREEN apps (Photos, Music, Theater, Comics) and the `snapshot`/`version` apps;
everything else runs on the homelab.

| share | mounted at | mode | used by |
| --- | --- | --- | --- |
| `personal_folder` | `/mnt/nas/personal` | rw | Photos source, desktops |
| `Media` | `/mnt/nas/media` | rw | Theater; \*arr when added |
| `Restic` | `/mnt/nas/restic` | rw | on-site restic repository |
| `Paperless-Backup` | `/mnt/nas/paperless-backup` | rw | the exporter mirror |

- Transport is **SMB only**. UGOS offers NFSv3 and nothing newer, so NFS was
  not used; it would also need per-share IP rules.
- The credentials file needs `domain=WORKGROUP`. `mount.cifs` sends no domain
  by default and UGOS rejects the session setup without one; `smbclient` fills
  in `WORKGROUP` itself, which is why it appears to work while the mount does
  not. See the sharp edges in `AGENTS.md`.
- Snapshots: daily on `personal` and `Paperless-Backup`. Not on `Media`: it is
  write-once and large, and a snapshot would pin every deleted movie until it
  ages out. File versions: enabled on the KeePass folder only (`save_number`
  32).
- The NAS is not reachable from outside; it is LAN-only and reached through
  WireGuard when remote. No UGREENlink, no port forwarding, no SSH.
- Losing the NAS loses live media and photos but not the homelab: the photo
  library is in restic, and `/srv/backup` still holds the primary repository.

## Media

`stacks/media` runs Prowlarr, Byparr, Sonarr, Radarr, qBittorrent and Jellyfin
in one compose project, so they talk over the compose network instead of
published host ports. Nothing is published: the only way in is Caddy, and those
names use the `vpn_strict` gate, so a LAN client gets a 403.

```text
gluetun        PIA tunnel, kill switch; qBittorrent shares its network namespace
qbittorrent    downloads. incomplete on NVMe, completed on the NAS
prowlarr       indexers
byparr         Cloudflare/anti-bot solver for the indexers Prowlarr tags
sonarr         /data/Shows
radarr         /data/Movies
jellyfin       /data (read-only) and /personal (read-only), VAAPI on /dev/dri
```

- The NAS mount is `/mnt/nas/media` mapped to `/data`. `Shows`, `Movies` and
  `downloads` must exist on the share; they are not created by the stack.
- Completed downloads and the library share one filesystem, so an import is a
  rename. **cifs cannot hardlink**, so Sonarr/Radarr move the file and seeding
  stops on import; the alternative is a copy and 2x space.
- qBittorrent has no network namespace of its own. Its ports belong to gluetun
  and `FIREWALL_INPUT_PORTS=8080` is what lets the compose network reach the
  WebUI. If the tunnel is down, the container is up but unreachable — that is
  the kill switch, and `healthcheck.sh` reports gluetun as unhealthy.
- On first boot set the qBittorrent WebUI password from the container log and
  disable `WebUI\HostHeaderValidation`; qBittorrent only accepts `localhost`
  as Host otherwise, and every request through Caddy fails.
- Jellyfin is reachable only over the VPN by design. Remote clients need the
  WireGuard tunnel; `JELLYFIN_PublishedServerUrl` points at the VPN-only name.
- VPN credentials are `vpn_pia_username` / `vpn_pia_password` in sops, rendered to
  `/run/homelab/secrets/media.env`. Only gluetun reads that file; the \*arr
  containers stay outside the tunnel.

### When the tunnel will not come up

`TLS Error: TLS key negotiation failed to occur within 60 seconds` from gluetun,
repeating on several `[AF_INET]…` remotes, is stale server data rather than a
firewall or credential fault: bad credentials log `AUTH_FAILED`, and a blocked
port hangs on one address instead of moving to the next. PIA retires server IPs
regularly, and gluetun prefers its own persisted list in
`/srv/docker/media/gluetun` when that file is newer than the image's baked-in
data, so it can keep dialling addresses that no longer exist.

Refresh the list, then recreate gluetun **and** qBittorrent, because qBittorrent
lives in gluetun's network namespace and a new namespace leaves it stranded:

```bash
sudo docker run --rm -v /srv/docker/media/gluetun:/gluetun \
  qmcgaw/gluetun:v3.41.3 update -enduser -providers "private internet access"
cd /opt/homelab
sudo docker compose -f stacks/media/compose.yaml up -d --force-recreate \
  gluetun qbittorrent
```

`-providers` takes the same name as `VPN_SERVICE_PROVIDER`.

Use the gluetun tag from `stacks/media/compose.yaml` in the `docker run`; the
updater must write the layout that image reads. `UPDATER_PERIOD=480h` keeps the
list fresh, but the updater only runs *after* a tunnel is up, so it prevents the
next occurrence and cannot rescue one that already picked a dead IP.

### Anti-bot solver (Byparr)

Cloudflare-protected indexers need a browser to hand Prowlarr a `cf_clearance`
cookie. FlareSolverr was archived upstream, so `stacks/media` runs **Byparr**,
which is a maintained drop-in for its `/v1` API.

Wiring it up is a one-time manual step in Prowlarr (it lives in Prowlarr's
database, not in a config file this repository can render):

1. Settings → Indexers → Indexer Proxies → `+` → **FlareSolverr** (the protocol
   name; Byparr implements it).
2. Host `http://byparr:8191/`, tags `byparr`, request timeout **180 s**. The
   default 60 s is below Byparr's documented first solve (30 s–2 min), so the
   first challenge on a site aborts and the indexer looks broken.
3. Add the `byparr` tag to the indexers that return
   `Unable to access …, blocked by CloudFlare Protection`.

Only tagged indexers are routed through it, so a private tracker is never sent
to the solver. The container is not named `flaresolverr` on purpose: an
`http://flaresolverr:8191/` host copied from a guide would resolve nowhere.

The proxy's own **Test** button is a weak signal. It fetches
`https://prowlarr.servarr.com/v1/ping` and calls the solver only if that ping
comes back as a Cloudflare challenge — which says nothing about your indexers,
and a `408 RequestTimeout` there is not evidence that solving is broken. Judge
it with an indexer that carries the tag.

- It runs **outside** gluetun. Prowlarr discards the solved page and re-fetches
  the URL itself with the cookie, from the host's public IP; a solve made
  through PIA would be bound to the VPN address and challenged again.
- Nothing is published and there is no authentication. Reach it with
  `docker exec prowlarr ...`, not from the LAN.
- Budget ~1–2 GB while it is solving: a headless Firefox plus `shm_size: 1gb`.
  The browser only starts when Prowlarr actually sends a request, and it idles
  far below that, so leaving the container up is cheap.
- The first search per indexer takes 30 s–2 min while the challenge is solved;
  later ones reuse the cookie. A burst of three health checks can exceed
  Prowlarr's timeout and mark the indexer unhealthy until the next cycle.
- Byparr only fixes the challenge, not the replay. Sites that fingerprint the
  replaying TLS client (1337x is the known one) still fail with
  `CloudFlareProtectionException`. The workaround is
  [byparr-proxy](https://github.com/omerefr/byparr-proxy), a per-site HTTP
  passthrough plus a custom Cardigann definition that returns Byparr's body
  directly. It is not deployed here: it is an unversioned single-file project,
  needs one container per site, and makes each search as slow as a fresh solve.

## Cleanup

Two weekly timers reclaim disk space without touching volumes or application
data:

| timer | when | what |
| --- | --- | --- |
| `homelab-docker-cleanup.timer` | Sun 04:30 | unused images older than 14 days and build cache older than 7 days |
| `homelab-runner-cleanup.timer` | Sun 05:00 | runner cache files older than 14 days and job workspaces older than 7 days |

- `docker image prune -a` only removes images no container references; running
  and stopped containers keep theirs. Volumes are never pruned.
- The runner cleanup skips itself while a `FORGEJO-ACTIONS` job container is
  running, and never touches `.runner`, `config.yaml` or the live job.
- Override the ages in `/etc/homelab/host.env`:
  `DOCKER_IMAGE_PRUNE_DAYS`, `DOCKER_BUILD_CACHE_PRUNE_DAYS`,
  `RUNNER_CACHE_DAYS`, `RUNNER_WORKSPACE_DAYS`.
- Manual run:
  ```bash
  sudo systemctl start homelab-docker-cleanup.service
  sudo systemctl start homelab-runner-cleanup.service
  ```
- `bootstrap.sh` installs the units but leaves every timer disabled by default.
  `sudo /opt/homelab/scripts/bootstrap.sh --enable-timers` enables the whole set,
  including these two. On an existing host, either re-run it with that flag or
  install the four unit files and enable the timers manually.

## Alerting

| channel | what | configured in |
| --- | --- | --- |
| ntfy (self-hosted) | any failed unit on either machine | sops `ntfy_url`, `ntfy_user`, `ntfy_password` |
| ntfy.sh (hosted) | same message, always sent as well | sops `ntfy_fallback_url` |
| Fluxer webhook | same events, posted to a channel | sops `fluxer_webhook_url` |
| Healthchecks.io | dead-man's switch: pings stop when the chain stops | sops `healthchecks_pull_url`, `healthchecks_check_url` |

`notify()` posts to both ntfy endpoints unconditionally: the self-hosted one
carries credentials and the hosted topic is anonymous. Both are sent because a
relay running on the homelab cannot report the homelab itself being down. The
self-hosted instance lives in `stacks/ntfy` with `NTFY_AUTH_DEFAULT_ACCESS=deny-all`
and one user with read-write access to the `homelab` topic; subscribe to it with
that user in the ntfy app (`https://ntfy.sakul-flee.de`).

- The pull pings Healthchecks only when a **new snapshot** arrives, so a failing
  homelab backup or a broken connection shows up as a missing ping rather than
  silence.
- The weekly check pings only on success.
- Test manually: `sudo /opt/homelab/scripts/notify-failure.sh test` on the
  homelab, or `~/.local/bin/homelab-alert.sh test` on Dendra.

## Network

- Caddy terminates TLS for every public name, using Let's Encrypt via the
  Cloudflare DNS-01 challenge. `ACME_CA` in `host.env` switches to staging.
- Public names are Cloudflare-proxied; admin names are DNS-only plus a Caddy
  `remote_ip` gate for the LAN and the WireGuard range.
- The router has no hairpin NAT, so the host maps the public names to
  `127.0.0.1` in `/etc/hosts` for its own `git fetch` and registry pulls.
- `*.sakul-flee.de` is a proxied wildcard, so every subdomain reaches Caddy.
  A wildcard certificate plus a `respond 404` site makes a typo obvious;
  without it Caddy aborts the TLS handshake and Cloudflare reports 525.
  `nfty.sakul-flee.de` redirects to the correctly spelled ntfy name.
- LAN clients need CoreDNS (`192.168.178.200`) to get the split-horizon answers;
  with the router's DNS the admin names resolve to Cloudflare and return 403.
- IPv6: the apex has an AAAA (DDNS), the game names are CNAMEs to it and
  inherit it. WireGuard stays IPv4 on the endpoint; the tunnel carries both
  families (`100.64.0.0/24`, `fd42:1::/64`) with NAT66.
- **IoT Wi-Fi**: `wlp2s0` (MT7921) serves a 2.4 GHz-only SSID on
  `192.168.179.1/24`, DHCP/DNS from a dedicated dnsmasq and NAT out `eno1`.
  ufw denies the LAN, WireGuard, Docker subnets and client-to-client, and a
  `DOCKER-USER` rule keeps the segment out of Docker-published ports. IPv6 is
  disabled on the interface. See [iot-wifi.md](iot-wifi.md).

## Home Assistant

`stacks/homeassistant` is Home Assistant Container, not HAOS. There is no
Supervisor, so there are no add-ons: anything that would be one is a separate
stack (ntfy already is), and custom integrations are installed through HACS.
Reach it at `https://home.sakul-flee.de` from the LAN or the WireGuard tunnel;
the Caddy site imports `vpn_only`.

- It uses **host networking**, which is required for mDNS/SSDP discovery and
  for a Thread/Matter border router later. Port 8123 therefore belongs to the
  host. ufw's default deny keeps it off the LAN, and `bootstrap.sh` allows it
  from `172.16.0.0/12` so Caddy (bridge network) can proxy it. Changing that
  rule is a host change: run `sudo /opt/homelab/scripts/bootstrap.sh` once.
- `home.sakul-flee.de` is in `cloudflare-ddns`'s `IP4_DOMAINS` and in the
  CoreDNS split-horizon pattern. Both are needed: the A record must be
  DNS-only so the `vpn_only` gate sees the client, and LAN clients using
  CoreDNS must not resolve it through Cloudflare.
- Configuration, integration credentials (`.storage`), the recorder database
  and logs all live in `/srv/docker/homeassistant`. There is no secret to
  render: the first start serves the onboarding page, where the owner account
  and integrations are created in the browser.
- `stacks/homeassistant/configuration.yaml` is the source of truth.
  `deploy.sh` installs it over
  `/srv/docker/homeassistant/configuration.yaml` and restarts the container
  when the content differs, so edits made on the host are overwritten.
  Integrations added through the UI live in `.storage` and are untouched;
  automations, scripts and scenes created in the UI are written to their own
  `!include`d files in the volume, not to the managed file.
- **There is no `http:` block in the managed file.** Home Assistant 2026.x
  migrates it into `.storage/http` on first boot and then ignores YAML for it
  (`components/http/config.py`, `yaml_migration_done`), leaving a repair
  warning behind. A YAML edit after that changes nothing. `deploy.sh`
  reconciles `use_x_forwarded_for` and `trusted_proxies` in that store and
  restarts, because without them every proxied request gets **400: Bad
  Request** from aiohttp — which looks like Caddy or DNS being broken. The log
  line tells the two failure modes apart: `not set-up for reverse proxies`
  means the store lost the keys, `untrusted proxy <ip>` means the range is
  wrong (`sudo docker exec homeassistant grep -i forwarded
  /config/home-assistant.log`).
- `default_config` is expanded by hand, leaving out `bluetooth` (host
  networking exposes the host's adapter over USB, so HA would ask for
  `NET_ADMIN`/`NET_RAW`, which in the host netns also allow rewriting the
  firewall; unloading the driver does not help, the USB device stays visible)
  and `cloud` (Nabu Casa is unused). Adding a future default integration means
  adding its key to the managed file.

- The image is pinned to a release tag; Renovate bumps it. `deploy.sh` only
  pulls a stack whose directory changed, so upgrades land with that PR.
- `backup.sh` includes the whole tree. The SQLite recorder is copied while
  running, so a restore is crash-consistent; `.storage` and the YAML files are
  plain files and always consistent.
- Tuya devices are reachable two ways. The official **Tuya** integration goes
  through Tuya's cloud, so it works with the IoT segment still sealed. The
  HACS **tuya-local** integration talks to the device on `tcp/6668` and needs a
  narrow hole from the host to `192.168.179.0/24`. Both may be installed at
  the same time for evaluation; see [iot-wifi.md](iot-wifi.md) before punching
  that hole.

## Paperless

`stacks/paperless` is Paperless-ngx 3.4.2 with its own PostgreSQL 19, Valkey
broker, Tika and Gotenberg. Reach it at `https://paperless.sakul-flee.de` from
the LAN or the WireGuard tunnel; the Caddy site imports `vpn_only`.

- Five containers: `paperless` (web, scheduler and two task workers), `db`,
  `broker`, `tika` and `gotenberg`. Only `paperless` joins the `proxy` network,
  and it publishes `127.0.0.1:8000` for the health check, so there is no
  LAN-facing host port and no `ufw`/`bootstrap.sh` change.
- Data lives under `/srv/docker/paperless`: `data/` (index, logs, migration
  state), `media/` (documents, archive, thumbnails), `consume/`, `export/`,
  `postgres/` and `valkey/`. The Paperless tree is owned by UID/GID 1000;
  PostgreSQL runs as 70 and Valkey as 999.
- PostgreSQL 19 mounts `/var/lib/postgresql`, not `.../data` — the same layout
  trap as Forgejo. See "PostgreSQL upgrades" for major bumps.
- The three secrets are `paperless_secret_key`, `paperless_db_password` and
  `paperless_admin_password`, rendered as Docker secrets. The first boot
  creates the `paperless` superuser with `paperless@sakul-flee.de`; changing the
  sops password later does not change the existing account.
- OCR is `deu+eng`, with 2 task workers and 2 threads per worker (otherwise
  Paperless would derive 8 threads from the host's 16 cores). Tika's JVM is
  capped at 2 GiB. `PAPERLESS_URL` and Caddy's `header_up Host` are both
  required: without them Django answers proxied requests with 400.
- Paperless 3.x consumes exact duplicates by default and only marks them.
  `PAPERLESS_CONSUMER_DELETE_DUPLICATES=true` restores the pre-v3 behavior:
  a file whose original or archive checksum already exists is deleted at
  consumption. Existing duplicates are found with the **Duplicates** filter in
  the document list (`has_duplicates=true` in the API); near-duplicates that
  were re-saved or re-OCR'd need `document_fuzzy_match`.
- Management commands that touch the index must run as the `paperless` user.
  The wrappers do that automatically; a raw `docker exec python3` does not.
  `paperless-dedupe.py` drops privileges itself, but older runs as root can
  leave `data/index` or `data/llm_index` root-owned. Fix ownership and rebuild
  with `chown -R paperless:paperless` plus `document_index reindex --recreate`.
- Existing exact duplicates can be cleaned with `scripts/paperless-dedupe.py`.
  It runs inside the container, keeps the copy with the most metadata (then the
  lowest id), and soft-deletes the rest through Paperless' own bulk-delete path:

  ```bash
  cd /opt/homelab
  sudo docker cp scripts/paperless-dedupe.py paperless:/tmp/paperless-dedupe.py
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py

  # Every member with its real title and original filename:
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py \
    --names --show 10000 > /tmp/duplicates.txt
  # Or a spreadsheet-friendly export:
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py \
    --csv /tmp/duplicates.csv
  sudo docker cp paperless:/tmp/duplicates.csv /tmp/duplicates.csv

  # Choose a keeper by meaningful title instead of metadata:
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py --prefer-title
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py --prefer-title --apply
  ```

  `--apply` moves the extras to the trash; empty the trash (or wait for
  `PAPERLESS_EMPTY_TRASH_DELAY`) to free the files. The Duplicates view keeps
  showing trashed copies until then. Rebuild/refresh the indexes afterwards:
  `document_index reindex --if-needed` and `document_llmindex update`.
- The same script has a fuzzy mode for re-saved/re-OCR'd copies. It groups
  connected components at a content-similarity threshold, so review the dry run:
  ```bash
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py \
    --fuzzy-ratio 97 --names --show 10000 > /tmp/fuzzy-groups.txt
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py \
    --fuzzy-ratio 97 --csv /tmp/fuzzy.csv
  sudo docker cp paperless:/tmp/fuzzy.csv /tmp/fuzzy.csv
  # then, after review:
  sudo docker exec paperless python3 /tmp/paperless-dedupe.py \
    --fuzzy-ratio 97 --prefer-title --apply
  ```
  Unlike `document_fuzzy_match --delete`, this is soft-delete and keeps one
  keeper per connected group. Do not set the ratio low without reviewing; a
  chain of similar documents can merge into one group.
- `paperless.sakul-flee.de` is in `cloudflare-ddns`'s `IP4_DOMAINS` and in the
  CoreDNS split-horizon pattern. The record must be DNS-only, or the `vpn_only`
  gate sees a Cloudflare edge and returns 403.
- `backup.sh` takes a hot `pg_dump`; restic includes media, data, consume and
  export but excludes PGDATA and `data/index`. Restore in
  [restore.md](restore.md).
- The first deploy after adding the three sops keys is a secrets change, which
  `deploy.sh` treats as "recreate every stack". Apply this one with
  `sudo DEPLOY_STACKS="paperless coredns cloudflare-ddns caddy" \
  /opt/homelab/scripts/deploy.sh --force` to avoid restarting Fluxer, Forgejo
  and the game servers for an unrelated reason.
- The media library is part of the restic backup. The old volume was sized at
  50 GiB; as the new library grows, expect the repository to grow with it.
- This is a fresh library. The pre-Docker installation left no database, so
  there is nothing from the old deployment to import.

## Firefly III

`stacks/firefly` is Firefly III 6.7.14 with its own PostgreSQL 19, the upstream
daily cron and the Firefly III Data Importer 2.3.7. Reach it at
`https://firefly.sakul-flee.de` and the importer at
`https://firefly-import.sakul-flee.de`, both from the LAN or the WireGuard
tunnel; the Caddy sites import `vpn_only`.

- Four containers: `firefly` (web/PHP), `firefly-db`, `firefly-cron` and
  `firefly-importer`. `firefly` and `firefly-importer` join the `proxy` network;
  `firefly-db` and `firefly-cron` stay on the stack network. The two UIs publish
  `127.0.0.1:8081` and `127.0.0.1:8082` for `healthcheck.sh`, so there is no
  LAN-facing host port and no `ufw`/`bootstrap.sh` change.
- Data lives under `/srv/docker/firefly`: `storage/` (uploads, Passport OAuth
  keys, file sessions, framework cache), `importer/` (import configurations and
  sessions) and `postgres/`. Both storage trees are owned by UID/GID 33
  (`www-data` in the Debian-based Firefly image); PostgreSQL runs as 70.
- The importer's bind mount starts empty: Docker copies the image's `storage/`
  skeleton into a named volume, not into a bind mount. `prepare-data.sh`
  therefore creates `importer/{uploads,configurations,import-jobs,jobs,
  conversion-routines,submission-routines,fake-data,app/public,framework,...}`
  explicitly. Without `uploads` the upload page fails with "Make sure that
  directory /var/www/html/storage/uploads exists and is writeable".
- PostgreSQL 19 mounts `/var/lib/postgresql`, not `.../data` — the same layout
  trap as Forgejo. See "PostgreSQL upgrades" for major bumps.
- The three secrets are `firefly_app_key`, `firefly_db_password` and
  `firefly_static_cron_token`, rendered as Docker secrets and read through
  `APP_KEY_FILE`, `DB_PASSWORD_FILE` and `STATIC_CRON_TOKEN_FILE`.
  `firefly_app_key` must be exactly 32 characters and **must never be
  regenerated** on an existing database; `render-secrets.sh` refuses to run if
  it or the cron token is not 32 characters. See [secrets.md](secrets.md).
- Firefly has no admin-bootstrap environment variable. The first account
  created at `/register` becomes the owner and admin; Firefly runs in
  single-user mode, so registration closes after that account exists. Create it
  immediately after the first deploy.
- The whole `storage/` tree is a bind mount, not just `storage/upload`. Firefly
  generates its Passport OAuth keys and file sessions there; without the mount,
  every recreate would invalidate personal access tokens and log all users out.
  A restore must bring `storage/` back with the same `firefly_app_key`.
- `APP_URL=https://firefly.sakul-flee.de` and `TRUSTED_PROXIES=**` are a pair.
  Without them, Caddy-terminated requests make Firefly emit `http://` links and
  break its CSP/forms. `COOKIE_SECURE=true` keeps the session cookie HTTPS-only.
- `firefly-cron` installs `tzdata` in the Alpine container and runs
  `wget http://firefly:8080/api/v1/cron/<token>` at 03:00 local time. The API
  token is the 32-character `STATIC_CRON_TOKEN`, not a user token. If the cron
  log is empty, check the token length first.
- The importer is initially configured without a Personal Access Token: open
  it, enter `https://firefly.sakul-flee.de`, and create an OAuth client in
  Firefly under **Profile → OAuth** for the client ID it asks for. A Personal
  Access Token (`firefly_import_token`) is only needed for unattended
  `/autoimport` or `/autoupload` runs, which are **not** enabled. For German
  bank connections the usual path is GoCardless Bank Account Data
  (`NORDIGEN_ID`/`NORDIGEN_KEY`); otherwise download CSV/CAMT/MT940 from the
  bank portal and import the file.
- `firefly.sakul-flee.de` and `firefly-import.sakul-flee.de` are in
  `cloudflare-ddns`'s `IP4_DOMAINS` and in the CoreDNS split-horizon pattern.
  Both records must be DNS-only, or the `vpn_only` gate sees a Cloudflare edge
  and returns 403.
- `backup.sh` takes a hot `pg_dump`; restic includes `storage/` and `importer/`
  but excludes PGDATA. Restore in [restore.md](restore.md).
- The first deploy after adding the three sops keys is a secrets change, which
  `deploy.sh` treats as "recreate every stack". Apply it with
  `sudo DEPLOY_STACKS="firefly coredns cloudflare-ddns caddy" \
  /opt/homelab/scripts/deploy.sh --force` to avoid restarting Fluxer, Forgejo
  and the game servers for an unrelated reason.

### FinTS importer

`stacks/firefly-fints` is the community
[`benkl/firefly-iii-fints-importer`](https://github.com/bnw/firefly-iii-fints-importer),
pinned to its date tag. It talks to ING directly over FinTS/HBCI and pushes
transactions into Firefly through the API. Reach it at
`https://firefly-fints.sakul-flee.de`; the Caddy site imports `vpn_strict`, so
it is WireGuard-only. The CSV/Data Importer path stays available as a fallback.

- ING: bank code `50010517`, FinTS URL `https://fints.ing.de/fints` (no
  trailing slash; the importer rejects one). The old
  `fints.ing-diba.de` host no longer resolves. Use the same first factor as the
  online-banking login: Zugangsnummer + Internetbanking PIN, or Benutzername +
  Passwort. The mobilePIN, DiBa-Key, Telebanking PIN and photoTAN-PIN are not
  used by FinTS.
- ING answers the statement request with CAMT (the log says “Bank supports CAMT
  XML format (HICAZS)” and “Using statement format: camt”). It exposes roughly
  a **rolling 60-day window**. On 2026-11-30, `2026-09-30` to `2026-11-30`
  works in one request, while `2026-09-01` to `2026-09-30` returns an empty
  statement. The limit is the bank’s retention cutoff, not a per-request
  30-day cap, so there is no point splitting an older period into chunks: use
  ING’s CSV export for history. The saved job uses `now - 7 days` to `now`, and
  must run at least every ~60 days or the gap is lost to FinTS.
- The UI does not save the form. A job is a JSON file in
  `/srv/docker/firefly-fints/configurations`; the start-page dropdown lists
  only those files. `bank_fints_persistence` must be the base64 encoding of the
  persistence string shown on the “Import finished” page.
- ING requires a website login roughly every 90 days; after it, the saved
  persistence string allows TAN-free imports again. The persistence string and
  the bank PIN are bearer secrets for read access to the account. When that
  login is due, the importer fails at login with FinTS `9942` (“Bitte erneuern
  Sie ihre Authentifizierung”) and `9800` (dialog aborted); log in at ing.de,
  open `/flush` on the importer, and retry. Do not retry repeatedly with a
  failing PIN: ING can block the FinTS access after three failed logins.
- The Firefly URL in the importer is `http://firefly:8080` (the container name
  on the `proxy` network), and the access token is a Personal Access Token
  created under **Profile → OAuth**.
- Configurations live in `/srv/docker/firefly-fints/configurations` (0700 root)
  and are excluded from restic: they contain the bank PIN, the persistence
  string and the PAT. Do not copy them into the repository; after a host loss,
  re-enter them through the UI.
- The stack overrides two upstream files read-only: `macros.twig` (removes the
  2-second form auto-submit) and `Setup.php` (the headless `?config=` lookup
  checks `/app/configurations`, not only `data/configurations`). Re-check both
  when the image date tag is bumped.
- Save the job as `ing.json` and fill `choose_account_automation` if a headless
  run is wanted. The endpoint is
  `http://firefly-fints:8080/?automate=true&config=ing.json`; a daily cron
  sidecar or host timer can be added once the first import has succeeded.
- `firefly-fints-cron` runs every `ing-*.json` at 04:00, sequentially. Each
  automated config needs the `choose_account_automation` block (IBAN, Firefly
  account ID, `from`/`to`, e.g. `now - 7 days` → `now`) and
  `skip_transaction_review: "true"`. Manual configs use a leading underscore,
  e.g. `_ing-manual.json`; the runner only matches `ing-*.json`, so they stay
  in the start-page dropdown but out of the daily run. The depot has no IBAN,
  so it is manual (and may return no transactions at all).
- On failure, or when the response contains FinTS `9942`, the runner posts a
  Fluxer/Discord message and logs it. The URL is rendered from
  `firefly_fints_webhook_url`, falling back to `fluxer_webhook_url`, into
  `/run/homelab/secrets/firefly-fints/webhook`; only that file is mounted into
  the sidecar. A `9942` message tells you to log in at ing.de and refresh
  `bank_fints_persistence`. Without a webhook the run still logs to
  `docker logs firefly-fints-cron`.

## Ollama (local AI)

`stacks/ollama` is the local model server behind Paperless' AI features and an
optional model for OpenCode. It is attached only to the dedicated `homelab-ai`
network: no host port, no proxy membership, and no authentication. Paperless and
OpenCode are the only members; do not attach Caddy, Forgejo or any
public-facing service to it. The name is deliberately not `ai`: Docker's DNS
resolves `<container>.<network>`, so `opencode` on `ai` would answer for
`opencode.ai` and break the OpenCode Go API.

- **CPU only, on purpose.** The stack used to build a derived image with Mesa's
  Vulkan ICD and pass `/dev/dri` through. That is gone. The 680M has 512 MB of
  dedicated VRAM (`mem_info_vram_total`), so Ollama puts the weights in GTT,
  which is ordinary system RAM; under memory pressure those pages get swapped
  out and Vulkan returns garbage instead of failing — `<unused49>` on repeat for
  Gemma 4, `"//////"` for Qwen3.5. It is not model-specific, and it comes and
  goes with load, which makes it look like a regression on the host. Q4_K_M on
  the CPU is also *faster* here: measured 8.8 tok/s against 2.0 on the iGPU,
  with prefill around 34 tok/s.
- Check what is actually loaded:

  ```bash
  sudo docker exec -e OLLAMA_HOST=127.0.0.1:11434 ollama ollama ps
  ```

  `PROCESSOR` should say `CPU`. A model reporting VRAM means something has
  re-enabled the GPU path.
- Re-enabling the iGPU: restore `stacks/ollama/Dockerfile` from `87f6eeb4`, add
  `build: .` back, and return the `devices:` block plus
  `OLLAMA_VULKAN=1`/`OLLAMA_IGPU_ENABLE=1`. Only do that with a firmware UMA
  carve-out large enough to hold the model (AMD CBS → NBIO → GFX
  Configuration → UMA Frame Buffer Size); otherwise a routine Rust build will
  corrupt inference again. Either way, `vulkaninfo --summary` should name the
  AMD device rather than only `llvmpipe`.
- Models are not pulled automatically. Run once:

  ```bash
  sudo docker exec -e OLLAMA_HOST=127.0.0.1:11434 ollama \
    ollama pull qwen3.5:9b
  sudo docker exec -e OLLAMA_HOST=127.0.0.1:11434 ollama \
    ollama pull embeddinggemma
  ```

  `qwen3.5:9b` is the generation model; `embeddinggemma` builds the RAG index.
  Gemma 4 is not a fallback: on the Vulkan backend it returns `<unused49>`
  instead of text (ollama#15261, llama.cpp#21516), and its Q4_0 weights are far
  slower on the CPU, so there is no reason to go back. `qwen3.5:4b` is the
  lighter fallback if memory is tight.
- Build the index after the embedding model is present:

  ```bash
  sudo docker compose -f /opt/homelab/stacks/paperless/compose.yaml exec paperless \
    document_llmindex rebuild
  ```

  It then updates daily at 02:10 via `PAPERLESS_LLM_INDEX_TASK_CRON`.
- Suggestions send at most 4,000 characters of document text; chat retrieves
  five ~1,024-token chunks. Paperless and OpenCode both use the same
  65,536-token window: matching Paperless avoids Ollama loading the same model
  at two different
  contexts. It does not make Paperless read more of a document. If the 9B at
  64k spills out of the iGPU, use `qwen3.5:4b` for the agents rather than
  lowering their context.
- `PAPERLESS_AI_LLM_REQUEST_TIMEOUT=300` covers CPU inference. Suggestions are
  synchronous: a timeout returns 503, a provider rejection 502, and there is no
  automatic retry. Chat streams and shows a generic error if the model is
  unreachable. Core Paperless is unaffected.
- `/srv/docker/ollama` is excluded from restic because the models are
  re-downloadable. Paperless' `data/llm_index` is included in the backup.

## OpenCode and OpenChamber

`stacks/opencode` runs the OpenCode server (`serve` on 4096). It owns sessions,
providers, permissions and tool execution; every UI is a client of it.

- **Web UI**: `https://opencode.sakul-flee.de`, username `opencode`, password
  from sops (`opencode_server_password`). The server serves the UI itself.
- **Local Ollama**: `opencode.json` defines `ollama/qwen3.5-9b` (Qwen 3.5 9B,
  64k context) on the `homelab-ai` network. It is not the default; select it
  from `/models`. The `opencode-go` provider remains the default.
- **Desktop app**: paste a pair link from `opencode pair --url
  https://opencode.sakul-flee.de` into its server address field, or connect a
  TUI with `opencode --server https://opencode.sakul-flee.de`. Links are
  single-use and expire after five minutes.
- **Sessions** are rows in one SQLite database:
  `/srv/docker/opencode/home/.local/share/opencode/opencode.db`. Copying
  sessions between machines means copying that file (with the service stopped,
  or via `sqlite3 .backup`) into a server running the **same or newer**
  version. A newer database opened by an older binary is not supported.
- The workspace is the bind mount `/srv/docker/opencode/workspace`; the server
  can only touch files there and in the image. A client does not extend that:
  connecting the desktop app does not give the server access to the desktop's
  filesystem.
- The image is derived in `stacks/opencode/Dockerfile` because upstream ships
  only the opencode binary: it adds git, curl, jq, tea and an SSH client. The
  git credential helper reads `FORGEJO_TOKEN` from the environment, so pushes
  work without writing the token to disk, and `tea` or the Forgejo API manage
  pull requests. The token is `forgejo_pat` from sops;
  it must be a PAT with `write:repository` (and `read:user` for identity).
  Rotating it affects every consumer, and OpenChamber gets it through the shared
  OpenCode server.

`stacks/openchamber` is a second UI on the **same** server
(`OPENCODE_HOST=http://opencode:4096`, `OPENCODE_SKIP_START=true`). Sessions
are therefore shared with the web UI, the TUI and the desktop app — there is no
second database. Reach it at `https://chamber.sakul-flee.de`; its own login is
`openchamber_ui_password` from sops. It mounts the OpenCode workspace at the
same path so its git/diff views can read the files the server reports.

OpenChamber's own agent tools are plugins injected into a server it starts. With
the shared server they are not active unless its plugin folder is registered in
the OpenCode config; the session list, chats, diffs and git stay functional
without them.

It runs as UID 990, the same user as the OpenCode server, because both write to
the shared workspace. Its data directory and project-less chats live under
`/srv/workspace/.openchamber`: OpenChamber passes `<data>/chats` to the server
as a location, so that path has to exist on both sides. Keeping it in `/data`
fails with `LocationNotFoundError`.

Its `HOME` is `/data`, not the image's `/home/node`: that directory belongs to
the image's `node` user (1000), and the 990 process cannot create
`~/.local` there. With `HOME=/home/node`, “Create Quick Workspace” fails with
`EACCES: permission denied, mkdir '/home/node/.local'`.

## Secrets

- `secrets/secrets.yaml` is sops/age encrypted. The host identity lives at
  `/etc/sops/age/keys.txt`; `scripts/sops.sh` is the wrapper that uses it.
- `render-secrets.sh` writes `/run/homelab/secrets/*`, per-stack `.env` files
  for Compose, and `/etc/homelab/notify.env`. Two generated files are
  exceptions and live on disk, because a reboot empties `/run` and the
  containers start before the deploy re-renders it: `/etc/hostapd/iot.conf`
  and `/srv/docker/forgejo-runner/config.yaml`. Docker replaces a missing bind
  source with a directory, which is how the runner once ended up reading
  `/config.yaml` as a directory.
- Store the age key, both restic repository passwords and the LUKS recovery
  passphrase offline.
- Never regenerate Forgejo's `SECRET_KEY` on an existing database. Paperless's
  `paperless_secret_key` is similar, but losing it only invalidates sessions
  and tokens; document data is unaffected. Firefly's `firefly_app_key` is in
  the same class: never rotate it on an existing database, and restore it
  together with the `storage/` tree.

## Troubleshooting

Start with the sharp-edges section in [../AGENTS.md](../AGENTS.md). The most
common symptoms:

| symptom | look at |
| --- | --- |
| VPN clients get no internet but ping works | `ufw route allow in on wg0`, wg-easy `interfaces_table.device` |
| gluetun loops on `TLS key negotiation failed` | PIA retired those server IPs; refresh the list (Media → "When the tunnel will not come up") |
| CI jobs fail instantly with `Cannot connect to the Docker daemon` | runner socket inode is stale; run `scripts/docker-socket-refresh.sh` or `docker restart forgejo-runner` |
| Admin UIs return 403 | split-horizon DNS / `/etc/hosts`, Cloudflare proxy |
| `home.sakul-flee.de` returns 400 | HA rejects Caddy's `X-Forwarded-For`; set `http.trusted_proxies` |
| `home.sakul-flee.de` returns 502 | the 8123 ufw rule is missing; re-run `bootstrap.sh` |
| `home.sakul-flee.de` returns 403 while on VPN | the name resolved to the WAN IP and WireGuard sent it outside the tunnel |
| Broken avatars or attachments in Forgejo | `FORGEJO__picture__*`, `FORGEJO__attachment__PATH` |
| `paperless.sakul-flee.de` returns 403 | the A record is proxied; it must be DNS-only, and CoreDNS must serve the split-horizon answer |
| `paperless.sakul-flee.de` returns 400 | `PAPERLESS_URL` or Caddy's `header_up Host` is missing/wrong |
| Paperless exits asking for `PAPERLESS_SECRET_KEY` | `/run/homelab/secrets/paperless/paperless_secret_key` is missing or empty; re-run `render-secrets.sh` |
| Paperless cannot authenticate to its database | the role password is set only on first init; changing `paperless_db_password` needs a fresh database or an `ALTER ROLE` |
| `firefly.sakul-flee.de` returns 403 | the A record is proxied; it must be DNS-only, and CoreDNS must serve the split-horizon answer |
| Firefly refuses to start and logs an `APP_KEY` warning | `firefly_app_key` is missing, has a trailing newline or is not exactly 32 characters; re-run `render-secrets.sh` and check its length |
| Firefly links or forms point at `http://` | `APP_URL` or `TRUSTED_PROXIES=**` is missing from `stacks/firefly/compose.yaml` |
| Firefly's cron never runs | `firefly_static_cron_token` is not 32 characters, or `docker logs firefly-cron` shows the `wget` failing |
| Firefly API tokens stop working after a deploy | `storage/` was not preserved or `firefly_app_key` changed; see "Firefly III" |
| AI suggestions return 503 | Ollama is down, the model is not pulled, or the request exceeded `PAPERLESS_AI_LLM_REQUEST_TIMEOUT`; check `docker logs ollama` |
| AI chat says "something went wrong" | the generation model or LLM index is unavailable; check `ollama ps` and rebuild the index |
| Ollama is slower than expected | inference is CPU-only by design; a concurrent build takes the cores. `ollama ps` reporting `CPU` is correct, not a fault |
| Ollama returns `<unused49>` or repeats one token | the iGPU path was corrupting output when memory got tight; the stack is CPU-only now (see the Ollama section). If `ollama ps` reports VRAM, something re-enabled the GPU, and `MemAvailable`/`pgmajfault` are worth checking |
| Deploy timer restarts everything every 30 min | checkout ahead of `origin/main` |
| Backups suddenly much larger | new path under `/srv/docker` that is not excluded |

## Legacy

The NixOS + Incus trees (`nixos/`, `incus/`, `PLAN.md` and the migration docs)
were removed in November 2026. Earlier commits still contain them; nothing from
them runs on the host.

## Forgejo runner

`stacks/forgejo-runner` runs the Forgejo runner with the host's Docker socket
mounted, and `docker_host: "automount"` in the rendered config passes that
socket into job containers. Workflows can therefore build images with the
Docker CLI without a separate DinD setup.

The security consequence is the important half: **any workflow in any
repository the runner serves can run containers as root on the host** (mount
`/`, publish ports, read every secret the host can read). Actions must only be
enabled on repositories whose workflows are trusted — a single-user instance is
fine, an instance with external contributors is not. If that ever changes, the
alternatives are a dedicated runner for untrusted repositories, a rootless
runner, or a build service outside the host.

Labels are declared at registration and refreshed when the runner restarts:
`default`, `ubuntu-latest`, `ubuntu-24.04` and `docker`, all backed by
`ghcr.io/catthehacker/ubuntu:act-24.04`.

How many jobs run in parallel is `FORGEJO_RUNNER_CAPACITY` from
`/etc/homelab/host.env` (default 2), rendered into the config's `capacity`. It
is a sizing decision, not a secret, so it is not in sops. To change it:

```bash
sudo sed -i 's/^FORGEJO_RUNNER_CAPACITY=.*/FORGEJO_RUNNER_CAPACITY=4/' /etc/homelab/host.env
sudo /opt/homelab/scripts/render-secrets.sh
sudo docker restart forgejo-runner
```

The restart is required, not optional: `/run/homelab/secrets/forgejo-runner/config.yaml`
is a bind mount, so the running process keeps the copy it opened at container
start. `deploy.sh` re-renders the file on every run but a `host.env`-only change
selects no stack, so it would apply nothing. Each slot is a full job container
plus whatever `docker build` starts inside it; on 16 cores / 30 GB, 4 is
comfortable.

`FORGEJO_RUNNER_JOB_MEMORY` caps each job container's memory and swap, rendered
as `container.options: --memory <n> --memory-swap <n>`. It is **unset
(`none`) by default**: with Ollama on the CPU, memory pressure only slows
inference, so builds are free to use the host. It existed because the iGPU held
the model in ordinary system RAM, where swapped-out GPU pages made inference
return garbage such as `"//////"` instead of failing. Swap is disabled for the
container on purpose, so an oversized build is OOM-killed and shows a red job
rather than thrashing the host. The cap is **per job and multiplies with
`FORGEJO_RUNNER_CAPACITY`** — capacity 2 at 12g is a 24 GB worst case. Set it
the same way as capacity, with `render-secrets.sh` plus a
`docker restart forgejo-runner`.

### After a Docker restart

`daemon.json` sets `live-restore: true`, so containers survive `systemctl
restart docker` and the package upgrades that trigger it. Their bind mount of
`/var/run/docker.sock` does not: the mount is tied to the inode that existed
when the container was created, and dockerd replaces the socket on start. The
runner then fails every job immediately with

```text
failed to query docker info: Cannot connect to the Docker daemon at unix:///var/run/docker.sock
```

while `docker ps` still shows it as `Up`, and Dockge loses its view of stacks
for the same reason. `scripts/docker-socket-refresh.sh` compares the inode
inside each socket-mounting container with the live one and restarts only the
stale ones. `deploy.sh` runs it on every timer tick, and the `docker.service`
drop-in from `bootstrap.sh` runs it right after dockerd starts. To repair it by
hand:

```bash
sudo /opt/homelab/scripts/docker-socket-refresh.sh
# or, if the script is not on the host yet:
sudo docker restart forgejo-runner dockge
```
