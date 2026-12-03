# Agent Notes

This repository is a Debian 13 + Docker Compose homelab. On the host it is
checked out at `/opt/homelab` and `deploy.sh` runs as root from there.

## What owns what

| layer | owner |
| --- | --- |
| host OS, packages, firewall, users | Debian on the host, provisioned by `scripts/bootstrap.sh` |
| host-specific settings (ports, bind IPs, runner capacity) | `/etc/homelab/host.env` on the host |
| services | `stacks/<name>/compose.yaml` |
| IoT Wi-Fi AP | `scripts/bootstrap.sh` and `systemd/homelab-iot-*.service` |
| deploy, backup, restore, secrets | `scripts/` |
| timers and units | `systemd/` |
| secrets at rest | `secrets/secrets.yaml` (sops/age) |
| live data | bind mounts under `/srv/docker/<service>` |
| bulk media and photos | DH2300 shares, mounted from `/mnt/nas` |
| backups | `/srv/backup` (LUKS + btrfs) + the NAS repo, pulled to Dendra |

Docker Compose is the source of truth. Use `docker`/`compose` for inspection;
do not create or reshape containers, networks or volumes by hand during normal
operation.

## Normal deploy

```bash
git push origin main        # from a workstation
```

The host's `homelab-deploy.timer` fetches `main`, runs `render-secrets.sh`,
validates every stack, checks free space, snapshots `/srv/docker` with btrfs,
then applies each stack with `compose up -d --build --wait` and runs
`healthcheck.sh`. It keeps the last `DEPLOY_SNAPSHOT_KEEP` (default 3)
snapshots and refuses to start below `DEPLOY_MIN_FREE_MB` (default 10240).

If the fetch fails, a timer run is a no-op; it does **not** reapply every stack
every 30 minutes. The recovery path is:

```bash
sudo /opt/homelab/scripts/deploy.sh --force --offline
```

`--offline`/`DEPLOY_SKIP_FETCH=1` skips `git fetch` and applies the current
HEAD, so a Forgejo outage does not block a deploy.

**Push changes; never rsync the repository onto the host.** When the checkout is
ahead of `origin/main`, `deploy.sh` sees "HEAD != origin" on every run and
re-applies the whole stack every 30 minutes, restarting Fluxer, Caddy and Hytale
each time.

Secrets must go through sops. Do not leave plaintext in the repository, and do
not commit generated `.env` files; `render-secrets.sh` writes them and
`.gitignore` covers them.

## Adding a stack

1. `stacks/<name>/compose.yaml` with `name:`, a pinned image digest or tag, and
   a `restart: unless-stopped` policy.
2. Bind mounts under `/srv/docker/<name>`; create the directories with the UID
   the image expects in `scripts/prepare-data.sh`.
3. Add secrets to `secrets/secrets.yaml` and render them in
   `scripts/render-secrets.sh`.
4. Add the stack to the ordered list in `scripts/deploy.sh` and to
   `scripts/healthcheck.sh` if it has a user-visible endpoint.
5. If it needs a host port, set it in `/etc/homelab/host.env` and add a `ufw`
   rule in `bootstrap.sh`.
6. Expose it through Caddy (`stacks/caddy/Caddyfile`), not by publishing ports.
7. Update `docs/operations.md` and this file.

## Backups

```bash
sudo /opt/homelab/scripts/backup.sh        # dumps + restic + repo snapshot
sudo /opt/homelab/scripts/restic-check.sh  # weekly verification
```

- Local repo: `/srv/backup/restic`, password in sops (`restic_password`),
  daily at 02:01 via `homelab-backup.timer`.
- NAS repo: `/mnt/nas/restic/homelab`, password `restic_nas_password`. Written
  by `restic-copy.sh` from the local repository, so it survives an NVMe failure
  without waiting for Dendra. `restic copy` never deletes; prune it separately.
- Photos live on the NAS (`/mnt/nas/personal/Photos`) and are a separate
  `--tag nas` snapshot inside the same repository. `backup.sh` refuses to run
  it unless the share is a live cifs mount, because an unmounted share is an
  empty directory and the snapshot would claim every photo was deleted.
- On-site copy: `homelab-restic-copy.timer` runs `scripts/restic-copy.sh`,
  which copies the local repository to `/mnt/nas/restic/homelab` every 30
  minutes. It is the copy that survives an NVMe or host failure.
