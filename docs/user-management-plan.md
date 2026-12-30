# User management plan (draft v2)

Status: implemented as `roles/users` + `playbooks/users.yml` (this doc keeps
the design rationale). Supersedes the `feat-user-mgt` branch (one flat
playbook, `user_mgt/main.yml`).

## Confirmed decisions (2026-12-16)

- `david` on all hosts with a NOPASSWD sudo drop-in (`sudo: true`).
- `ansible` (automation user) on all hosts; key from
  `public_keys/id_semaphore.pub` (renamed from the typo'd `id_sempahore.pub`).
- Implementation uses the repo-prefixed variable names
  `users_accounts_base` / `users_accounts` (drafted here as `user_accounts*`).
- Key lookups use `playbook_dir + '/../public_keys/...'` because lookups
  resolve relative to the playbook directory (`playbooks/`), not the repo
  root.

## What the feat-user-mgt branch does

- One flat playbook, `hosts: all`, become root.
- A hardcoded `users_to_configure` list inside the playbook: one user
  (`david`) with his SSH public key inline.
- Loops a block per user: `user` module (create, bash, home), `.ssh`
  directory (0700), `authorized_key` (add the key), and `lineinfile` on
  `/etc/sudoers` (`NOPASSWD: ALL`, visudo-validated).

## Problems (the issues hit during the attempt)

1. **No removal story.** `state: present` only. Removing a user from the
   list does nothing; switching to `state: absent` deletes the account but
   leaves the home dir and the sudoers line behind, and there is no guard
   against deleting the account you are connected as (lockout).
2. **No bootstrap story.** "What if the initial user isn't there or has a
   different name": the playbook assumes nothing about existing users, so
   on a fresh VM it just creates the listed users on top of whatever
   cloud-init made. First access still comes from the template's cloud-init
   `sshkeys` (see `vm_template`), which the playbook does not know about.
3. **Desired state lives in the playbook.** One hardcoded list for
   `hosts: all`; per-host differences need playbook edits. The repo already
   has `group_vars/` (and the `tag_user_debian` group) for exactly this.
4. **Personal SSH key inline** in the playbook, while the repo already
   carries `public_keys/*.pub` (used by `vm_template` for cloud-init).
5. **Hand-edited `/etc/sudoers`.** Works (visudo-validated) but fragile;
   `/etc/sudoers.d/` drop-ins are the sane mechanism (one file per user,
   trivially removable, no risk to the main file).
6. **Coarse sudo.** `NOPASSWD: ALL` for everyone, no group-based option.
7. Layout predates the restructure (flat dir, no role-prefixed vars,
   `yes` instead of `true`).

## Proposed design (simple, safe, idempotent)

New role `roles/users` + thin playbook `playbooks/users.yml` (filename
matches the role name, per AGENTS.md), per the repo conventions.

### Desired state in the inventory

`user_accounts` lists in `group_vars/` (fleet-wide users) and `host_vars/`
(per-host users, granular where needed). The role merges a base list from
`group_vars/all.yml` (`user_accounts_base`) with the `user_accounts` lists
of the groups/host the machine belongs to; entries are keyed by name (a
more specific entry deep-merges over a base entry with the same name, so a
host can override one setting without repeating the whole entry).

```yaml
# group_vars/all.yml: base list, applies to every host
user_accounts_base:
  - name: ansible
    ssh_keys: "{{ lookup('ansible.builtin.file', 'public_keys/semaphore.pub') }}"
    sudo: true
    shell: /bin/bash
    state: present
```

```yaml
# group_vars/tag_user_debian.yml or host_vars/<host>.yml: adds or overrides
user_accounts:
  - name: david
    ssh_keys: "{{ lookup('ansible.builtin.file', 'public_keys/id_david.pub') }}"
    groups: [sudo]
    state: present
```

- Keys come from `public_keys/*.pub` (single source, already in the repo;
  plus a new `semaphore.pub` for the automation user); never a personal key
  inside a playbook.
- The role never assumes any user exists; it reconciles the list: creates
  missing users, manages keys/groups/shell/sudo. Existing users not in the
  list are untouched (no surprise deletions).

### Key rotation (and key removal)

The role manages each user's **entire** `authorized_keys` file from the
desired list (rendered from `ssh_keys`, not per-key additive
`authorized_key` calls). Consequences:

- Rotation = swap the key in the list; the next run removes the old key and
  adds the new one. No manual cleanup anywhere.
- Removing a key from the list removes it from the host.
- Desired state wins: keys added manually on the host are overwritten on
  the next run (documented; that is the point of declarative management).

This also covers rotating the automation user's key: rotate the controller
keypair, update `public_keys/semaphore.pub`, run the playbook.

### Automation user

Current state: playbooks run as `root`, or as `debian` (cloud-init) on
Debian hosts. Proposal: a dedicated automation user (name `ansible`,
overridable) on all hosts, managed as a regular entry in the base
`user_accounts_base` list:

- `ssh_keys`: `public_keys/semaphore.pub` (the Semaphore controller public
  key; add the file once).
- `sudo: true`: a `/etc/sudoers.d/ansible` NOPASSWD drop-in, so
  `become: true` keeps working without a password (Semaphore cannot enter
  one).
- Protected: once it is the connection user (`ansible_user`),
  `user_protected` covers it, so the automation can never delete itself.
- Key rotation runs through the same mechanism as everyone else's.

Migration path:

1. Add `public_keys/semaphore.pub` + the base entry; run the playbook once
   with the current credentials (root/debian). The automation user now
   exists on all hosts.
2. Switch `ansible_user` in `group_vars/all.yml` to `ansible` (and remove
   or adjust the `debian` override in `tag_user_debian.yml`).
3. Later runs use the automation user. The old root/debian SSH access is
   not touched by this role; remove it manually once comfortable.

### Safety rules (the deletion questions)

- `user_protected` (role default: `root` plus the current `ansible_user`):
  any task that would remove or alter these fails loudly.
- Deletion is explicit per user (`state: absent`), never implied by removal
  from the list.
- `state: absent` cleans up fully: user, home directory, and sudoers
  drop-in are removed (review answer: delete should clean up too).
- Recommended offboarding procedure remains: disable first (set
  `shell: /usr/sbin/nologin` and empty `ssh_keys`), delete later once
  confident.

### Sudo (two mechanisms, per user)

- `sudo: true`: a per-user `/etc/sudoers.d/<user>` NOPASSWD drop-in.
  Needed for the automation user (no password possible); use sparingly for
  humans.
- `groups: [sudo]`: sudo group membership (Debian's `%sudo ALL=(ALL:ALL)
  ALL`): sudo asks for the user's own password. Safer default for human
  users.
- Both coexist in the same schema; choose per user.

### Bootstrap / "initial user" answer

- First access to a fresh VM comes from cloud-init (`vm_template` passes
  `sshkeys` at template creation); the users role runs after that and
  reconciles the desired state.
- If a VM's initial user has a different name, it is simply not in the
  list and stays untouched; add the intended users to `user_accounts` and
  they get created with keys/groups/sudo as declared.

### Which users on which hosts (open option, proposal)

| User | Where | Via | Notes |
| --- | --- | --- | --- |
| `ansible` (automation) | all hosts | `group_vars/all.yml` | Semaphore key + NOPASSWD sudo; protected |
| `david` | option A: all hosts; option B: `tag_user_debian` only | group_vars or host_vars | the user from the feat-user-mgt branch |
| `ai-agent` | declared centrally, opted into per host | `group_vars/all.yml` (`state: absent`) plus `host_vars/<host>.yml` (`state: present`) | service account for the ruby stack; present only where a host opts in |
| `debian` (cloud-init) | `tag_user_debian` hosts | not listed | untouched; can be explicitly removed later (`state: absent`) once the automation user is proven |

Granular where needed: group_vars for fleet-wide users, host_vars for
host-specific ones; the merge rules above apply. A centrally declared user
can be opted into per host with a one-line `state: present` (see the users
role README, Deep merge).

### Testing

Docker harness per the repo convention: a container with a pre-existing
user (simulating "initial user not there / different name"), run the role,
verify users/keys/sudoers.d; test the protected-user guard (attempt to
delete `ansible_user` fails loudly); test `state: absent` removes user,
home, and sudoers drop-in; test key rotation (swap the key in the list,
old key gone); idempotent second run (`changed=0`).

## Review answers incorporated

- Q2 (deletion): delete cleans up (user + home + sudoers drop-in);
  protected users can never be deleted.
- Q3 (sudo): resolved: `sudo: true` = NOPASSWD drop-in (automation);
  `groups: [sudo]` = password prompt (humans); both coexist per user.
- Q4 (keys): from `public_keys/*.pub` (including the new `semaphore.pub`).
- Q5 (scope): `hosts: all`.
- Q1 (which users where): proposal in the table above; awaiting your pick.

## Migration

The `feat-user-mgt` branch is superseded: its single hardcoded user becomes
an inventory entry under the new role. The branch can be closed.