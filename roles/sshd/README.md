# sshd

Hardens sshd on the fleet with a drop-in file under
`/etc/ssh/sshd_config.d/`: root login off, password and
keyboard-interactive auth off (key-only), and root's `authorized_keys`
removed. Kept separate from the `users` role on purpose: sshd changes can
lock you out, so they stay isolated and validated.

## Usage

```
ansible-playbook -i inventories/production/ playbooks/sshd.yml
```

## Mechanism: drop-in, first-occurrence-wins

Debian's `/etc/ssh/sshd_config` carries
`Include /etc/ssh/sshd_config.d/*.conf` near the top, and sshd takes the
**first** occurrence of each directive. The role renders
`/etc/ssh/sshd_config.d/{{ sshd_dropin_name }}` (default `hardening.conf`),
so its directives cleanly override the main config without touching it.
The template only emits directives whose variable is set.

After rendering, a handler validates with `sshd -t` and only then reloads
ssh via systemd. If the config does not parse the handler fails and the
reload never runs, so a bad drop-in cannot lock you out: the running sshd
keeps the old config until the file is fixed.

## Bootstrap implication (read this)

With `PermitRootLogin no` + `PasswordAuthentication no` a fresh host
**cannot be bootstrapped over SSH**: there is no root or password login to
get a first key in. Run this role only after hosts are bootstrapped (the
`users` role has created the `ansible` account with its key). New hosts
need console access (Proxmox console / cloud-init) or a temporary re-enable
of the two toggles for the bootstrap run.

## UsePAM rationale

`sshd_use_pam: true` is **required**, not a leftover default: the `ansible`
account's password is locked with `!`, and with `UsePAM no` sshd rejects
key auth for locked accounts (that broke web01). Keep it `true` unless you
understand that interaction.

## Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `sshd_permit_root_login` | `"no"` | `PermitRootLogin` value; `"no"` blocks root logins entirely |
| `sshd_password_authentication` | `false` | `PasswordAuthentication`; `false` emits `no` |
| `sshd_kbd_interactive_authentication` | `false` | `KbdInteractiveAuthentication`; `false` emits `no` |
| `sshd_use_pam` | `true` | `UsePAM`; keep `true` (see rationale above) |
| `sshd_remove_root_authorized_keys` | `true` | Remove `/root/.ssh/authorized_keys` (the file only, not `/root/.ssh`) |
| `sshd_dropin_name` | `hardening.conf` | Drop-in filename under `/etc/ssh/sshd_config.d/`; keep the `.conf` extension (the Include glob is `*.conf`) |

## Tested (docker)

### 2027-01-02: drop-in render, sshd -t, authorized_keys removal

End-to-end in a `debian:13` (trixie) docker container with
`openssh-server` installed, connection plugin `community.docker.docker`:

| # | Check | Result |
| --- | --- | --- |
| 1 | Drop-in rendered with `PermitRootLogin no`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `UsePAM yes` | as declared |
| 2 | `sshd -t` on the host (main config + drop-in) | passes |
| 3 | Effective config via `sshd -T`: `permitrootlogin no`, `passwordauthentication no`, `kbdinteractiveauthentication no`, `usepam yes` | as declared |
| 4 | `/root/.ssh/authorized_keys` removed (a dummy key planted beforehand); `/root/.ssh` kept | removed |
| 5 | Rerun (idempotency) | `changed=0` |
| 6 | Lockout guard: an invalid value (`sshd_permit_root_login=bogus`) renders, `sshd -t` fails in the handler, and the systemd reload is skipped | reload never runs |

Plain docker containers do not run systemd, so the handler's systemd reload
fails inside the container (expected); the critical checks are the rendered
drop-in, `sshd -t` passing, and the authorized_keys removal. The handler
stays systemd-based because real hosts run systemd.

Reproducing (from the repo root; the `docker` python library on the
controller is required for the connection plugin):

```
docker build -t sshd-test-img -f - . <<'EOF'
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    openssh-server python3 sudo procps && rm -rf /var/lib/apt/lists/*
EOF

docker run -d --name sshd-test sshd-test-img sleep infinity
sleep 2
# plant a root authorized_keys so the removal is observable
docker exec sshd-test sh -c 'mkdir -p /root/.ssh && echo "ssh-key-test root@plant" > /root/.ssh/authorized_keys'

cat > /tmp/sshd-test-inventory.yml <<'EOF'
all:
  hosts:
    sshd-test:
      ansible_connection: community.docker.docker
      ansible_host: sshd-test
      ansible_user: root
  vars:
    ansible_managed: "Managed by Ansible (sshd test)"
EOF

ansible-playbook -i /tmp/sshd-test-inventory.yml playbooks/sshd.yml
# the systemd reload fails in the container (no systemd); expected.
docker exec sshd-test cat /etc/ssh/sshd_config.d/hardening.conf
docker exec sshd-test sshd -t && echo "sshd -t OK"
docker exec sshd-test ls -la /root/.ssh/
docker rm -f sshd-test
```