- Off-box copy: **Dendra pulls** it every 30 minutes
  (`sftp:homelab:/srv/backup/restic` ->
  `/mnt/btrfs-raid1/backups/homelab/restic`, password
  `restic_dendra_password`). The homelab has no credential that can reach
  Dendra. Dendra's side is versioned in `scripts/dendra/` and installed to
  `~/.local/bin` with `scripts/dendra/install.sh`; the repository path is
  defined once in `homelab-restic-common.sh`. Dendra's timers were disabled
  when the mirror disks moved into the NAS, so there is currently **no copy
  outside the house**; a new off-site target is an open item.
- `restic copy` never deletes on the destination; Dendra runs its own
  `forget --prune`.
- Retention is `--keep-daily 14 --keep-weekly 8 --keep-monthly 12` on both.
- `homelab-docker-cleanup.timer` prunes unused images older than 14 days and
  build cache older than 7 days; `homelab-runner-cleanup.timer` removes runner
  cache files older than 14 days and job workspaces older than 7 days. Neither
  touches volumes, registration/config or the running job. They are installed
  by `bootstrap.sh`; `bootstrap.sh --enable-timers` enables them (the default is
  install-only so a fresh host can be verified first).

## Destructive actions

Do not delete, format, prune or overwrite anything unless the operator has
named the target and explicitly approved it. That includes `btrfs subvolume
delete`, `restic forget --prune`, `docker volume rm`, partitioning and `rm -rf`
of data directories. Inspecting and reversible changes are fine.

## Known sharp edges

- **Forgejo `SECRET_KEY` must never be regenerated.** It decrypts 2FA secrets
  and other encrypted rows. A new key makes every 2FA account fail with
  "enable two-factor authentication", and the error also blocks API tokens.
  The old host set `SECRET_KEY_URI=file:.../custom/conf/secret_key`, so the key
  is the **content of that file**, never the URI string. Grepping `^SECRET_KEY`
  in the old `app.ini` matches the URI and yields a 44-character value that
  looks plausible and is wrong.
- **Forgejo's built-in SSH user is `BUILTIN_SSH_SERVER_USER`, not `SSH_USER`.**
  `SSH_USER` only changes the username advertised in clone URLs; the server
  authenticates against the other setting (default `git`). Clone URLs use
  `forgejo@`.
- **Forgejo image paths default under `WORK_PATH`.** With the data volume at
  `/data` and `custom` at `/data/gitea`, avatars, attachments, LFS and the
  issue indexer silently point at `/data/gitea/...` unless set explicitly. The
  symptom is 404s and broken images.
- **Forgejo 17 removed the `[gpg]` config section.** Instance commit signing
  now lives under `[repository.signing]` (`SIGNING_KEY`, `FORMAT`), and the
  keyring is `GNUPGHOME`, not `[gpg] PATH`. The old keys do nothing, so
  `SIGNING_KEY` stays at `default`, which reads `commit.gpgsign` /
  `user.signingkey` from the internal git home (`/data/home`) and finds nothing;
  PRs then show "This instance has no key to sign this commit with." The
  instance key is at `/srv/docker/forgejo/data/git/.gnupg`; set `GNUPGHOME`
  there because Forgejo runs git with `HOME=/data/home`. In env form the dot in
  the section name is `_0X2E_`.
- **Forgejo's repo archive cache is per commit, not per release.** A cached
  zip/tar.gz/`.bundle` for every distinct commit requested lands under
  `/srv/docker/forgejo/archive/<repoID>/`; a crawler or CI walking a large
  repo's history can fill the disk even when only one release was published.
  The default cleanup is `@midnight` with `OLDER_THAN=24h`, so a day of
  requests accumulates. The stack disables web source downloads
  (`DISABLE_DOWNLOAD_SOURCE_ARCHIVES`) and sweeps every 30 minutes, but that
  switch does **not** guard the API archive endpoint (v17
  `routers/api/v1/repo/download.go`),
  so keep the `[cron.archive_cleanup]` schedule. Delete through the admin
  button or the cron, not `rm`, so the `repo_archiver` rows go too. The
  directory is already excluded from restic (`backup.sh`).
