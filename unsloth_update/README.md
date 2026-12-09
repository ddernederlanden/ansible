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

## Tested

2026-12-09: end-to-end in a `debian:trixie` docker container (connection
plugin `community.docker.docker`, host pattern `ai-agent`):

- first run: installer completed fully non-interactive (no prompts), IPv6
  disabled, screen session started with the crontab command
- second run: version unchanged -> studio left running (no restart)
- `-e unsloth_force_restart=true`: old session killed, new one started
- no session present: playbook starts one
