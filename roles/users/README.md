# users

Reconciles declared users on all hosts: accounts, SSH keys, groups, shell,
and sudo. The desired state lives in the inventory; the role never assumes
any user exists and never touches users it does not declare.

## Usage

```
ansible-playbook -i inventories/production/proxmox.yml playbooks/users.yml
```

## Desired state

- `users_accounts_base` (`group_vars/all.yml`): base list for every host.
- `users_accounts` (`group_vars/<group>.yml`, `host_vars/<host>.yml`):
  adds or replaces base entries with the same name (keyed by name).
- Existing users not declared are untouched (no surprise deletions).

Entry schema:

```yaml
- name: david                    # required; also the sudoers.d filename
  ssh_keys:                      # optional; omit to leave authorized_keys alone;
    - "ssh-rsa AAAA... user@host"  # a single key string or a list of keys is fine
  groups: [docker]               # optional; generic supplementary groups (sudo uses the toggle below)
  sudo: true                     # optional; true = sudo group (password sudo);
                                 #   nopasswd = NOPASSWD drop-in; false/omitted = none
  login_passwd: true             # optional; human flow: empty on create, set own password
                                 #   at first login; false/omitted locks the password
  ssh_from: 10.26.8.20           # optional; from="..." restriction on every key
  shell: /bin/bash               # optional; default users_shell_default
  home: /home/david              # optional; default /home/<name>
  comment: David                 # optional; GECOS field
  uid: 2001                      # optional; pinned uid, inside the pinned
                                 #   range (defaults 2000-2999)
  gid: 2001                      # optional; pinned primary group gid, same
                                 #   range; the group is created with this gid
  group: staff                   # optional; primary group name (default:
                                 #   the login group useradd creates, gid = uid)
  state: present                 # present | absent (default present)
```

Key files: reference them with
`lookup('ansible.builtin.file', playbook_dir + '/../public_keys/<file>.pub')`
because lookups resolve relative to the playbook directory (`playbooks/`),
not the repo root.

## Pinned uid/gid

Declared users can pin their uid and primary group gid so the same account
gets the same IDs on every machine (one identity for `david` everywhere,
useful for backups, file sharing, and audits):

- `uid` / `gid`: optional per entry. `gid` implies a primary group named
  after the user unless `group` names one; the role ensures the group exists
  with the pinned gid before creating or updating the user.
- Range: pinned IDs must stay inside `users_pinned_uid_min..users_pinned_uid_max`
  (default 2000-2999) and the matching gid range. The block sits above the
  point where regular accounts are auto-assigned (Debian takes the first
  free ID from 1000 upward), so auto-assignment only reaches it after
  ~1000 auto-created accounts. A declaration outside the range fails the
  run before any change.
- Migration caveat: re-pinning an account that already exists changes its ID
  but does not rewrite file ownership. Prefer declaring the pin before the
  account exists (fresh VM); otherwise delete and recreate, or chown the
  files left under the old ID by hand.

## Sudo: one toggle, two modes

- `sudo: nopasswd`: `/etc/sudoers.d/<name>` NOPASSWD drop-in (visudo-validated,
  mode 0440). Needed for the automation user (Semaphore cannot enter a
  password); use sparingly for humans.
- `sudo: true`: sudo group membership; sudo asks for the user's own password.
  Safer default for humans; combine with `login_passwd` below so they can set
  that password themselves.
- `sudo: false` / omitted: no sudo.

`groups: [sudo]` still works as a low-level escape hatch (it grants the same
membership), but prefer the `sudo` toggle — `groups` is for everything else
(docker, audio, …). There is no guard here on purpose: pairing password-based
sudo with an account that has no password mechanism just yields a sudo that
user cannot use until they have a password — a declaration bug to fix, not a
safety failure worth blocking a run over.

## Human users: self-service password (`login_passwd`)

Automation must not handle passwords, and a locked account cannot set its own
password (`passwd` demands the old one). Flagged users therefore get an
**empty password field** (state NP, not locked) plus `update_password:
on_create`, so reruns never reset a password the user has set. Both are
applied automatically for flagged users (an entry may still override them
with an explicit `password` / `update_password`).

- Login hook (`/etc/profile.d/users-login-passwd-<name>.sh`): while the state
  is L/NP, an interactive login prints a hint and runs plain `passwd` as the
  user. The hook is scoped to the declaring user (`id -un` guard inside the
  script), so other users — e.g. the `ansible` automation user — are never
  prompted by it. With an empty hash PAM asks for no current password, so the user sets
  their own password (state NP → P) and automation never sees it. Silent
  once set. Only interactive login shells trigger it; non-interactive shells
  (ansible) do not read profile.d.
