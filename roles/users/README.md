# users

Reconciles declared users on all hosts: accounts, SSH keys, groups, shell,
and sudo. The desired state lives in the inventory; the role never assumes
any user exists and never touches users it does not declare.

## Usage

```
ansible-playbook -i inventories/production/ playbooks/users.yml
```

## Desired state

- `users_accounts_base` (`group_vars/all.yml`): base list for every host.
- `users_accounts` (`group_vars/<group>.yml`, `host_vars/<host>.yml`):
  scoped list; an entry with the same name deep-merges over the base entry
  (see Deep merge below).
- Existing users not declared are untouched (no surprise deletions).

Entry schema:

```yaml
- name: david                    # required; also the sudoers.d filename
  ssh_keys:                      # optional; omit to leave authorized_keys alone;
    - "ssh-rsa AAAA... user@host"  # a single key string or a list of keys is fine
  groups: [docker]               # optional; supplementary groups; the role owns the
                                 #   full list (see Group ownership below)
  sudo: true                     # optional; true = sudo group (password sudo);
                                 #   nopasswd = NOPASSWD drop-in; false/omitted = none
  login_passwd: true             # optional; human flow: empty on create, set own password
                                 #   at first login; false/omitted locks the password
  password_from:                 # optional; {item, field}: fetch the password from
    item: users-david            #   1Password Connect and reconcile it every run
    field: password              #   (no_log); use instead of login_passwd for
                                 #   centrally managed passwords
  ssh_from: 10.26.8.20           # optional; from="..." restriction on every key
  shell: /bin/bash               # optional; default users_shell_default
  login: true                    # optional; false = account present but no
                                 #   shell access (shell pinned to
                                 #   users_shell_nologin); wins over shell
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

## Deep merge

Users are defined once and merged by name. A scoped `users_accounts` entry
with the same name as a `users_accounts_base` entry deep-merges over it: the
scoped entry's keys win, the base entry's other keys are kept. Lists (e.g.
`ssh_keys`, `groups`) are replaced whole, not concatenated, matching how the
role owns those lists.

Shared settings stay in one place; a host overrides only what differs:

```yaml
# group_vars/all.yml: define once; uid/gid pinned in one place
users_accounts_base:
  - name: deploy
    uid: 2010
    gid: 2010
    ssh_keys: "{{ lookup('ansible.builtin.file', playbook_dir + '/../public_keys/id_deploy.pub') }}"
    sudo: true
    state: present

# host_vars/somehost.yml: override just what differs on this host
users_accounts:
  - name: deploy
    uid: 2011
