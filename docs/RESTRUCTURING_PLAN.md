# Restructuring plan (status: in progress)

Agreed 2026-12-15. Context for the restructure of this repo; delete or keep as
history once done.

## Target layout

- `ansible.cfg` + pinned `requirements.yml` at root
- `inventories/production/{hosts.yml,group_vars/,host_vars/}` — single
  environment, no multi-env split
- `playbooks/` — thin playbooks that only map hosts to roles
- `roles/<name>/{defaults,tasks,handlers,templates,files,meta}` — canonical
  role layout; create subdirs when needed (empty ones are not tracked by git)
- Role variables prefixed with the role name; overridable settings in
  `defaults/`, not `vars/`
- FQCN modules, snake_case, a name on every task
- No plaintext secrets (gitignored vars file / vault / Semaphore key store)
- `ansible-lint` + `yamllint` configs; `AGENTS.md` for future agents

## Decisions

- `manage_vector` → `playbooks/manage_vector.yml` + `roles/vector`
  (`logserver_hostname`→`vector_logserver_hostname`,
  `apt_keyring_path`→`vector_apt_keyring_path`,
  `legacy_apt_keyring_path`→`vector_legacy_apt_keyring_path`; other vars
  already `vector_*`). The `ignore_unreachable` fix and its guards stay:
  play-level attrs in the thin playbook, task guards verbatim.
- `update_servers` → `playbooks/update_servers.yml` + `roles/update_servers`
  (FQCN fixes for `apt`/`stat`/`reboot`;
  `no_reboot_hosts`→`update_servers_no_reboot_hosts`; README moves into the
  role). Includes the apt autoremove/clean tasks from PR #14.
- `unsloth_update` → `update_unsloth` (matches the `update_servers` pattern),
  `playbooks/update_unsloth.yml` + `roles/update_unsloth`; strict prefixing:
  `unsloth_*`→`update_unsloth_*` (incl. `unsloth_target_host`→
  `update_unsloth_target_host`, which stays play-level as the host selector).
- `vm_template` → `playbooks/vm_template.yml` + `roles/vm_template`;
  `hosts: localhost` (all tasks already delegate to localhost; `become: true`
  kept); the one-host static inventory fixture is deleted; `prox_requirements`
  merged into the role tasks; strict `vm_template_*` prefixing (incl.
  `vm_template_vm_cores` etc.); unused `target_prox` dropped; secrets stay in
  the gitignored `vars_priv.yml` (loaded via the playbook's `vars_files`).
- `mail_server/` moves out of the repo (to `../mail_server`) — out of scope;
  it contains a private key + `.vault_pass`.
- Historical docs (`vector-improvements.md`,
  `vector-logging-coverage-research.md`): redundant/abundant → evergreen
  knowledge folded into a single `docs/vector-logging.md` (all references
  updated), dated task lists/verification logs dropped (recoverable from git).
- Skipped on purpose: CI workflows, pre-commit, vault migration now,
  multi-env inventories, rewriting historical narrative beyond the cleanup.

## Steps (small commits; playbooks keep working after each)

- [x] 0. This plan; move `mail_server/` out of the repo
- [ ] 1. Root config: `ansible.cfg` (`roles_path = roles` only),
      `.yamllint`, `.ansible-lint`, pinned `requirements.yml`
      (drop unused `community.general`; pin `community.proxmox`)
- [ ] 2. Inventory → `inventories/production/` (plugin file → `hosts.yml`;
      clean dead smart-quoted `#user/#password` lines)
- [ ] 3. `roles/vector` + thin playbook; remove `manage_vector/`
- [ ] 4. `roles/update_servers` + thin playbook; remove `update_servers/`
- [ ] 5. `roles/update_unsloth` + thin playbook + README; remove
      `unsloth_update/`
- [ ] 6. `roles/vm_template` + thin playbook (`hosts: localhost`); remove
      `vm_template/`
- [ ] 7. Docs: `docs/vector-logging.md` (fold), drop historical docs,
      `AGENTS.md`, root `README.md`, final lint pass

## Semaphore (outside this repo — update after merge)

Templates must point at the new paths: `playbooks/manage_vector.yml`,
`playbooks/update_servers.yml`, `playbooks/update_unsloth.yml`,
`playbooks/vm_template.yml`, inventory `inventories/production/hosts.yml`.
Grep templates for `-e` overrides of renamed vars before flipping.
`roles_path` works iff Semaphore runs from the checkout root. Collections:
`requirements.yml` stays at root — install it on the controller (the repo-local
`.ansible/collections` is NOT on the runtime search path).