- No sudoers rule: sudo comes only from the `sudo: true` toggle (sudo group),
  so it requires the password the user set. There is no NOPASSWD bypass: a
  stolen SSH key alone does not yield root (key login with an empty hash
  works, but sudo needs the password).
- sshd: keep `PermitEmptyPasswords no` (the default), which blocks empty-
  password SSH login. Verified in docker: key login works with an empty hash;
  empty or arbitrary passwords are denied; the correct password works after
  setup. The empty-hash window is console-only (pam), never SSH.
- Toggle semantics: `login_passwd: true` provisions the flow **at create
  time only** (`update_password: on_create`), so routine reruns never reset a
  password the user has set. `login_passwd: false` / omitted **locks** the
  password (`password_lock: true`, i.e. `usermod -L`): key login keeps
  working, password/console login and sudo stop. Re-enabling (`false` →
  `true`) brings the account back to the **never-set** state (empty hash,
  NP): the role clears a locked password rather than restoring the old one,
  so the hook fires and the user can set a fresh password as if it was never
  set. The clear only happens while the password is locked, so a password a
  user has already chosen is never wiped by a routine run.
- Console: once the password is set (state P), the user can also log in on
  the physical/VM console (pam_unix), not just via SSH. SSH *password*
  logins additionally need sshd `PasswordAuthentication yes` (Debian
  default); this role does not change sshd config.

Flow: first login with the SSH key → hook prompts → user sets their own
password → sudo group works with that password.

## Source IP restriction

`ssh_from` (optional, per user) prefixes every rendered key with
`from="<value>"`, so sshd only accepts that key from the given source(s): a
single IP, a CIDR, or a comma-separated list (`from="10.0.0.0/8,192.168.1.5"`).
The restriction lives in the desired state (the role owns the whole file),
so it survives re-runs; sshd enforces it at auth time. If the source IP
changes, update `ssh_from` in the inventory.

## Key rotation

The role renders each user's entire `authorized_keys` from `ssh_keys`
(whole file, mode 0600). Rotation = swap the key in the list; the next run
removes the old key. Removing a key from the list removes it from the host.
Keys added manually on the host are overwritten on the next run (desired
state wins).

## Deletion

- Deletion is explicit per user (`state: absent`), never implied by removal
  from the list.
- `state: absent` removes the user, the home directory (default
  `users_remove_home_on_delete: true`), and the sudoers drop-in.

Removing a user, step by step:

1. Set `state: absent` on their entry (the other fields are ignored for
   absent users).
2. Run the playbook: user, home, and sudoers drop-in are removed.
3. Remove the entry from the inventory (cleanup; leaving an `absent` entry
   is harmless but pointless).

Safety property: removing the entry first does nothing (the role never
touches undeclared users), so deletion always goes through `state: absent`
first.

Offboarding option: disable first (`shell: /usr/sbin/nologin`, empty
`ssh_keys`), run, then delete with `state: absent` when confident.

## Safety

Protected users: `root`, the current connection user (`ansible_user`), plus
anything in `users_protected`. Any declared entry that would remove a
protected user or wipe its keys fails the run loudly (assert runs before
any change).

## Automation user

`group_vars/all.yml` declares the `ansible` user with the Semaphore
controller key (`public_keys/id_semaphore.pub`) and a NOPASSWD sudo drop-in.
Migration off root/debian: run the playbook once with the current
credentials, then switch `ansible_user` in `group_vars/all.yml` to
`ansible`. The old root/debian SSH access is not touched by this role.

## Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `users_accounts_base` | `[]` | Base user list (group_vars/all.yml) |
| `users_accounts` | `[]` | Scoped user list (group/host vars) |
| `users_protected` | `[]` | Extra never-remove users |
| `users_home_base` | `/home` | Home base for users without `home` |
| `users_shell_default` | `/bin/bash` | Default shell |
| `users_remove_home_on_delete` | `true` | `state: absent` also removes the home |
| `users_pinned_uid_min` | `2000` | Lowest allowed pinned uid |
| `users_pinned_uid_max` | `2999` | Highest allowed pinned uid |
| `users_pinned_gid_min` | `2000` | Lowest allowed pinned gid |
| `users_pinned_gid_max` | `2999` | Highest allowed pinned gid |
