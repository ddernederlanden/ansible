# unsloth

Role that keeps Unsloth Studio on the `ai-agent` host installed, current and
running: it owns the systemd unit, runs the official installer, restarts
studio when the version changed and verifies it is actually answering.

## Why this exists

Unsloth Studio runs as a system-wide systemd service,
`/etc/systemd/system/unsloth-studio.service`, templated by this role
(`templates/unsloth-studio.service.j2`):

```ini
[Unit]
Description=Unsloth Studio
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ai-agent
WorkingDirectory=/home/ai-agent
Environment=HOME=/home/ai-agent
Environment=PATH=/home/ai-agent/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=LANG=C.UTF-8
ExecStart=/home/ai-agent/.local/bin/unsloth studio --enable-tools -H 0.0.0.0
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

The role templates the unit, reloads the daemon when it changes and enables
the service, so it starts at boot and survives logouts and SSH drops without
any manual step.

The official installer (`curl -fsSL https://unsloth.ai/install.sh | sh`)
updates the files under `~/.unsloth` but never touches the running process, so
after an update the old version keeps serving until the service is restarted.
This playbook runs the installer, restarts the service when the version
changed, and verifies studio is actually answering. It also applies the IPv6
workaround that tends to be needed around installer/studio downloads.

### Why it moved off screen

The previous design started studio in a detached `screen -dmS` session from
inside the Ansible/SSH session. That session lives in its own systemd user
scope (`session-N.scope`) with `KillMode=control-group`, so when the SSH
session tears down (logout or disconnect) systemd kills every process in the
scope (studio included), no matter which user owns it. With no lingering
enabled for `ai-agent`, nothing kept studio alive afterwards, yet the play
still reported success because it never checked that studio was really running.
Running under `system.slice/unsloth-studio.service` removes both problems, and
the playbook now verifies the service after starting it.

## What it does

1. **Manage the systemd unit**: template
   `/etc/systemd/system/<unsloth_service>.service`, reload the systemd daemon
   when it changes, and enable the service at boot. Launch args come from
   `unsloth_studio_args`.
2. **Disable IPv6 temporarily** (as root):
   `sysctl -w net.ipv6.conf.all.disable_ipv6=1`. Not persistent; resets on
   reboot. Re-enable manually with
   `sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0` if needed.
3. **Run the installer as `ai-agent`**, non-interactively:
   `UNSLOTH_SKIP_AUTOSTART=1` is passed in the environment, which suppresses
   the final `Start Unsloth Studio now? [Y/n]` prompt. (Ansible runs without a
   TTY, where the installer would answer `n` on its own, but the env var makes
   the intent explicit.) The installer's only hard requirement is `curl` or
   `wget`; optional build tools only produce warnings.
4. **Restart the service if needed**: compares `unsloth --version` before/after
   the install (or on a unit change, or with `-e unsloth_force_restart=true`)
   and restarts the service via the systemd module. When no restart is needed it
   still ensures the service is running (starting it when down), so the play
   always leaves studio running. systemd drops to `User=ai-agent` from the unit
   file, so no `become_user` is involved.
5. **Verify studio is actually up**: polls `http://127.0.0.1:8888/api/health`
   until it answers 200 (up to ~60s). `/api/health` is a liveness probe (bounded
   hardware detection, no model load) so it responds ~10s after uvicorn is up.
   A process that starts and then dies never answers here, so the play fails
   loudly instead of reporting success on a dead studio.

Restarting interrupts anything running inside studio (agents, downloads).

## Usage

```
ansible-playbook -i inventories/production/proxmox.yml playbooks/unsloth.yml
```

The inventory is dynamic (community.proxmox), so the play targets the host by
name: `hosts: "{{ unsloth_target_host | default('ai-agent') }}"`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `unsloth_target_host` | `ai-agent` | Inventory hostname to run against. Override with `-e` if the VM is named differently. |
| `unsloth_force_restart` | `false` | Restart studio even when the version did not change. |
| `unsloth_user` | `ai-agent` | User that owns the unsloth install. |
| `unsloth_service` | `unsloth-studio` | systemd unit name; the role templates `/etc/systemd/system/<name>.service` and enables it. |
| `unsloth_studio_args` | `--enable-tools -H 0.0.0.0` | Launch args for `unsloth studio`, rendered into the unit's ExecStart. |
| `unsloth_installer_url` | `https://unsloth.ai/install.sh` | Installer script URL; overridable (e.g. for testing against a stub). |

Examples:

```
# force a restart (e.g. config change, no new version)
ansible-playbook -i inventories/production/proxmox.yml playbooks/unsloth.yml -e unsloth_force_restart=true

# host has a different inventory name
ansible-playbook -i inventories/production/proxmox.yml playbooks/unsloth.yml -e unsloth_target_host=ai-agent-01
```

The installer can take several minutes (it re-syncs the uv-managed venv); the
run is synchronous, so just let it finish.

## Verification

