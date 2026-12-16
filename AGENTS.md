# AGENTS.md

Guidance for AI agents working in this repo.

## Comment style

Clear, directive, short. No bloat:

- Explain *why*, not *what* — the code already says what.
- One or two lines per comment; a short comment beats a paragraph.
- No dated changelogs or task lists inside code files; those belong in git
  history or `docs/`.
- Keep comments in English.

## Repo conventions

- Layout: thin `playbooks/*.yml` (hosts → roles); everything else lives in
  `roles/<name>/` with the standard layout (`defaults/`, `tasks/`,
  `handlers/`, `templates/`, `files/`, `meta/` — only create the subdirs a
  role actually needs).
- Variables: role-prefixed (`vector_*`, `update_servers_*`, …); overridable
  values in `defaults/main.yml`. No plaintext secrets in git — `vm_template`
  takes Proxmox credentials from the `PROXMOX_*` environment variables, the
  same source the dynamic inventory plugin uses.
- Style: FQCN module names, snake_case, `name:` on every task/handler;
  `true`/`false` instead of `yes`/`no`.
- File extensions: use `.yml`, not `.yaml`, where possible.
- Inventory: one production tree at `inventories/production/` (dynamic
  `community.proxmox` plugin). `ansible.cfg` sets no default inventory —
  runs pass `-i` explicitly.
- Lint before committing: `yamllint .` and `ansible-lint` must pass clean
  (configs at the repo root). `noqa` comments in `ansible-lint`-checked
  files need a stated reason.
- Docs: evergreen knowledge goes in `docs/` (see `docs/vector-logging.md`
  for the shape); dated task lists and verification logs stay in git
  history, not in the working tree.
- Testing: verify changes against docker containers where possible — the
  role READMEs carry harness recipes ("Tested" sections).