- **SMB mounts need `domain=WORKGROUP` and `cifs-utils`.** `mount.cifs` sends
  no domain unless the credentials file names one; `smbclient` defaults to
  `WORKGROUP`, so a share can work from `smbclient` and fail from `mount` with a
  bare `-13` and nothing attributable in the NAS log. `cifs-utils` must be
  installed (`bootstrap.sh` does it): without `/sbin/mount.cifs`, libmount calls
  `mount(2)` directly, `credentials=` never reaches the server, and the mount is
  anonymous. The symptom in both cases is
  `cannot mount //host/share read-only` followed by
  `cifs_mount failed w/return code = -13`.
- **An unmounted `/mnt/nas` is an empty directory, not an error.** Every script
  that touches a share checks `is_cifs_mount` (scripts/lib.sh) first: restic
  would otherwise record a snapshot saying every photo was deleted, and a
  repository would be created on the root filesystem. Do not guard with
  `mountpoint -q`, which an autofs mountpoint satisfies without the share being
  there.
- **qBittorrent has no network namespace of its own.** It runs with
  `network_mode: service:gluetun`, so its ports are gluetun's, `ports:` on the
  qbittorrent service is ignored, and the compose network only reaches the
  WebUI because `FIREWALL_INPUT_PORTS=8080` is set on gluetun. A VPN failure
  therefore looks like a healthy container that cannot be reached; check
  gluetun's health status, not qBittorrent's. If trackers do not resolve, give
  qBittorrent `dns: [127.0.0.1]` so it uses gluetun's resolver inside the
  tunnel namespace.
- **cifs cannot hardlink.** The \*arr import strategy assumes it can, so an
  import over the NAS mount is a move (seeding stops) or a copy (2x space).
  This is the one reason to mount the media share over NFSv3 instead: NFS
  supports hardlinks, SMB does not.
- **gluetun's healthcheck tests the tunnel, not the internet.** The image's
  own check waits for DNS and the public-IP lookup, which on a recreate can
  outlast the start period while PIA retries a TLS handshake. `compose up
  --wait` then aborts the whole deploy before qBittorrent is created (`condition
  service_healthy`). The override checks `tun0` and the default route instead;
  gluetun's `HEALTH_RESTART_VPN` still validates the real path internally. Do
  not "fix" a deploy failure by dropping the dependency: qBittorrent is bound
  to `tun0` and must not start before it exists.
- **PIA rotates VPN server IPs, and gluetun trusts its own persisted list.**
  `TLS Error: TLS key negotiation failed to occur within 60 seconds` on several
  remotes is stale data, not a firewall or credential fault: bad credentials log
  `AUTH_FAILED`, and a blocked port hangs on one address instead of moving on.
  Refresh with the tag from the stack — `docker run --rm -v
  /srv/docker/media/gluetun:/gluetun qmcgaw/gluetun:<tag> update -enduser
  -providers "private internet access"` — then recreate gluetun *and*
  qBittorrent, which shares gluetun's network namespace. `UPDATER_PERIOD=480h`
  keeps the list fresh, but the updater only runs after a tunnel is up, so it
  cannot rescue a boot that already selected a retired IP.
- **Byparr must not run inside gluetun.** Prowlarr solves a Cloudflare challenge
  through the solver, then throws the page away and re-fetches the URL with the
  `cf_clearance` cookie from its own egress. If the solve happened over PIA, the
  cookie is bound to the VPN address and the replay is challenged again. Only
  tagged indexers use it, so private trackers stay direct.
- **Byparr's image healthcheck probes every 15 minutes.** Its own definition
  uses `interval: 15m` with a 5 s start period, and Docker uses `interval` (not
  `start_interval`) during that period, so the first probe comes a quarter of an
  hour after start and `compose up --wait` waits for it. The stack overrides it
  with a 60 s interval; keep that override. The port stays closed until the
  solver is ready, so an early probe is safe. `/health` is not cheap: it launches
  the browser and loads google.com, which is why its timeout is 30 s, not the
  5 s a plain HTTP probe would take.
- **Prowlarr's "Test" on the indexer proxy is a weak signal.** It fetches
  `https://prowlarr.servarr.com/v1/ping` and only calls the solver when that
  ping itself comes back as a Cloudflare challenge, so a 408 there says nothing
  about your indexers. Worse, Prowlarr's 60 s default request timeout is shorter
  than Byparr's first solve (30 s-2 min), so a real solver can look broken. Set
  the proxy to 180 s and judge it with an indexer that carries the tag.