```

Per-host presence follows from the same mechanism:
- A base user is present everywhere; give it `state: absent` in a host's
  `users_accounts` to leave it out there (the other fields still come from
  the base entry).
- The reverse opts a user in: declare it `state: absent` in the base and flip
  it to `state: present` on the hosts that need it. That is how `ai-agent`
  (the ruby service account) is declared once and enabled on franky only.
- A user that is not in the base is present only where it is declared, in a
  group's or a host's `users_accounts`.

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
  but the user module does not rewrite file ownership. Prefer declaring the
  pin before the account exists (fresh VM); otherwise the role re-owns the
  home directory on the next run (`users_chown_home`, recursive, only when
  the ownership actually differs).

## Sudo: one toggle, two modes

- `sudo: nopasswd`: `/etc/sudoers.d/<name>` NOPASSWD drop-in (visudo-validated,
  mode 0440). Needed for the automation user (Semaphore cannot enter a
  password); use sparingly for humans.
- `sudo: true`: sudo group membership; sudo asks for the user's own password.
  Safer default for humans; combine with `login_passwd` below so they can set
  that password themselves.
- `sudo: false` / omitted: no sudo.

The toggle fully owns sudo access, including the group membership: `sudo: true`
adds the user to the `sudo` group; every other mode makes sure the user is
not in it (a membership left over from an earlier `sudo: true` run or a
manual `gpasswd` is removed again, because the role hands the user module
the full managed group list; see Group ownership below). `sudo: nopasswd`
also does not keep a membership: the drop-in grants sudo on its own.

There is no guard here on purpose: pairing password-based
sudo with an account that has no password mechanism just yields a sudo that
user cannot use until they have a password — a declaration bug to fix, not a
safety failure worth blocking a run over.

## Group ownership

For declared users the role owns the entire supplementary group list: it
hands the user module `entry.groups` plus `sudo` when the toggle grants it,
and the module replaces the list (`append` is not set). Consequences:

- Groups added by hand on the host (or left over from an earlier
  declaration) are removed on the next run. Declare what a user needs in
  `groups`; the role makes the host match.
- Flipping a toggle reconciles membership in one step: `sudo: false` drops
  the sudo membership together with any other undeclared group.
- An entry without `groups` and without `sudo: true` gets an empty list:
  every supplementary group is removed (the primary group never is).
- The primary group is managed by `uid`/`gid`/`group`, never by this list.
- A declared group that does not exist fails the run (the user module
  validates), so typos are caught before any change.

`groups: [sudo]` works as a low-level way to keep the membership (it is
part of the managed list), but prefer the `sudo` toggle: it documents intent
and pairs with the password flow.

## Shell access (`login`)

`login: false` keeps the account but denies shell access: the role pins the
shell to `users_shell_nologin` (`/usr/sbin/nologin`), whatever `shell` says.
This is the shape of a samba-only, backup, or service account: the unix
account (uid, gid, groups, home) exists for file ownership and service
authentication, but no interactive or SSH login can get a shell with it.

- Wins over `shell`: an entry declaring both gets the nologin shell.
- Everything else is still managed as declared (keys, groups, drop-in); a
  rendered key simply cannot open a shell. The `login_passwd` hook is
  pointless in combination (no interactive shell sources profile.d), so
  leave it off and the password stays locked.
- Re-enabling: set `login: true` (or drop the key) and declare the wanted
  `shell`; the next run reconciles the account back.
- Offboarding: `login: false` is the "disable first" step from Deletion
  below, then delete with `state: absent` when confident.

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

## Centrally managed passwords (`password_from`)

An entry may declare `password_from: {item, field}` instead of the
self-service flow: the role fetches the password from 1Password Connect on
the controller and reconciles it on every run (`update_password: always`),
so rotating the password in 1Password lands on hosts at the next rollout.
The plaintext is hashed to sha512-crypt on the controller before it reaches
the module (which requires a hash); the salt is the username, so an
unchanged password hashes to the same value and reruns stay idempotent.
The value never appears in playbook output (`no_log`), and a password
changed by hand on the host is reset to the declared one (desired state
wins). This replaces `login_passwd` for that user: the profile.d hook is
removed on the next run. One password per entry; per-host entries may point
different hosts at different items. Needs the `onepassword_secrets_*`
configuration and `OP_CONNECT_TOKEN` in the controller environment (the
Semaphore template for this playbook must provide them, like the
docker_compose one does).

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

Offboarding option: disable first (`login: false`, empty `ssh_keys`), run,
then delete with `state: absent` when confident.

## Safety

Protected users: `root`, the current connection user (`ansible_user`), plus
anything in `users_protected`. Any declared entry that would remove a
protected user or wipe its keys fails the run loudly (assert runs before
any change).

## Automation user

`group_vars/all.yml` declares the `ansible` user with the Semaphore
controller key (`public_keys/id_semaphore.pub`) and a NOPASSWD sudo drop-in,
and is the default connection user (`ansible_user: ansible`): every managed
host is bootstrapped. The cloud-init `debian` bootstrap user is offboarded
with `state: absent` in `users_accounts_base`; that removal is only safe on
hosts whose connection user is not debian, so a host still carrying the
`user_debian` tag (`ansible_user: debian` in `tag_user_debian.yml`) fails
the protected-user assert by design. Remove the tag once the host is
bootstrapped so it falls back to the ansible default.

## Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `users_accounts_base` | `[]` | Base user list (group_vars/all.yml) |
| `users_accounts` | `[]` | Scoped user list (group/host vars) |
| `users_protected` | `[]` | Extra never-remove users |
| `users_home_base` | `/home` | Home base for users without `home` |
| `users_shell_default` | `/bin/bash` | Default shell |
| `users_shell_nologin` | `/usr/sbin/nologin` | Shell pinned for `login: false` users |
| `users_remove_home_on_delete` | `true` | `state: absent` also removes the home |
| `users_chown_home` | `true` | Re-own declared home directories whose ownership differs (self-heals uid re-pins) |
| `users_pinned_uid_min` | `2000` | Lowest allowed pinned uid |
| `users_pinned_uid_max` | `2999` | Highest allowed pinned uid |
| `users_pinned_gid_min` | `2000` | Lowest allowed pinned gid |
| `users_pinned_gid_max` | `2999` | Highest allowed pinned gid |

## Tested (docker)

### 2026-12-19: group, sudo, and login ownership

End-to-end in a `debian:13` (trixie) docker container, connection plugin
`community.docker.docker`, covering full group-list ownership, the sudo
toggle, and the `login` toggle:

| # | Scenario | Result |
| --- | --- | --- |
| 1 | Create `sudo: true`, `sudo: nopasswd`, `login: false`, plain, and `groups`+`sudo: true` users | memberships, shells, and drop-ins as declared; `login: false` gets `/usr/sbin/nologin`; primary groups intact |
| 2 | Rerun (idempotency) | `changed=0` |
| 3 | Manual drift (sudo plus extra `testgrp`/`audio` memberships) on every user, then flip `sudo: true` to `false` | every undeclared membership removed by the single user-module task; declared groups kept |
| 4 | Flip `sudo: nopasswd` to `false` with a drifted sudo membership | drop-in and membership removed; rerun `changed=0` |
| 5 | Empty managed list (no `groups`, no `sudo: true`) on a user with a drifted group | every supplementary group removed, primary kept; rerun `changed=0` |
| 6 | Flip `login: false` back to `true` with a declared `shell` | shell reconciled to the declaration |
| 7 | `login: false` together with `shell: /bin/sh` | nologin wins |
| 8 | `state: absent` on a `login: false` user | user and home removed |
| 9 | Declared group that does not exist | run fails with "Group ... does not exist", nothing changed |

Reproducing (from the repo root; the `docker` python library on the
controller is required for the connection plugin):

```
docker build -t users-test-img -f - . <<'EOF'
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    python3 sudo procps && rm -rf /var/lib/apt/lists/*
EOF

docker run -d --name users-test users-test-img sleep infinity
sleep 2
docker exec users-test groupadd testgrp

cat > /tmp/users-test-inventory.yml <<'EOF'
all:
  hosts:
    users-test:
      ansible_connection: community.docker.docker
      ansible_host: users-test
      ansible_user: root
  vars:
    users_accounts:
      - name: sudoer
        uid: 2100
        gid: 2100
        sudo: true
        state: present
      - name: nopasswdguy
        uid: 2101
        gid: 2101
        sudo: nopasswd
        state: present
      - name: smbonly
        uid: 2102
        gid: 2102
        login: false
        state: present
      - name: plain
        uid: 2103
        gid: 2103
        state: present
      - name: grpy
        uid: 2104
        gid: 2104
        groups: [testgrp]
        sudo: true
        state: present
EOF

ansible-playbook -i /tmp/users-test-inventory.yml playbooks/users.yml
# flip the sudo/login toggles in the inventory and rerun to exercise the
# removal paths; docker exec users-test id -nG <user> to inspect
docker rm -f users-test
```

### 2026-12-30: deep merge and per-host presence

Same shape as above, with a base list in `users_accounts_base` and scoped
entries in `users_accounts`:

| # | Scenario | Result |
| --- | --- | --- |
| 1 | Scoped entry overriding only `uid` of a base user | merged user has the scoped uid and keeps the base `sudo: nopasswd` drop-in |
| 2 | Scoped entry with its own `ssh_keys` | `authorized_keys` holds only the scoped keys: lists replace, never append |
| 3 | Base users the scope does not mention | present with base uid/gid, keys, and sudo |
| 4 | Scoped-only user (no base entry) | created with its own uid/gid |
| 5 | Scoped `state: absent` on a base user | user and home removed, the others untouched |
| 6 | Rerun after each phase | `changed=0` |
| 7 | Base entry `state: absent`, host flips it to `state: present` | created with the central uid/gid from a one-line override |
| 8 | Base entry left `state: absent` on that host | not created |

```
docker build -t users-dm-img -f - . <<'EOF'
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    python3 sudo procps && rm -rf /var/lib/apt/lists/*
EOF

docker run -d --name users-dm users-dm-img sleep infinity
sleep 2

cat > /tmp/users-dm-inventory.yml <<'EOF'
all:
  hosts:
    users-dm:
      ansible_connection: community.docker.docker
      ansible_host: users-dm
      ansible_user: root
  vars:
    users_accounts_base:
      - name: mergebase
        uid: 2100
        gid: 2100
        ssh_keys: BASEKEY
        sudo: nopasswd
        state: present
      - name: keepbase
        uid: 2101
        gid: 2101
        state: present
      - name: dropbase
        uid: 2102
        gid: 2102
        state: present
      - name: optin
        uid: 2002
        gid: 2002
        state: absent
    users_accounts:
      - name: mergebase
        uid: 2150
        ssh_keys: SCOPEDKEY
      - name: keepbase
        state: present
      - name: dropbase
        state: absent
      - name: addscoped
        uid: 2103
        gid: 2103
        state: present
      - name: optin
        state: present
EOF

ansible-playbook -i /tmp/users-dm-inventory.yml playbooks/users.yml
# to see the removal path, run once with dropbase left out of
# users_accounts (base says present), then add the state: absent entry back
# and rerun; drop optin from users_accounts to see the base state: absent win
docker rm -f users-dm
```