The playbook verifies studio itself (final task "Wait until Unsloth Studio
answers on :8888"). To check by hand after a run:

```
systemctl status unsloth-studio           # active (running), in system.slice
curl -s http://127.0.0.1:8888/api/health  # {"status":"healthy",...}
curl -s http://<host>:8888                # studio web UI
journalctl -u unsloth-studio -n 50        # recent studio logs
```

## Troubleshooting

### `chmod: invalid mode: 'A+user:ai-agent:rx:allow'` on become_user tasks

Symptom: the playbook dies at the first `become_user` task (e.g. "Read
installed unsloth version") with:

```
Failed to set permissions on the temporary files Ansible needs to create
when becoming an unprivileged user (rc: 1, err: chmod: invalid mode:
'A+user:ai-agent:rx:allow' ...)
```

Cause: ansible-core makes the module temp files readable for the become user
via this fallback chain: `setfacl` (needs the `acl` package on the target) ->
`chown` (needs a root connection user) -> `chmod` with Apple/NFS ACL syntax,
which GNU `chmod` rejects. With an unprivileged connection user (e.g.
`debian`) and no `acl` package installed, every step after setfacl fails.
See ansible/ansible#85503 and #74830.

Fix: the playbook now installs the `acl` package itself (first two tasks,
before any `become_user` task). If you run into this with an older checkout,
run `sudo apt-get install -y acl` on the target once.

Note: the docker test below connected as root, where the `chown` fallback
succeeds and the bug never triggers, which is why it went unnoticed until
the first real run from Semaphore with the `debian` connection user.

### `Failed to restart unsloth-studio.service: Unit unsloth-studio.service not found`

Historical: this happened when the unit was maintained by hand. The role now
templates and enables the unit itself, so a fresh host needs no manual step.
If you renamed the unit, override `unsloth_service` to match.

## Tested

### 2026-12-11: systemd migration (real host)

Validated the new restart/verify tasks against the real `ai-agent` host:

- `ansible-playbook --syntax-check` passes.
- `systemctl is-active unsloth-studio` -> `active`; with the service active and
  no version change the restart task is correctly **skipped** (a healthy studio
  is never interrupted).
- The health check passes when studio answers `/api/health` (200) and **fails
  the play** (exit 2) against a dead endpoint, the regression behind the
  original "green play, dead studio" incident.
- Studio runs in `system.slice/unsloth-studio.service`, not a session scope, so
  it survives SSH/session teardown.

`systemctl restart` and `become: true` need root; they run on the real Semaphore
execution (the only connection user with sudo).

### 2026-12-09: docker end-to-end (pre-migration, screen-based)

2026-12-09, end-to-end against a `debian:trixie` docker container
(connection plugin `community.docker.docker`, host pattern `ai-agent`,
`ai-agent` user with sudo; `--privileged` so `/proc/sys` is writable as on a
real host):

| # | Scenario | Result |
| --- | --- | --- |
| 1 | First run, nothing installed yet | installer ran fully non-interactive; it exits 1 in the container only because the CUDA llama.cpp prebuild cannot run without NVIDIA driver libs (container artifact; the real host has them). Playbook aborted at the installer task without touching any session, which is the correct behavior on a failed update. |
| 2 | Re-run after installing cmake/git/build-essential (installer exits 0, source-builds llama.cpp) | IPv6 already disabled -> task skipped; version unchanged; no session -> one started; studio healthy on :8888 |
| 3 | Re-run with session running, version unchanged | nothing restarted (studio PID identical); stop/wait/start all skipped |
| 4 | `-e unsloth_force_restart=true` | old session stopped, new one started (new PID), studio healthy |
| 5 | Session killed manually, then re-run | playbook starts a fresh session (new PID), studio healthy |
| 6 | Simulated update (shim reports a fake old version, real installer restores it) | version diff detected -> old session stopped, new one started (new PID), studio healthy |

Also verified:

- `UNSLOTH_SKIP_AUTOSTART=1` plus no TTY: the installer never prompts; the
  `Start Unsloth Studio now? [Y/n]` section is skipped entirely.
- Task-level `environment:` reaches the installer through `become_user` (sudo).
- The started session runs the exact crontab command plus an explicit `HOME`
  export, and registers in `/run/screen/S-ai-agent`.

Reproducing (from the repo root; this predates the systemd migration, and
running the current playbook requires the unit file from "Why this exists"
above):

```
docker run -d --name ai-agent --privileged debian:trixie sleep infinity
docker exec ai-agent apt-get update -qq
docker exec ai-agent apt-get install -y -qq python3 sudo screen curl procps iproute2 \
  cmake git build-essential libcurl4-openssl-dev
docker exec ai-agent useradd -m -s /bin/bash ai-agent

cat > /tmp/unsloth-test-inventory.yml <<'EOF'
all:
  hosts:
    ai-agent:
      ansible_connection: community.docker.docker
      ansible_host: ai-agent
      ansible_user: root
EOF

ansible-playbook -i /tmp/unsloth-test-inventory.yml playbooks/unsloth.yml

docker rm -f ai-agent
```

Container caveats (not relevant to the real host): `--privileged` is only
needed so the runtime `sysctl -w` can write (`/proc/sys` is mounted read-only
in normal containers), and without the build tools the installer's CUDA
llama.cpp prebuild fails inside the container, forcing a source build.
