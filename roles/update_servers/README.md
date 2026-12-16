# update_servers

Playbook that applies OS package updates across the fleet, reboots when needed,
and — as of the `feat/apt-cleanup` change — cleans up after the upgrade so the
root filesystem does not slowly fill up.

## What it does

For every host in the inventory:

1. **Debian / Ubuntu**: `apt upgrade=dist` (with `update_cache`), then
   **`apt autoremove`** and **`apt clean`** (see below).
2. **RHEL family** (CentOS/RHEL/AlmaLinux/CloudLinux/Rocky):
   `dnf name=* state=latest`.
3. **Debian / Ubuntu reboot**: checks `/var/run/reboot-required` and reboots if
   it exists. Hosts listed in `update_servers_no_reboot_hosts` (currently only `oss01`) get the
   reboot *scheduled* (`shutdown -r +30`) instead, so a host that runs this
   playbook on a schedule is not interrupted mid-run.

## Why `apt autoremove` + `apt clean` were added

`apt upgrade=dist` installs new packages but leaves behind:

- **orphaned dependencies** — packages that were auto-installed to satisfy a
  dependency of something that was later removed or upgraded; they are never
  dropped automatically, and
- **old kernels** — every kernel upgrade keeps the previous one around.

On `filesrv` these had silently filled `/` (Zabbix was firing
`/: Disk space is critically low`). Running `apt autoremove` (drops orphans and
old kernels, but keeps the running and the newest kernel) and `apt clean`
(flushes the downloaded `.deb` cache in `/var/cache/apt/archives`) right after
the upgrade keeps that from happening again.

Notes:

- Both new tasks are gated to Debian/Ubuntu. There is no dnf equivalent here
  yet — the RHEL path still only runs `dnf ... state=latest`. If RHEL hosts need
  it, add `dnf clean all` / `dnf autoremove` later.
- `autoremove` is **idempotent**: it reports `ok` (not `changed`) once there is
  nothing left to remove.
- `apt clean` reports `changed` on *every* run even when the cache is already
  empty (apt-module behaviour). That is harmless — flushing an empty cache is a
  no-op — but expect a persistent `changed=1` from this task; it does not mean
  something was actually removed.
- On Debian trixie and newer `APT::Keep-Downloaded-Packages` defaults to `0`, so
  the `.deb` cache is already flushed after installs; `clean` mainly helps on
  older Debian/Ubuntu where the cache persists.

## Usage

```
ansible-playbook -i inventories/production/proxmox.yaml playbooks/update_servers.yml
```

`update_servers_no_reboot_hosts` is a role default in
`roles/update_servers/defaults/main.yml`; add a host there if it must not be
rebooted mid-run (its reboot is scheduled +30 min instead).

## Tested

### 2026-12-14 — docker end-to-end

Run against a `debian:trixie` docker container (connection plugin
`community.docker.docker`, host `apt-test`). The container was prepared with the
ansible prerequisites and brought up to date (so the playbook's `upgrade=dist`
is a no-op), then given real work for the two new tasks: orphaned packages
(`tcpdump` installed and then removed, leaving `libpcap0.8t64` + `libdbus-1-3`
orphaned) and a non-empty `.deb` cache (populated with `apt-get -d install`,
because trixie auto-cleans the cache otherwise).

| Task | Run 1 | Run 2 (idempotency) |
| --- | --- | --- |
| Upgrade all apt packages | ok (already current) | ok |
| Remove unneeded packages and obsolete kernels (apt autoremove) | **changed** — removed the 2 orphans | **ok** — nothing left to remove |
| Clear the apt package cache (apt clean) | **changed** — emptied the cache | changed (reports changed even when empty; harmless) |
| Upgrade all dnf packages on RHEL | skipped (not RHEL) | skipped |
| Check if a reboot is needed for Debian and Ubuntu boxes | ok | ok |
| Reboot the Debian or Ubuntu server | **skipped** (no `/var/run/reboot-required`) | skipped |
| Schedule a reboot for the excluded host | skipped (host not in `no_reboot_hosts`) | skipped |

Verified inside the container after run 1:

- `libpcap0.8t64` and `libdbus-1-3` are gone (`dpkg -l` shows neither) —
  autoremove did its job.
- `/var/cache/apt/archives` holds 0 `.deb` files — clean did its job.
- `PLAY RECAP`: run 1 `ok=5 changed=2 failed=0 skipped=3`; run 2
  `ok=5 changed=1 failed=0 skipped=3` — the only remaining `changed` is the
  apt-clean quirk noted above, and autoremove correctly dropped to `ok`.

Reproducing (from the repo root):

```
docker run -d --name apt-test debian:trixie sleep infinity
docker exec apt-test apt-get update -qq
docker exec apt-test apt-get install -y -qq python3 sudo python3-apt ca-certificates
docker exec apt-test apt-get dist-upgrade -y -qq
# give the new tasks something to do: orphans + a non-empty .deb cache
docker exec apt-test apt-get install -y -qq --no-install-recommends tcpdump
docker exec apt-test apt-get remove -y -qq --purge tcpdump
docker exec apt-test apt-get -d -y install --no-install-recommends hello nano

cat > /tmp/apt-test-inventory.yml <<'EOF'
all:
  hosts:
    apt-test:
      ansible_connection: community.docker.docker
      ansible_host: apt-test
      ansible_user: root
EOF

ansible-playbook -i /tmp/apt-test-inventory.yml playbooks/update_servers.yml
# re-run to confirm autoremove is idempotent (ok, not changed)
ansible-playbook -i /tmp/apt-test-inventory.yml playbooks/update_servers.yml

# inspect: orphans gone + cache emptied
docker exec apt-test bash -c 'dpkg -l | grep -iE "libpcap|libdbus" || echo "orphans gone"; ls /var/cache/apt/archives/*.deb 2>/dev/null | wc -l'

docker rm -f apt-test
```

Container caveats: `Keep-Downloaded-Packages` defaults to `0` on trixie, so the
cache is filled with `apt-get -d install` (download-only) to give `clean`
something to do — on older targets the cache fills naturally during installs.
No systemd and no `--privileged` are needed; the cleanup tasks only use apt.