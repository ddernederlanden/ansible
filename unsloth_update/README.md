# unsloth_update

Playbook that updates Unsloth Studio on the `ai-agent` host and makes the new
version active without a reboot.

## Why this exists

Unsloth Studio is started at boot from the `ai-agent` user's crontab:

```
@reboot /usr/bin/screen -dmS unsloth /bin/bash -c 'export PATH="/home/ai-agent/.local/bin:$PATH"; /home/ai-agent/.local/bin/unsloth studio --enable-tools -H 0.0.0.0 > /home/ai-agent/unsloth.log 2>&1'
```

The official installer (`curl -fsSL https://unsloth.ai/install.sh | sh`)
updates the files under `~/.unsloth` but never touches the running process, so
after an update the old version keeps serving until either:

- the host reboots (crontab `@reboot` starts the new one), or
- the existing screen session is killed and a new one is started.

This playbook does the second option, plus the IPv6 workaround that tends to
be needed around installer/studio downloads.

## What it does

1. **Disable IPv6 temporarily** (as root):
   `sysctl -w net.ipv6.conf.all.disable_ipv6=1`. Not persistent; resets on
   reboot. Re-enable manually with
   `sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0` if needed.
2. **Run the installer as `ai-agent`**, non-interactively:
   `UNSLOTH_SKIP_AUTOSTART=1` is passed in the environment, which suppresses
   the final `Start Unsloth Studio now? [Y/n]` prompt. (Ansible runs without a
   TTY, where the installer would answer `n` on its own, but the env var makes
   the intent explicit.) The installer's only hard requirement is `curl` or
   `wget`; optional build tools only produce warnings.
3. **Restart studio if the version changed**: compares `unsloth --version`
   before/after the install. On a difference (or with
   `-e unsloth_force_restart=true`) it kills the `unsloth` screen session,
   waits for it to exit, and starts a fresh detached session running the exact
   same command as the crontab entry (with an explicit `HOME` export so the
   process environment is identical regardless of how `become` sets it up).
   If no session is running at all, it starts one.

Restarting interrupts anything running inside studio (agents, downloads).

## Usage

```
ansible-playbook -i inventory/homelab.proxmox.yaml unsloth_update/main.yml
```

The inventory is dynamic (community.proxmox), so the play targets the host by
name: `hosts: "{{ unsloth_target_host | default('ai-agent') }}"`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `unsloth_target_host` | `ai-agent` | Inventory hostname to run against. Override with `-e` if the VM is named differently. |
| `unsloth_force_restart` | `false` | Restart studio even when the version did not change. |
| `unsloth_user` | `ai-agent` | User that owns the unsloth install. |
| `unsloth_studio_args` | `--enable-tools -H 0.0.0.0` | Studio launch args; keep in sync with the crontab entry. |

Examples:

```
# force a restart (e.g. config change, no new version)
ansible-playbook -i inventory/homelab.proxmox.yaml unsloth_update/main.yml -e unsloth_force_restart=true

# host has a different inventory name
ansible-playbook -i inventory/homelab.proxmox.yaml unsloth_update/main.yml -e unsloth_target_host=ai-agent-01
```

The installer can take several minutes (it re-syncs the uv-managed venv); the
run is synchronous, so just let it finish.

## Verification

After a run:

```
screen -ls                       # should show a (Detached) "unsloth" session
tail -f /home/ai-agent/unsloth.log
curl -s http://<host>:8888       # studio web UI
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
succeeds and the bug never triggers — which is why it went unnoticed until
the first real run from Semaphore with the `debian` connection user.

## Tested

2026-12-09, end-to-end against a `debian:trixie` docker container
(connection plugin `community.docker.docker`, host pattern `ai-agent`,
`ai-agent` user with sudo; `--privileged` so `/proc/sys` is writable as on a
real host):

| # | Scenario | Result |
| --- | --- | --- |
| 1 | First run, nothing installed yet | installer ran fully non-interactive; it exits 1 in the container only because the CUDA llama.cpp prebuild cannot run without NVIDIA driver libs (container artifact — the real host has them). Playbook aborted at the installer task without touching any session, which is the correct behavior on a failed update. |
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

Reproducing (from the repo root):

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

ansible-playbook -i /tmp/unsloth-test-inventory.yml unsloth_update/main.yml

docker rm -f ai-agent
```

Container caveats (not relevant to the real host): `--privileged` is only
needed so the runtime `sysctl -w` can write (`/proc/sys` is mounted read-only
in normal containers), and without the build tools the installer's CUDA
llama.cpp prebuild fails inside the container, forcing a source build.