- **Byparr's startup fetches a GeoIP database from GitHub before it opens the
  port.** invisible-core bounds one transfer at 30 minutes and retries three
  times, so a crawling connection can hold `deploy.sh`'s `flock -n` for over an
  hour and every timer tick after it. The stack sets
  `INVISIBLE_DOWNLOAD_DEADLINE=120`; the healthcheck's `start_period` (360 s)
  plus its retries is sized above that worst case, not above a normal start.
- **Byparr fixes the challenge, not Prowlarr's cookie replay.** Indexers that
  fingerprint the replaying TLS/HTTP2 client still return
  `CloudFlareProtectionException` (1337x is the known one). `byparr-proxy`
  exists for that: it returns the solver body directly and Prowlarr speaks plain
  HTTP to it. It is not in the stack — one container and a custom Cardigann
  definition per site, and every search pays a fresh solve.
- **A dockerd restart leaves the runner and Dockge on a dead socket.** With
  `live-restore: true` containers keep running across `systemctl restart docker`
  (including the one an upgrade triggers), but their bind mount of
  `/var/run/docker.sock` still points at the replaced inode. The runner then
  fails every job instantly with `failed to query docker info: Cannot connect
  to the Docker daemon`, and Dockge stops seeing stacks, while both containers
  still look `Up`. `scripts/docker-socket-refresh.sh` compares inodes and
  restarts only the stale consumers; `deploy.sh` calls it on every tick and the
  `docker.service` drop-in from `bootstrap.sh` calls it right after dockerd.
- **`ufw` and wg-easy use different iptables backends.** ufw and Docker write
  nftables; wg-easy writes `iptables-legacy`. Forwarded VPN traffic is dropped
  unless ufw has `ufw route allow in on wg0`. Ping still works because
  `ufw-before-forward` accepts ICMP, which makes it look like a routing fault.
- **wg-easy 15 stores its uplink interface in the database**, seeded as `eth0`.
  On this host it must be `eno1`
  (`interfaces_table.device`), otherwise the generated MASQUERADE rules never
  match and the tunnel carries no traffic. It also refuses to start if
  `PASSWORD_HASH` (a v14 variable) is present in its environment.
- **The public names do not resolve locally.** `forgejo.sakul-flee.de` and the
  admin names are Cloudflare-proxied, and the router has no hairpin NAT. The
  host needs the `/etc/hosts` entry (public names -> `127.0.0.1`) for
  `deploy.sh`'s `git fetch` and for pulling the website image from Forgejo's
  registry.
- **AAAA records are inherited through CNAMEs.** `minecraft.` and `hytale.`
  are CNAMEs to the apex, so adding an AAAA to the apex publishes IPv6 for
  them too. Only do that when the router has IPv6 pinholes for `25565/tcp` and
  `5520/udp`; otherwise game clients that prefer IPv6 hit a black hole.
- **Split-horizon DNS only works for clients using CoreDNS.** LAN clients on
  the router's DNS get Cloudflare's addresses for the admin names and hit the
  VPN-only 403 in Caddy.
- **Home Assistant uses host networking, so 8123 is a host port.** `ufw`
  denies it to the LAN and `bootstrap.sh` allows it only from
  `172.16.0.0/12` for Caddy. A host that has not re-run `bootstrap.sh` since
  that rule was added serves `home.sakul-flee.de` as a 502. The name is
  DNS-only on purpose: if the proxy wildcard catches it, Caddy's `vpn_only`
  gate sees a Cloudflare edge and returns 403 to everyone.
- **Home Assistant ignores `http:` in YAML after the first boot.** 2026.x
  migrates it into `.storage/http` once (`yaml_migration_done`) and then uses
  the store, so a later YAML edit does nothing but raise a repair issue.
  Without `use_x_forwarded_for`/`trusted_proxies` in that store every proxied
  request is a 400 from aiohttp, which looks like Caddy or DNS breaking.
  `deploy.sh` reconciles the store. `configuration.yaml` itself is installed
  from the repo on every deploy, so YAML edits on the host do not survive.
- **Home Assistant must not load the Bluetooth integration.** Host networking
  exposes the host's adapter through `/sys/bus/usb`, so HA asks for
  `NET_ADMIN`/`NET_RAW` and logs an error every few seconds; those caps in the
  host netns would allow rewriting the firewall. `configuration.yaml`
  therefore expands `default_config` without `bluetooth` (and without
  `cloud`). Unloading `btusb` is not enough: the USB device stays enumerated.
