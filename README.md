# selfhost

- [forgejo](https://codeberg.org/Forgejo/forgejo)
- [open-webui](https://github.com/open-webui/open-webui)
- [paperless-ngx](https://github.com/paperless-ngx/paperless-ngx)
- [vert](https://github.com/VERT-sh/VERT)
- [copyparty](https://github.com/9001/copyparty)
- [obsidian-livesync](https://github.com/vrtmrz/obsidian-livesync)
- [bentopdf](https://github.com/alam00000/bentopdf)
- [viniplay](https://github.com/ardoviniandrea/ViniPlay)
- [aiostreams](https://github.com/Viren070/AIOStreams)
- [ezbookkeeping](https://github.com/mayswind/ezbookkeeping)
- [docktail](https://github.com/marvinvr/docktail)
- [traefik](https://github.com/traefik/traefik)
- [cloudflared](https://github.com/cloudflare/cloudflared)
- [watchtower](https://github.com/containrrr/watchtower)
- [dozzle](https://github.com/amir20/dozzle)
- [icloudpd](https://github.com/icloud-photos-downloader/icloud_photos_downloader)
- [immich](https://github.com/immich-app/immich)
- [uptime-kuma](https://github.com/louislam/uptime-kuma)

## Hosts

Everything runs as VMs on a single Proxmox node.

| Host | Folder | Exposure | Runs |
|---|---|---|---|
| `mossy` | `mossy/` | Tailscale only: `*.walle.casa` through traefik (`svc:proxy`, see [traefik](#traefik)); no internet exposure | everything not listed below |
| `copyparty` | `copyparty/` | Internet, via its own Cloudflare tunnel | copyparty, cloudflared, watchtower |
| `runner` | `runner/` | None (outbound only); reaches Forgejo over the tailnet at `git.<tailnet>.ts.net` (`tag:ci`) | forgejo-runner (Docker-in-Docker), watchtower |
| `aiostreams` | `aiostreams/` | Internet (addon paths only) via its own Cloudflare tunnel; dashboard on the tailnet via `tailscale serve` | aiostreams, cloudflared, watchtower |
| `forgejo` | `forgejo/` | Internet (`git.boranseckin.com`) via its own Cloudflare tunnel; tailnet service `svc:git` (HTTPS and git SSH) via `tailscale serve --service` | forgejo, postgres, cloudflared, watchtower |
| `photos` | `photos/` | None (outbound to iCloud only); icloudpd UI via `tailscale serve`, Immich as tailnet service `svc:immich` | icloudpd, immich, watchtower |

Each host clones this repo and runs the compose files in its own folder:

```bash
git clone https://git.boranseckin.com/boranseckin/selfhost ~/selfhost
cd ~/selfhost/<host>
docker compose -f <service>.yaml up -d
```

Secrets (`*.secret`) are gitignored and live next to the compose files on each host.
systemd units in a host folder are symlinked into `/etc/systemd/system/`, e.g.
`sudo ln -s ~/selfhost/mossy/walrus-plays.timer /etc/systemd/system/`.
Files every host uses unchanged live once in `common/`: `watchtower.yaml` (all hosts),
`cloudflared.yaml` (internet-facing VMs) and the `docker-check` monitoring. Run the shared
compose files from the host folder, since `cloudflared.yaml` reads `cloudflared.secret` from
the current directory:

```bash
cd ~/selfhost/<host>
docker compose -f ../common/watchtower.yaml up -d
docker compose -f ../common/cloudflared.yaml up -d
```

### Container logs

Every host has `common/daemon.json` as `/etc/docker/daemon.json`: Docker's `local` log driver,
compressed and rotated at 5 × 20 MB per container. Docker's default (`json-file`, no limit) grows
forever. New VMs get it from the template (see [Internet-facing (dmz) VMs](#internet-facing-dmz-vms));
Docker's packages don't ship a `daemon.json`, so installing Docker later keeps it. It only applies to
containers created after the daemon (re)starts.

### Monitoring

Every host runs `common/docker-check.py` (stdlib-only Python) from the
`docker-check@<host>.timer` template (every 5 min), which pings healthchecks.io: success when all
containers are running and healthy, failure (with details) when one is stopped, unhealthy,
was restarted by its restart policy since the last run, or the check itself crashes.
A missing ping also alerts, so a dead VM or timer is caught. The instance name is the host folder;
the unit loads that folder's `healthcheck.secret` with `EnvironmentFile=`.

```bash
sudo ln -s ~/selfhost/common/docker-check@.service ~/selfhost/common/docker-check@.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now docker-check@<host>.timer
python3 ~/selfhost/common/docker-check.py --dry-run   # print the report without pinging
```

The ping URL lives in each host's `healthcheck.secret` (`HC_CONTAINERS_URL=…`).

Backups are monitored with the built-in notification systems of PVE and PBS only (see Backups below):

- **Failures email.** Both PVE and PBS have an SMTP target `smtp-to-root` (Zoho) and a
  `warn-matcher` (severity warning, error, unknown). Disk health is covered by `smartd`, which mails
  root; PVE forwards that mail through the same notification system.
- **Missed runs alert.** Webhook targets `hc-ok` / `hc-fail` ping healthchecks.io with the project
  ping key (stored as the webhook secret `pingkey`). PVE pings the check `pve-backup` for the 02:00
  backup job (`type=vzdump`); PBS pings `pbs-{{ fields.type }}-{{ fields.datastore }}`, currently
  only for the 03:00 B2 sync (`pbs-sync-offsite`). Matchers route `info` to `hc-ok` and
  `warning`/`error` to `hc-fail`. To watch another PBS job, add a check with the matching slug and
  add its type to the PBS `hc-*` matchers.
- Not monitored (accepted): thin pool usage on `local-lvm`.

### Backups

Proxmox Backup Server (PBS) runs on the pve host itself (`proxmox-backup-server` package, web UI on
the tailnet at `https://pbs.walle.casa`, see [Names and certificates](#names-and-certificates)).
It keeps two encrypted, deduplicated copies of
every VM, which makes three copies in total (3-2-1):

| Copy | Where | Kept |
|---|---|---|
| Live VM disks | NVMe, thin pool `local-lvm`; the `photos` data disk is on the HDD (PVE storage `hdd-lvm`, see [photos](#photos)) | — |
| PBS datastore `hdd` | 1 TB USB HDD on pve (LVM VG `backup`, LV `pbs-local` at `/mnt/datastore/hdd`) | 14 daily |
| PBS datastore `offsite` | Backblaze B2 bucket `mossy-pbs` (S3 backend; local cache on the HDD, LV `pbs-s3cache` at `/mnt/datastore/s3cache`) | 7 daily, 2 weekly |

Nightly schedule:

| Time | Job | Where it's configured |
|---|---|---|
| 01:45 | Back up pve's own config (`/etc`, `/etc/pve`, `/root`) to datastore `hdd` as `host/pve` | pve: `pve/pve-host-backup.timer` |
| 02:00 | Back up all VMs except 103 (runner), including the 9000 template, to PVE storage `pbs` (= datastore `hdd`), snapshot mode with fleecing on `local-lvm` | PVE: Datacenter → Backup |
| 03:00 | Sync job `hdd-to-offsite`: copies new snapshots to `offsite` (encrypted only, never removes) | PBS |
| 04:30 / 04:45 | Prune `hdd` / `offsite` | PBS |
| 05:00 daily / Sun 05:30 | Garbage collection `hdd` / `offsite` | PBS (datastore options) |
| Sat 06:00 / monthly | Verify `hdd` / `offsite` | PBS |

How it fits together:

- **Encryption is client-side.** PVE encrypts every chunk before it reaches PBS, so the HDD and B2
  only ever hold ciphertext; the sync copies chunks without decrypting them.
- **PVE can't delete backups.** It connects to PBS on the same host (see
  [Names and certificates](#names-and-certificates)) with the API token `pve@pbs!backup`, which
  has `DatastoreBackup` on `hdd` (can't prune) and `DatastoreReader` on `offsite` (read only). The
  PVE storage keeps `keep-all=1`; only PBS's prune jobs delete. Synced snapshots on `offsite` are
  owned by `root@pam`.
- **The HDD can't silently fall back to the root disk.** Both mounts are in `/etc/fstab` with
  `nofail`, and the empty mount folders are `chattr +i`. If the drive is missing, writes fail and the
  job alerts instead of filling `/`.
- **B2 needs a quirk.** The S3 endpoint `backblaze` (region `ca-east-006`) needs
  `provider-quirks skip-if-none-match-header`, because B2 rejects conditional writes with 501. The
  bucket key can delete (PBS garbage-collects), and the bucket keeps deleted versions for 7 days.
- **PVE storage `pbs-offsite`** points at `offsite` for restores from B2. It is disabled when not
  needed (`pvesm set pbs-offsite --disable 0` to use it).
- **pve's own config is backed up too.** `pve/pve-host-backup.service` runs
  `proxmox-backup-client` with PVE's storage token and encryption key, so it can't prune either and
  the key in Bitwarden decrypts it. `/etc/pve` (storage, jobs, notifications, firewall incl. the
  `dmz` group) is a separate archive because pxar doesn't cross into its FUSE mount. pve doesn't
  clone this repo: the units are plain copies of `/etc/systemd/system/pve-host-backup.*`. It pings
  the check `pve-host-backup` with the run's log; the URL is `HC_HOST_BACKUP_URL` in
  `/root/healthcheck.secret`.
- **Databases rely on the VM backup alone** (no separate dumps). The guest agent freezes the guest's
  filesystems for the snapshot, so Postgres and CouchDB see a clean crash and recover on start;
  Postgres replays its WAL (`database system was interrupted … redo done`).

Restore:

- **One VM:** VM → Backup (storage `pbs`) → Restore, or
  `qmrestore pbs:backup/vm/<vmid>/<time> <new-vmid> --storage local-lvm --unique 1`. Tick
  *Live restore* to boot the VM immediately while it restores in the background. To test, move the
  copy to the isolated bridge `vmbr99` and set `onboot 0` before starting it.
- **Single files:** storage `pbs` → Backups → File Restore (PVE boots a small helper VM that reads the
  disk).
- **From B2:** enable `pbs-offsite` and restore from it the same way.
- **pve's config:** restore archives into a scratch folder and copy back only what's needed, never
  over a running system's `/etc`:
  `proxmox-backup-client restore host/pve/<time> pve.pxar /root/restore/pve --keyfile <key>`
  (list snapshots with `proxmox-backup-client snapshot list host/pve`; repository and token as in
  the unit).
- **pve is gone (new hardware or a dead NVMe):** install PVE, add the PBS no-subscription repo,
  install `proxmox-backup-server`. Then either attach the HDD and re-add datastore `hdd` on
  `/mnt/datastore/hdd`, or, from B2, recreate the S3 endpoint and the datastore **with the same
  name**:
  `proxmox-backup-manager datastore create offsite <cache-path> --backend type=s3,client=backblaze,bucket=mossy-pbs --reuse-datastore true --overwrite-in-use true`.
  Recreate the token and ACLs, add the storage in PVE with the key from Bitwarden
  (`--encryption-key <file>`), and restore the VMs. Only one PBS may use an S3 datastore at a time.
  Until PBS has its Let's Encrypt certificate again, add the storage with `--server localhost` and
  the self-signed `--fingerprint`; afterwards switch it to the hostname as described in
  [Names and certificates](#names-and-certificates).

### Firewall

Proxmox firewall, configured in the web UI (`/etc/pve/firewall/cluster.fw`,
`/etc/pve/nodes/pve/host.fw`, `/etc/pve/firewall/<vmid>.fw`). Tailscale's own iptables chains
(`ts-input`, `ts-forward`) run before Proxmox's, so tailnet traffic and pve's exit-node forwarding
are never filtered by these rules.

| Scope | Policy | Allowed in |
|---|---|---|
| pve (host) | input DROP | `tailscale0`, UDP 41641 (Tailscale direct), ping, SSH from `192.168.0.0/24` |
| mossy (101) | input DROP; outbound open (not internet-facing, so no `dmz` group) | SSH from `192.168.0.0/24`, UDP 41641 (Tailscale direct), ping. Services are reached only through docktail on the tailnet, and a stray `ports:` mapping stays closed to the LAN |
| dmz VMs (102–105) | input DROP, security group `dmz` | SSH from pve (192.168.0.100) only; out: DNS to the router, LAN blocked (see Internet-facing VMs below) |

- **Web UI is tailnet-only.** It is reached at `https://pve.walle.casa` (see
  [Names and certificates](#names-and-certificates)), so 8006, 3128 and 5900–5999 are closed to the
  LAN. If Tailscale is down: `ssh -L 8006:localhost:8006 root@192.168.0.100`.
- **PBS web UI** is the Tailscale Service `svc:pbs` (`https://pbs.walle.casa`), hosted by pve
  (auto-approved for `tag:pve`). Port 8007 itself is also reachable on pve's tailnet address by members.
- **pve is `tag:pve` on the tailnet** with no outbound grants; policy tests ensure servers, dmz and
  ci can't reach it. Because of that it can't reach the tailnet DNS resolver (the Pi), so it runs
  `--accept-dns=false` and resolves through Pi-hole (`192.168.0.111`) with the router as fallback
  (PVE → System → DNS). pve can't resolve `*.ts.net` names, which it doesn't need.
- **The `local_network` alias is set to `192.168.0.100/32`.** Proxmox always adds `local_network` to
  the `management` ipset (8006, 22, 3128, VNC), and by default that is the detected LAN. A custom
  `management` ipset does *not* replace it; overriding the alias does.
- `rpcbind` is masked on pve (no NFS).
- Wake-on-LAN (`eno1`, `Wake-on: g`) is handled by the NIC while pve is off, so it isn't affected
  by the firewall.

### Names and certificates

The PVE and PBS web UIs use names under `walle.casa`, the domain for home infrastructure, with
Let's Encrypt certificates, but are only reachable on the tailnet. The apps on mossy use the same
domain through a reverse proxy, see [traefik](#traefik). The names resolve publicly to
tailnet IPs, which can't be reached from the internet; nothing is opened to the internet.

| Name | Resolves to | `tailscale serve` on pve | Backend |
|---|---|---|---|
| `pve.walle.casa` | `100.67.177.103` (pve's tailnet IP) | `tailscale serve --bg --tcp=443 tcp://localhost:8006` | pveproxy |
| `pbs.walle.casa` | `100.97.78.35` (`svc:pbs` VIP) | `tailscale serve --bg --service=svc:pbs --tcp=443 tcp://localhost:8007` | proxmox-backup-proxy |

- **DNS:** each name has a public A record in Cloudflare (DNS only, not proxied: Cloudflare can't
  reach tailnet IPs) and the same Pi-hole local record. The Pi-hole copy keeps the names working
  when the internet connection is down; the public copy covers devices that don't use the Pi. Point
  them at tailnet IPs, not LAN IPs, because the UIs are closed to the LAN, and update both copies
  together.
- **Hostname:** pve's FQDN is `pve.walle.casa` (`/etc/hosts`, search domain in PVE → System → DNS,
  postfix `myhostname`). The node name is still `pve`, so `/etc/pve/nodes/pve/` is unchanged. The
  internal `pve-ssl.pem` (signed by the PVE cluster CA) still says `pve.boranseckin.invalid`; it
  isn't served to browsers and doesn't matter.
- **Certificates:** PVE and PBS each use their built-in ACME client (PVE: Datacenter → ACME and
  pve → System → Certificates; PBS: Certificates → ACME) with a Let's Encrypt account and a
  Cloudflare DNS-01 plugin (`CF_Token` scoped to Zone → DNS → Edit on `walle.casa` only, plus
  `CF_Zone_ID`). The separate zone keeps the token, which is stored on pve, away from the public
  `boranseckin.com` records (`git.`, `www.`). DNS-01 proves ownership with a temporary public TXT
  record, so neither host has to be reachable from the internet. Certificates land in
  `/etc/pve/nodes/pve/pveproxy-ssl.{pem,key}` and `/etc/proxmox-backup/proxy.{pem,key}`, and renew
  automatically (PVE: `pve-daily-update.timer`, PBS: its daily update task) when under 30 days
  remain. Each host puts all its ACME domains into one certificate, so a domain the token can't
  validate makes the whole order (and every renewal) fail. The names appear in public Certificate
  Transparency logs.
- **PVE → PBS storage:** `pbs` and `pbs-offsite` use `server pbs.walle.casa` with **no
  `fingerprint`**, so PVE validates the Let's Encrypt certificate against the system CA store and
  keeps working across renewals. A pinned fingerprint matches one exact certificate and breaks on
  every renewal. On pve only, `/etc/hosts` has `127.0.0.1 pbs.walle.casa`, so the connection
  stays local on `:8007` instead of going to the tailnet VIP (pve has no outbound tailnet grants).
  `server` is fixed in the storage API (`pvesm set` rejects it), so it was changed by editing
  `/etc/pve/storage.cfg`; the token secret and encryption key live in `/etc/pve/priv/storage/` keyed
  by storage ID and are unaffected.
- **No port in the URL:** `tailscale serve` runs in TCP mode, forwarding raw TCP from 443 to the
  backend, so the browser's TLS handshake reaches pveproxy/PBS and gets the Let's Encrypt
  certificate. The HTTPS mode used before ended TLS in tailscaled with the `*.ts.net` certificate.
  As a result, `https://pve.<tailnet>.ts.net` and `https://pbs.<tailnet>.ts.net` now show a
  certificate mismatch. `https://pve.walle.casa:8006` still reaches pveproxy directly (the
  `svc:pbs` VIP only serves 443).

### traefik

The apps on mossy are reached at `https://<app>.walle.casa` through one reverse proxy,
`mossy/traefik.yaml`. Like PVE and PBS it is tailnet-only and nothing is opened to the internet.

```
https://logs.walle.casa
  → DNS *.walle.casa → svc:proxy VIP
  → tailscaled on mossy: raw TCP 443 → traefik:443 (docktail labels, no TLS termination)
  → traefik ends TLS with the *.walle.casa certificate, matches the Host header to a router
  → plain HTTP to the app container over the `proxy` network
```

| Name | App | Port |
|---|---|---|
| `paperless.walle.casa` | paperless | 8000 |
| `money.walle.casa` | ezbookkeeping | 8080 |
| `pdf.walle.casa` | bentopdf | 8080 |
| `convert.walle.casa` | vert | 80 |
| `obsidian.walle.casa` | obsidian (CouchDB) | 5984 |
| `logs.walle.casa` | dozzle | 8080 |
| `ai.walle.casa` | open-webui | 8080 |
| `tv.walle.casa` | viniplay | 8998 |
| `uptime.walle.casa` | uptime-kuma (internet/LAN/DNS monitoring) | 3001 |
| `traefik.walle.casa` | traefik dashboard (no auth, tailnet only) | — |

- **DNS:** one Cloudflare A record `*` → the `svc:proxy` VIP (`100.92.38.120`), DNS only. Explicit
  records (`pve`, `pbs`) take precedence over the wildcard, so new apps need no DNS changes.
- **Certificate:** one Let's Encrypt certificate for `walle.casa` and `*.walle.casa`, from
  Traefik's built-in ACME client with Cloudflare DNS-01.
- **Access:** anyone with a tailnet grant to `svc:proxy` reaches every app behind it, so ACLs can
  no longer limit access per app. Per-app limits would have to go in Traefik (middlewares).
- **Only HTTPS:** only port 443 is forwarded; `http://` URLs don't redirect.

### copyparty

- `cloudflared.secret`: `TUNNEL_TOKEN=...` for the `copyparty` tunnel.
- `accounts.secret`: copyparty `[accounts]` section, included from `copyparty.conf`.
  Generate the hash with the salt from `copyparty.conf`:

  ```bash
  docker run --rm -it copyparty/ac --ah-alg argon2 --ah-salt <ah-salt> --ah-cli
  ```

### runner

- `forgejo-runner.secret`: the runner's YAML config, mounted as `/data/runner-config.yml`.
  Create the runner in Forgejo (Actions → Runners → Create new runner) and put its uuid and token
  under `server.connections.forgejo`, with `url: https://git.<tailnet>.ts.net/`.

The runner VM holds no data worth keeping, so it is excluded from VM backups; rebuild it from the
template and re-register instead.

### aiostreams

- `aiostreams.secret`: `BASE_URL` (the public URL), `SECRET_KEY`, `DATABASE_URI`, `AIOSTREAMS_AUTH`,
  `TMDB_ADDON_URL`.
- `cloudflared.secret`: `TUNNEL_TOKEN=...` for the `aiostreams` tunnel. The tunnel only routes the
  authenticated Stremio addon paths (`/stremio/<uuid>/<key>[/v/<variant>]/<resource>`) to
  `http://aiostreams:3000`; everything else, including `configure`, returns 404. cloudflared doesn't
  anchor path patterns, so the rule is:
  `^/stremio/[^/]+/[^/]+(/v/[^/]+)?/(manifest\.json$|(stream|meta|catalog|subtitles)/)`.
- Dashboard: tailnet only, published by the VM itself (no docktail on dmz VMs):
  `sudo tailscale serve --bg 3000` → `https://aiostreams.<tailnet>.ts.net/dashboard`.

### forgejo

- `forgejo.secret`: `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`. Forgejo's own secrets
  (`SECRET_KEY`, `INTERNAL_TOKEN`, LFS JWT) and SSH host keys live in the `forgejo_data` volume.
- `cloudflared.secret`: `TUNNEL_TOKEN=...` for the `forgejo` tunnel (`git.boranseckin.com` →
  `http://forgejo-server-1:3000`).
- Tailnet: the VM hosts the Tailscale service `svc:git` itself (git SSH on the service's own address,
  so it doesn't collide with the VM's sshd on 22). The host is approved by hand in the admin console
  (Services → git); `tag:dmz` is deliberately not in `autoApprovers`, so other dmz VMs can't host it.

  ```bash
  sudo tailscale serve --bg --service=svc:git --https=443 http://127.0.0.1:3000
  sudo tailscale serve --bg --service=svc:git --tcp=22 tcp://127.0.0.1:2222
  ```

- Backups: the daily whole-VM backup (guest agent freezes the filesystem; Postgres recovers from the
  snapshot like from a power loss), so no separate database dump.
- Every host pulls this repo from here, so during a Forgejo outage hosts keep running but can't pull.

### photos

Backup of the personal iCloud Photos library (iCloud stays the primary copy).

- `icloudpd.secret`: `APPLE_ID=...`. The Apple ID password is never stored: it and the 2FA code are
  typed into icloudpd's web UI. Use the real password; app-specific passwords always fail (503) and
  can make the next attempts fail too.
- **Data disk:** 200G on PVE storage `hdd-lvm` (LVM on the HDD's VG `backup`, next to the PBS LVs;
  PVE only manages its own `vm-*` volumes there), ext4 labelled `photos`, mounted at `/srv/photos`
  (`LABEL=photos /srv/photos ext4 defaults,nofail 0 2`). Downloads go to `/srv/photos/icloud/YYYY/MM/DD`
  (dates in America/Toronto).
- **Zero-fill new space before backing it up:** `hdd-lvm` is thick LVM on a spinning disk, so a new
  (or grown) volume still holds whatever the HDD had there before, and discard does nothing.
  PBS backs up the whole block device, so that old data gets backed up and uploaded to B2
  (the first backup here was ~196 GiB for ~84 GiB of photos). Stop icloudpd, then
  `sudo dd if=/dev/zero of=/srv/photos/zero.fill bs=4M status=progress` (ends with "No space left on
  device"), `sudo sync && sudo rm /srv/photos/zero.fill`, and start icloudpd again. Zeros dedupe away.
  If snapshots with the old data already exist, delete them on `hdd` before the next sync.
- **Sign-in:** the web UI listens on localhost only and has no login. The session lives in the
  `icloudpd_config` volume, so restarts and Watchtower updates don't need a new sign-in. Apple
  expires it about every 2 months; the healthcheck then turns unhealthy (status API reports
  `need_password`/`need_mfa`) and docker-check alerts. Sign in again in the web UI.
- **Browsing:** `sudo tailscale serve --bg --set-path /files /srv/photos/icloud` serves the folder
  read-only at `https://photos.<tailnet>.ts.net/files/` (Safari shows HEIC/MOV).
- **Runs:** every 6 hours (`--watch-with-interval`, counted from the start of the container).
  **Resume** in the web UI starts a run immediately. Downloads are written as `*.part` and renamed
  when complete, and the guest agent freezes the filesystem for the VM backup, so a run overlapping
  the 02:00 backup only means the newest files land in the next night's backup.
- **Sync mode (`--auto-delete`):** a photo deleted in iCloud is also deleted here, permanently, once
  it is missing from two complete runs in a row and still in iCloud's "Recently Deleted"; after that
  only the PBS backups have it. icloudpd tracks its files in `/srv/photos/icloud/.icloudpd-autodelete.json`.
  Photos deleted in iCloud before the first complete run with this option stay until removed by hand.
- **If iCloud's indexing check fails again** (`No index with requested name: CPLContainerRelation…`,
  icloudpd [#1387](https://github.com/icloud-photos-downloader/icloud_photos_downloader/issues/1387),
  on Apple's side), runs stop with "has not finished indexing yet". To keep downloading, replace
  `--auto-delete` with `--ignore-indexing-state`; the two can't be combined.
- **Personal library only** (`PrimarySync`). Not downloaded: shared albums, Shared with You items,
  and shared collections.
- **Failed downloads don't alert.** Expired download links (`410 Gone`) fail single files, and the
  run still ends with "All photos and videos … have been downloaded" and stays healthy. The next run
  retries anything missing; check `docker logs icloudpd-icloudpd-1 | grep ERROR` after big changes.
- **Backups:** the nightly VM backup includes the data disk. Its PBS copy is on the same HDD as the
  data, so B2 (`offsite`) is the only copy off that disk. Nightly backups only read blocks changed
  since the last one (dirty bitmap). A VM or host restart drops the bitmap, so the next backup reads
  the whole 200G disk (~40 min on the HDD) but still stores and uploads only new chunks.
  Discard is off on the data disk (`scsi1`): it frees nothing on thick LVM, and with it on, the
  guest's weekly `fstrim` (Mondays ~00:30) marks all free space dirty so Monday's backup re-reads it.
  The OS disk keeps discard, since trimming returns space to the thin pool.

**Immich** (`immich.yaml`) shows icloudpd's folder as a photo library; icloudpd stays the only
downloader (Immich can't pull from iCloud, and the phones only hold thumbnails).

- `immich.secret`: `DB_PASSWORD` and `POSTGRES_PASSWORD`, same value, `A-Za-z0-9` only
  (`openssl rand -hex 24`).
- **Storage:** `/srv/photos/icloud` is mounted read-only at `/mnt/icloud` and added as an external
  library (Administration → External Libraries, import path `/mnt/icloud`, rescanned daily).
  Deleting in Immich never touches the files. Immich's own files (thumbnails ~2.5G, motion-photo
  clips, DB dumps) are in `/srv/photos/immich` on the HDD; Postgres (`immich_pgdata`) and the
  disposable cache (`immich_cache`, reverse geocoding) are volumes on the NVMe disk.
- **Archive:** old photos that are deliberately not in iCloud (3.8 GB, 2001–2019) live only in
  `/srv/photos/archive` (root-owned, never changes), mounted read-only at `/mnt/archive`
  as a second external library. Its only other copies are the PBS backups (HDD and B2).
- **Dates come from the file's EXIF**, not from Apple Photos: Photos' "Adjust Date and Time" only
  changes its own database, so a camera with an unset clock shows up as 1980 here. Fix the file
  itself (osxphotos `export --exiftool`, re-import, delete the old one). Immich also takes the zone
  from Canon's maker-note `TimeZone` (`+00:00` on an unset camera), so such photos can be a few hours off.
- **Access:** `https://immich.<tailnet>.ts.net`, the Tailscale service `svc:immich`.
- **No machine learning** (no faces or smart search) to fit in RAM; the ML container is left out
  and `IMMICH_CONFIG_MACHINE_LEARNING_ENABLED=false`.
- **Settings that matter** (stored in the database, not in this repo): Job Settings concurrency
  thumbnails 1, metadata 2, video 1 (defaults pushed the 2.5 GB VM into swap during the first scan,
  which then took ~2 h); Video Transcoding policy **Don't transcode** (iPhone videos are HDR HEVC,
  which Immich always transcodes otherwise; Apple devices play the originals).

## Internet-facing (dmz) VMs

Each internet-facing service gets its own VM, cloned from a Debian 13 cloud-init template.

**Template** (Proxmox web UI): enable the *Import* content type on `local`, download
`debian-13-genericcloud-amd64.qcow2` to it, create a VM that imports it as `scsi0`
(VirtIO SCSI single, guest agent on, firewall on the NIC), add a CloudInit drive and
serial console, then boot once to install `qemu-guest-agent` and the SSH user CA
(`/etc/ssh/boran_ca.pub` plus `TrustedUserCAKeys`, no passwords, no root login), set the
time zone, and add Docker's log limit as `/etc/docker/daemon.json` (copy of `common/daemon.json`).
Run `cloud-init clean --logs --machine-id`, delete `/etc/ssh/ssh_host_*`, shut down, clear the
Cloud-Init SSH key and convert to a template.

**Updating the template**: a template can't be booted, so change a full clone and swap it in
under the same ID, so the nightly backup keeps adding to the same `vm/9000` group. On the
Proxmox host:

```sh
qm clone 9000 9001 --name debian13-cloud --full
qm start 9001
until qm agent 9001 ping 2>/dev/null; do sleep 2; done
qm guest exec 9001 -- <command>   # the change, e.g. apt-get, timedatectl
qm guest exec 9001 -- sh -c 'cloud-init clean --logs --machine-id && rm -f /etc/ssh/ssh_host_*'
qm shutdown 9001
qm destroy 9000
qm clone 9001 9000 --name debian13-cloud --full
qm template 9000
qm destroy 9001
```

**Per VM**:

1. Full clone, set memory/disk, static IP in Cloud-Init, start at boot. Keep the ballooning device
   with minimum = memory: no actual ballooning, but Proxmox then shows the guest's real usage.
2. Add swap, `unattended-upgrades`, Docker.
3. Tailscale: `tailscale up --advertise-tags=tag:dmz --accept-dns=false`.
   The tailnet policy gives `tag:dmz` no outbound grants, so it cannot reach any
   tailnet device (including the tailnet DNS resolver, hence `--accept-dns=false`).
   Extra access goes on an additional tag, never on `tag:dmz` itself: the runner also has
   `tag:ci`, the only tag allowed to reach Forgejo's tailnet service (`svc:git`, `tcp:443`).
4. A dedicated Cloudflare tunnel for the VM.
5. Proxmox firewall on the VM: insert the datacenter security group `dmz` and enable the firewall
   (input DROP) before first boot. The group allows DNS to the gateway, drops the rest of the LAN
   (IPv4 and IPv6 ULA/link-local), and allows SSH in from the Proxmox host only; the internet stays open.
6. Backups: the daily job backs up all guests, so a new VM is included automatically. Add it to the
   job's exclude list if it holds nothing worth keeping and can be rebuilt (like the runner).
7. Monitoring: `healthcheck.secret` plus `docker-check@<host>.timer` (see Monitoring above).
8. Disable cloud-init once the VM is set up: `sudo touch /etc/cloud/cloud-init.disabled`.
   Proxmox derives the instance-id from the generated Cloud-Init drive, so a `qemu-server`
   upgrade or a Cloud-Init edit changes it; cloud-init then treats the VM as new and regenerates
   its SSH host keys.
