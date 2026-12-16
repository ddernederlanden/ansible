# User management plan (for review)

Status: proposal, not implemented. Supersedes the `feat-user-mgt` branch
(one flat playbook, `user_mgt/main.yml`).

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

New role `roles/users` + thin playbook `playbooks/manage_users.yml`, per
the repo conventions.

### Desired state in the inventory

`user_accounts` list in `group_vars/` (per group, e.g. `tag_user_debian`)
or `host_vars/` (per host), each entry:

```yaml
user_accounts:
  - name: david
    ssh_keys: "{{ lookup('ansible.builtin.file', 'public_keys/id_david.pub') }}"
    groups: [sudo]
    shell: /bin/bash
    sudo: true        # /etc/sudoers.d/ drop-in (see open question 3)
    state: present    # present | absent
```

- Keys come from `public_keys/*.pub` (single source, already in the repo)
  or inline in the inventory; never a personal key inside a playbook.
- The role never assumes any user exists; it reconciles the list: creates
  missing users, manages keys/groups/shell/sudo. Existing users not in the
  list are untouched (no surprise deletions).

### Safety rules (the deletion questions)

- `user_protected` (role default: `root` plus the current `ansible_user`):
  any task that would remove or alter these fails loudly. The automation
  can never lock itself out.
- Deletion is explicit per user (`state: absent`), never implied by removal
  from the list.
- `state: absent` keeps the home dir by default (`remove: false`); wiping
  the home requires an explicit `remove_home: true` on that entry.
- Recommended offboarding: disable first (`shell: /usr/sbin/nologin` plus
  removing the keys), delete later. The role can offer a `disable`
  convenience, or the README just documents the two-field approach.

### Sudo

- `/etc/sudoers.d/<user>` drop-ins (template + `visudo` validate) instead
  of `lineinfile` on `/etc/sudoers`. Removing the user or the drop-in file
  removes the sudo grant cleanly.

### Bootstrap / "initial user" answer

- First access to a fresh VM comes from cloud-init (`vm_template` passes
  `sshkeys` at template creation); the users role runs after that and
  reconciles the desired state.
- If a VM's initial user has a different name, it is simply not in the
  list and stays untouched; add the intended users to `user_accounts` and
  they get created with keys/groups/sudo as declared.

### Testing

Docker harness per the repo convention: a container with a pre-existing
user (simulating "initial user not there / different name"), run the role,
verify users/keys/sudoers.d; test the protected-user guard (attempt to
delete `ansible_user` fails loudly); test `state: absent` keeps the home
dir; idempotent second run (`changed=0`).

## Open questions (please answer before implementation)

1. Which users should exist on which hosts? (e.g. `david` on all Debian
   VMs? `ai-agent` on the unsloth host? anything else?) These become the
   `user_accounts` entries.
2. Deletion policy: keep the home dir on delete (the default here) or
   wipe? And is "disable (nologin + no keys)" acceptable as the standard
   offboarding step?
3. Sudo: per-user `NOPASSWD: ALL` drop-ins (as today) vs adding users to
   the `sudo` group (password prompt)? Or both, per user?
4. Key source: `public_keys/*.pub` files (already in the repo) vs keys
   inline in the inventory?
5. Scope: `hosts: all` (like the branch) or a specific group first
   (e.g. `tag_user_debian`)?

## Migration

The `feat-user-mgt` branch is superseded: its single hardcoded user becomes
an inventory entry under the new role. The branch can be closed.