- **The Forgejo runner config must not live under `/run`.** A bind-mounted
  file there is gone after a reboot, and the container (restart policy) starts
  before `render-secrets.sh` re-creates it, so Docker creates a directory in
  its place. The runner then loops on `read /config.yaml: is a directory`, and
  `docker-socket-refresh.sh` cannot repair it because the container is not
  running. The rendered config lives at `/srv/docker/forgejo-runner/config.yaml`
  (excluded from backups, on the LUKS root).
- **Paperless refuses to start without `PAPERLESS_SECRET_KEY`.** It is rendered
  from sops to `/run/homelab/secrets/paperless/paperless_secret_key` and read
  through `PAPERLESS_SECRET_KEY_FILE`. The file must not end in a newline
  (`render-secrets.sh` uses `jq -j`); a hand-edited copy with one produces a
  key containing a newline and a confusing session/auth failure. Do not rotate
  the key on an existing install: every session and token is invalidated,
  though the documents are unaffected.
- **The databases keep the cluster in `/var/lib/postgresql/<major>/docker`.**
  Forgejo, Fluxer and Paperless all mount the parent `/var/lib/postgresql`, not
  `.../data`; a pre-18 layout with `PG_VERSION` at the mount root (Fluxer was
  one) has to be moved. A PostgreSQL major bump is a data migration: the image
  refuses to start against the previous major's directory. Renovate proposes
  these majors as ordinary updates, and the merged tag only breaks the stack on
  its next recreate. All three are on 19; see `docs/operations.md` →
  PostgreSQL upgrades.
- **Paperless is DNS-only.** `paperless.sakul-flee.de` is in
  `cloudflare-ddns`'s `IP4_DOMAINS` and the CoreDNS split-horizon pattern. If
  it resolves through Cloudflare, the `vpn_only` gate sees an edge and returns
  403. `PAPERLESS_URL` and Caddy's `header_up Host` are the matching pair for
  the reverse proxy; without them Django returns 400.
- **Tika's JVM defaults to 25% of host RAM.** The stack sets
  `JAVA_TOOL_OPTIONS=-Xmx2g` (the image does not read `JAVA_OPTS`); keep it, or
  Tika can crowd out the other stacks.
- **Ollama runs CPU-only, and that is deliberate.** It used to build a derived
  image with Mesa's RADV ICD and pass `/dev/dri` through. The 680M has only
  512 MB of dedicated VRAM, so the weights went to GTT, which is ordinary system
  RAM: when a build drove the host low on memory the driver swapped those pages
  out and the GPU emitted degenerate output — one token repeated forever,
  `"//////"` for Qwen3.5, `<unused49>` for Gemma 4 — while the CPU backend on
  the identical weights stayed coherent. It affects any model, so do not chase
  it as a Gemma or application bug, and check `MemAvailable`, `SwapFree` and
  `pgmajfault` before blaming anything (`/sys/class/drm/card0/device/
  mem_info_gtt_used` shows the GTT the iGPU would use). Q4_K_M on the CPU is
  also faster: 8.8 tok/s against 2.0 on the iGPU, with prefill ~34 tok/s.
  Re-enabling the GPU needs the Dockerfile from `87f6eeb4` *and* a firmware UMA
  carve-out big enough to hold the model; without one, a routine Rust build
  corrupts inference again.
