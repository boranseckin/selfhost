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
- [cloudflared](https://github.com/cloudflare/cloudflared)
- [watchtower](https://github.com/containrrr/watchtower)
- [dozzle](https://github.com/amir20/dozzle)

## Hosts

Everything runs as VMs on a single Proxmox node.

| Host | Folder | Exposure | Runs |
|---|---|---|---|
| `mossy` | `mossy/` | Tailscale only (docktail services); no internet exposure | everything not listed below |
| `copyparty` | `copyparty/` | Internet, via its own Cloudflare tunnel | copyparty, cloudflared, watchtower |
| `runner` | `runner/` | None (outbound only); reaches Forgejo over the tailnet at `git.<tailnet>.ts.net` (`tag:ci`) | forgejo-runner (Docker-in-Docker), watchtower |
| `aiostreams` | `aiostreams/` | Internet (addon paths only) via its own Cloudflare tunnel; dashboard on the tailnet via `tailscale serve` | aiostreams, cloudflared, watchtower |
| `forgejo` | `forgejo/` | Internet (`git.boranseckin.com`) via its own Cloudflare tunnel; tailnet service `svc:git` (HTTPS and git SSH) via `tailscale serve --service` | forgejo, postgres, cloudflared, watchtower |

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

`mossy/backup.sh` pings its own check with start, exit status and the log tail (see Backups
below), and so does pve's B2 upload (`pve/rclone-b2-backup.service`). Ping URLs live in each
host's `healthcheck.secret` (`HC_CONTAINERS_URL=…`, plus `HC_BACKUP_URL=…` on mossy and
`HC_B2_URL=…` in `/root/healthcheck.secret` on pve).
Proxmox emails warnings and errors only (its `warn-matcher`).

### Backups

Two layers, each kept briefly on the host and longer in Backblaze B2:

| What | When | On the host | Offsite (B2) |
|---|---|---|---|
| Whole VMs (Proxmox backup job → `local`) | daily 02:00; all guests except 103 (runner) and 9000 (template) | last 2 per VM (`keep-last=2`) | `mossy-backups/proxmox`, uploaded by `pve/rclone-b2-backup.timer` at 04:00 |
| mossy Docker volumes and Postgres dumps (`mossy/backup.sh`) | daily 01:00 (`docker-volume-backup.timer`) | `/root/backups/docker-volumes`, today and yesterday | `mossy-volumes/<date>`, uploaded by the script |

The VM job runs after `backup.sh` so it never snapshots mossy mid-backup.

- **Uploads only add, B2 expires.** Both uploads are `rclone copy` (never `sync`), so neither host
  deletes anything in B2. Each bucket has one lifecycle rule: hide a file 14 days after upload,
  delete it 7 days after hiding.
- **Upload keys can't delete.** Each host's key is limited to its bucket with
  `listBuckets,listFiles,readFiles,writeFiles`.
- **Where the keys live.** pve: remote `b2:` in `/root/.config/rclone/rclone.conf`. The upload
  units are kept in `pve/` (pve doesn't clone this repo; they are plain copies of the files in
  `/etc/systemd/system/` there, so update both together). The backup job itself is configured in
  the Proxmox web UI (Datacenter → Backup). mossy: `b2.secret` (`RCLONE_CONFIG_B2_TYPE=b2`, `RCLONE_CONFIG_B2_ACCOUNT=<key id>`,
  `RCLONE_CONFIG_B2_KEY=<secret>`), sourced by `backup.sh`.

Restore:

```bash
# VM, from the host (or VM → Backup → Restore in the web UI)
qmrestore /var/lib/vz/dump/<file>.vma.zst <vmid>
# VM, from B2 (on pve), then restore as above
rclone copy b2:mossy-backups/proxmox/<file>.vma.zst /var/lib/vz/dump/

# Docker volume and database (on mossy)
rclone copy b2:mossy-volumes/<date> ./restore/
docker run --rm -v <volume>:/data -v "$PWD/restore:/backup" alpine tar xzf /backup/<volume>.tar.gz -C /data
gunzip -c restore/paperless-db.sql.gz | docker exec -i paperless-db-1 psql -U <user> <db>
```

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

- **Web UI is tailnet-only.** It is reached through `tailscale serve` on pve
  (`https://pve.<tailnet>.ts.net` → `localhost:8006`), so 8006, 3128 and 5900–5999 are closed to the
  LAN. If Tailscale is down: `ssh -L 8006:localhost:8006 root@192.168.0.100`.
- **The `local_network` alias is set to `192.168.0.100/32`.** Proxmox always adds `local_network` to
  the `management` ipset (8006, 22, 3128, VNC), and by default that is the detected LAN. A custom
  `management` ipset does *not* replace it; overriding the alias does.
- `rpcbind` is masked on pve (no NFS).
- Wake-on-LAN (`eno1`, `Wake-on: g`) is handled by the NIC while pve is off, so it isn't affected
  by the firewall.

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
  Stremio addon paths (which carry the per-user uuid and key) to `http://aiostreams:3000`:
  `.*manifest\.json$` and `/(stream|catalog|subtitles)/`; everything else returns 404.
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

## Internet-facing (dmz) VMs

Each internet-facing service gets its own VM, cloned from a Debian 13 cloud-init template.

**Template** (Proxmox web UI): enable the *Import* content type on `local`, download
`debian-13-genericcloud-amd64.qcow2` to it, create a VM that imports it as `scsi0`
(VirtIO SCSI single, guest agent on, firewall on the NIC), add a CloudInit drive and
serial console, then boot once to install `qemu-guest-agent` and the SSH user CA
(`/etc/ssh/boran_ca.pub` plus `TrustedUserCAKeys`, no passwords, no root login), and set the
time zone. Run `cloud-init clean --logs --machine-id`, delete `/etc/ssh/ssh_host_*`, shut down,
clear the Cloud-Init SSH key and convert to a template.

**Updating the template**: a template can't be booted, so change a full clone and swap it in
under the same ID (9000 stays excluded from backups). On the Proxmox host:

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
