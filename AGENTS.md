# AGENTS.md

Guidance for AI agents working in this repo.

## Writing style

Covers code comments, `docs/`, and READMEs. Clear, directive, short; keep
any single file or section to a 1-2 minute read.

- Point form and short paragraphs; a short line beats a paragraph.
- Explain *why*, not *what*; the code already says what.
- Reach for a diagram when a flow or structure is clearer drawn than described.
- Code comments stay to one or two lines.
- No dated changelogs or task lists inside code files; those belong in git
  history or `docs/`.
- English only; never use em-dashes.

## Repo conventions

- Layout: thin `playbooks/*.yml` (hosts → roles); everything else lives in
  `roles/<name>/` with the standard layout (`defaults/`, `tasks/`,
  `handlers/`, `templates/`, `files/`, `meta/`; only create the subdirs a
  role actually needs).
- Playbooks: a thin wrapper playbook file is named after its role
  (`playbooks/<role>.yml`).
- Variables: role-prefixed (`vector_*`, `system_update_*`, …); overridable
  values in `defaults/main.yml`. No plaintext secrets in git: `vm_template`
  takes Proxmox credentials from the `PROXMOX_*` environment variables, the
  same source the dynamic inventory plugin uses.
- Style: FQCN module names, snake_case, `name:` on every task/handler;
  `true`/`false` instead of `yes`/`no`.
- File extensions: use `.yml`, not `.yaml`, where possible.
- Compose templates: `roles/docker_compose/templates/<app>/docker-compose.yml.j2`,
  rendered as `docker-compose.yml` (the `.yml` rule applies to `src`/`dest` too).
- Inventory: one production tree at `inventories/production/`, used as a
  directory so `-i inventories/production/` loads every source in it: the
  dynamic `community.proxmox` plugin (`proxmox.yml`) and the static
  bare-metal inventory (`baremetal.yml`). `ansible.cfg` sets no default
  inventory; runs pass `-i` explicitly.
- Lint before committing: `yamllint .` and `ansible-lint` must pass clean
  (configs at the repo root). `noqa` comments in `ansible-lint`-checked
  files need a stated reason.
- Docs: evergreen knowledge goes in `docs/` (see `docs/vector-logging.md`
  for the shape); dated task lists and verification logs stay in git
  history, not in the working tree.
- Testing: verify changes against docker containers where possible; the
  role READMEs carry harness recipes ("Tested" sections).

## When you make a change

Update the docs in the same change:

- New/renamed playbook: root `README.md` (layout list, usage examples,
  playbook table) and the role README.
- New/renamed role or layout change: root `README.md` layout section.
- Variable renamed/added/removed: `defaults/main.yml` (source of truth),
  the role README, and the root `README.md` Scheduling note when Semaphore
  templates may override it.
- Inventory change (path, groups, plugin options): the READMEs, plus a note
  that the Semaphore templates need updating.
- New secret or env dependency: document where it comes from in the role
  README; never commit a secret.
- Evergreen knowledge gained: `docs/`; dated details: the commit message.

Then lint (`yamllint .`, `ansible-lint`) and test against docker where
possible, per the conventions above.