- **Gemma 4 is also broken on Ollama's Vulkan backend specifically.** It returns
  `<unused49>` over and over (ollama#15261, llama.cpp#21516) regardless of
  memory, and `gemma4:e4b` is hit too. The stack serves `qwen3.5:9b`.
- **Ollama's model store is excluded from restic.** `/srv/docker/ollama` holds
  several GB of re-downloadable weights; there is no backup of it. Paperless'
  `data/llm_index` is backed up and can also be rebuilt with
  `document_llmindex rebuild`.
- **Ollama has no authentication and is reachable only on the `homelab-ai`
  network.** There is no published port; only Paperless and OpenCode are
  attached. Do not put Caddy, Forgejo or another public-facing stack on it, and
  use `docker exec` for host-side checks. OpenCode's Ollama provider is
  optional and never the default. All consumers use the
  65536-token window; Paperless still only sends 4,000 characters for
  suggestions.
- **The AI network is called `homelab-ai`, not `ai`.** Docker's embedded DNS
  resolves `<container>.<network>` as well as plain container names, so
  container `opencode` on a network named `ai` answered for `opencode.ai` and
  every request to the OpenCode Go API went to the container itself
  (`ECONNREFUSED` on 443). The same applies to any network whose name is a
  public TLD (`net`, `dev`, `cloud`, …). Keep network names out of the DNS
  namespace of real domains.
- **Paperless 3.x consumes duplicates by default.** It detects identical
  original/archive checksums but still creates the document and marks it.
  `PAPERLESS_CONSUMER_DELETE_DUPLICATES=true` restores rejection at
  consumption. Existing ones are in the Duplicates filter
  (`has_duplicates=true`); re-saved/re-OCR'd near-duplicates need
  `document_fuzzy_match`.
- **Paperless index writes must run as the `paperless` user.** A raw
  `docker exec python3` runs as root; `bulk_edit.delete` and other index work
  then leaves root-owned Tantivy/LLM index files, and search fails with
  `PermissionDenied` on `.managed.json`. Use the management-command wrappers,
  `docker exec -u paperless`, or `paperless-dedupe.py`, which drops privileges
  itself. Recover with `chown -R paperless:paperless` on `data/index` and
  `data/llm_index`, then `document_index reindex --recreate`.
- **Paperless AI is request/response, not an offline queue.** Suggestions are
  synchronous: a timeout returns 503, a provider error 502, and nothing is
  retried. Chat streams and shows a generic error when the model is
  unreachable. The daily LLM index update does not retry. Core Paperless is
  unaffected. Suggestions only send the first 4,000 characters of a document;
  the 65,536-token window is shared with OpenCode and chat's five
  ~1,024-token chunks.
- **OpenCode sessions live in one SQLite database.** It is
  `/srv/docker/opencode/home/.local/share/opencode/opencode.db`. Never copy a
  database from a newer OpenCode into an older image, and stop the service (or
  use `sqlite3 .backup`) before copying it. `stacks/openchamber` is only a UI
  on the same server, not a second store.
- **`forgejo_pat` is an admin PAT.** It can push to any repo the account can
  write, and the Forgejo runner mounts the Docker socket, so use a dedicated
  non-admin user or disable Actions on repos OpenCode can write.
- **Deploy snapshots are local rollback points, not backups.** `deploy.sh`
  snapshots all of `/srv/docker`, which includes the Forgejo runner
  cache/workspaces, OpenCode and the Ollama model store. Changes in those large
  trees create exclusive extents in older snapshots. Keep the retention short
  (`DEPLOY_SNAPSHOT_KEEP`, default 3), keep `DEPLOY_MIN_FREE_MB` (default
  10240) meaningful, and move bulk data outside `/srv/docker` if it grows
  again. `du -sh /srv/snapshots/*` counts shared extents; use
  `btrfs filesystem usage /`. `scripts/promote-subvolume.sh` prepares a bulk
  directory as a nested subvolume; nested data is excluded from the deploy
  snapshot and is not part of a parent-subvolume rollback.
- **A full root can leave Docker network endpoints orphaned.** A stopped/crashed
  container can leave an endpoint named like the container in its project
  network, so `compose up` fails with "endpoint with name … already exists"
  and `compose down` cannot remove the network. Restart dockerd (live restore
  keeps containers up) or give the stack a fresh network name; do not remove
  `/var/lib/docker/network/files/local-kv.db`.
- **The IoT AP is a host unit, not a stack.** `wlp2s0` (MT7921) is a 2.4 GHz-only
  routed network: `hostapd`, a dedicated dnsmasq and a `DOCKER-USER` rule.
  `bootstrap.sh` installs it; `deploy.sh` does not. After changing
  `bootstrap.sh`, run bootstrap once by hand or the AP changes never land.
  Docker DNATs published ports before ufw's filter, which is why the segment is
  blocked in `DOCKER-USER` (`scripts/iot-firewall.sh`) instead of with a plain
  ufw route rule. See `docs/iot-wifi.md`. ufw's stock `before.rules` also accepts
  ICMP echo-request before user rules, so the same unit adds an `inet
  homelab_iot` nftables chain at priority -10 to drop private destinations and
  ICMP before ufw runs. Do not remove it just because the ufw rules look
  sufficient: pings would start working again.
- **The IoT AP depends on the host being unlocked and up.** Root is LUKS, so
  after a power loss the devices stay offline until the host is unlocked. It is
  one radio: no 5 GHz SSID, no DFS, and no client/AP concurrency in use.
- **`/etc/hostapd/iot.conf` contains the WPA passphrase.** hostapd cannot read
  it from a file and the AP must start before the first deploy renders `/run`,
  so the generated config persists at 0600 on the LUKS-encrypted root. sops
  (`iot_wifi_passphrase`) is still the source; `render-secrets.sh` rewrites it
  and restarts the unit only when the rendered config changed.
- **Firefly III's `APP_KEY` is exactly 32 characters and must never be
  rotated.** It encrypts session cookies and encrypted database values.
  `openssl rand -base64 32` is 44 characters, not 32; use `openssl rand -hex 16`
  for `firefly_app_key` and `firefly_static_cron_token`. A trailing newline
  pasted into sops becomes a 33rd character, and the image then refuses to
  start. `render-secrets.sh` validates both lengths before writing.
- **Firefly's whole `storage/` tree is a bind mount, owned by UID/GID 33.** It
  holds the Passport OAuth keys and file sessions, not just uploads. Mounting
  only `storage/upload` makes every recreate invalidate personal access tokens
  and log users out. A restore must pair `storage/` with the same
  `firefly_app_key`.
- **Firefly needs `APP_URL` and `TRUSTED_PROXIES=**` behind Caddy.** Without
  them it emits `http://` links and its CSP/forms break. Both finance names are
  DNS-only and `vpn_only`; a Cloudflare-proxied record makes Caddy see an edge
  and return 403. Firefly publishes only `version-x.y.z` tags (old patch tags
  are deleted after ~6 months), which is why `renovate.json` has an
  `extractVersion` rule for `fireflyiii/core` and `fireflyiii/data-importer`.
- **The FinTS importer config is a bank secret, not a backup candidate.**
  `stacks/firefly-fints` is the community FinTS tool at
  `firefly-fints.sakul-flee.de`, gated by `vpn_strict` because its UI has no
  auth. `/srv/docker/firefly-fints/configurations` (0700 root) holds the ING
  username, PIN/password, the TAN-free persistence string and a Firefly PAT; it
  is excluded from restic, never committed, and must be re-entered after a host
  loss. ING's FinTS URL is `https://fints.ing.de/fints` (no trailing slash; the
  importer rejects one), bank code `50010517`, and the importer's 2FA method is
  `NoPsd2TanMode` (“None (for ING-DiBa)”). ING requires a
  website login roughly every 90 days; use the same first factor as online
  banking (Zugangsnummer + Internetbanking PIN, or Benutzername + Passwort),
  not the mobilePIN, DiBa-Key or Telebanking PIN. When the renewal is due, the
  importer fails with FinTS `9942` and `9800`; log in at ing.de, open `/flush`
  on the importer, and retry. Three failed logins can block the FinTS access.
  ING’s FinTS retention is only a rolling ~60 days. The whole available window
  (e.g. `2026-09-30` to `2026-11-30`) can be fetched in one request; the cutoff
  is retention, not a per-request 30-day cap. Anything older returns an empty
  statement regardless of range, so use a CSV/CAMT export for history.
- **Deploy keys**: root on the host holds a Forgejo deploy key for
  `SakulFlee/HomeLab`. That key is what lets the timer fetch. Do not remove it
  without replacing the fetch mechanism.

## Verification

```bash
docker ps --format '{{.Names}}\t{{.Status}}'
systemctl --failed
systemctl list-timers | grep homelab
sudo /opt/homelab/scripts/healthcheck.sh
```

For the IoT AP:

```bash
systemctl status homelab-iot-ap homelab-iot-dhcp homelab-iot-firewall
iw dev wlp2s0 info
cat /var/lib/misc/dnsmasq-iot.leases
```

When testing the segment from a phone, turn off its WireGuard tunnel first: an
authenticated VPN client reaches the LAN through `wg0`, not through `wlp2s0`,
and will make the isolation look broken.

For the backup chain:

```bash
sudo restic -r /srv/backup/restic --password-file /run/homelab/secrets/restic-password snapshots
# on Dendra:
restic -r /mnt/btrfs-raid1/backups/homelab/restic --password-file ~/.config/restic/dendra-password snapshots
```

## Legacy

The repository described a NixOS + Incus host until November 2026. `nixos/`,
`incus/`, `PLAN.md` and the migration docs were deleted; `git log -- nixos
incus` and the commits before their removal still contain them. None of it is
deployed, and nothing on the host runs `nix`, `nixos-rebuild`, `incus`, `tofu`
or `gen-tf.sh` any more.
