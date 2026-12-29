# ansible

Ansible playbooks and roles for the homelab fleet: Debian/Ubuntu and
AlmaLinux hosts, Proxmox VE for VMs, Semaphore for scheduling.

## Layout

- `ansible.cfg`: `roles_path = roles`; no default inventory (pass `-i`
  explicitly).
- `requirements.yml`: pinned collections; install once per controller with
  `ansible-galaxy collection install -r requirements.yml`.
- `inventories/production/`: the production inventory directory; point `-i`
  at it so Ansible loads every source inside it: the dynamic Proxmox
  inventory (`proxmox.yml`, `community.proxmox` plugin) and the static
  bare-metal inventory (`baremetal.yml`), plus `group_vars/` and `host_vars/`.
- `playbooks/`: thin plays that map hosts to roles:

  | Playbook | Role | What it does |
  | --- | --- | --- |
  | `docker_compose.yml` | `docker_compose` | Manage Docker Compose projects declared in `docker_compose_projects` |
  | `docker_compose_cutover.yml` | `docker_compose` | One-time prepare-only cutover of a handover project: stage, pull, install the swap unit; does not start or create bind-mount sources |
  | `ruby.yml` | `ruby` | Download ruby-gfx906 model files with the image's `ruby pull` (idempotent) |
  | `vector.yml` | `vector` | Install/configure Vector log shipping to VictoriaLogs |
  | `system_update.yml` | `system_update` | apt/dnf upgrades + conditional reboot |
  | `unsloth.yml` | `unsloth` | Manage Unsloth Studio on the ai-agent host (unit, update, service, health) |
  | `vm_template.yml` | `vm_template` | Build Proxmox VM templates from cloud images |
  | `users.yml` | `users` | Reconcile declared users (accounts, keys, groups, sudo, shell access) |

- `roles/<name>/`: standard role layout (`defaults/`, `tasks/`,
  `handlers/`, `templates/`, `files/`, `meta/` where applicable).
  Overridable config lives in `defaults/main.yml`. Per-app compose
  templates live under `roles/docker_compose/templates/<app>/`.
- `roles/onepassword_secrets/`: library role (no playbook); fetches
  declared secret fields from 1Password Connect into
  `onepassword_secrets_values` for other roles to consume (docker_compose
  uses it for its `onepassword_secrets` project key).
- `tests/`: integration test harnesses (docker-based, run by CI).
- `.github/workflows/ci.yml`: CI (lint + docker integration test).
- `docs/`: `vector-logging.md` (Vector stack design & operational notes),
  `docker-compose.md` (compose deployment conventions),
  `user-management-plan.md` (user management design & decisions).

## Usage

```
# once per controller:
ansible-galaxy collection install -r requirements.yml

# from the repo root; -i points at the inventory directory, which loads both
# the dynamic Proxmox source (proxmox.yml) and the static bare-metal source
# (baremetal.yml):
ansible-playbook -i inventories/production/ playbooks/docker_compose.yml
# one-time cutover of a handover project onto one host (see docs/docker-compose.md):
ansible-playbook -i inventories/production/ playbooks/docker_compose_cutover.yml -l <host>
ansible-playbook -i inventories/production/ playbooks/vector.yml
ansible-playbook -i inventories/production/ playbooks/system_update.yml
ansible-playbook -i inventories/production/ playbooks/unsloth.yml
ansible-playbook -i inventories/production/ playbooks/vm_template.yml
ansible-playbook -i inventories/production/ playbooks/users.yml
ansible-playbook -i inventories/production/ playbooks/ruby.yml
```

## Conventions

- FQCN module names, snake_case, a `name:` on every task/handler;
  `true`/`false` instead of `yes`/`no`.
- Role variables are prefixed with the role name (`vector_*`,
  `system_update_*`, …); overridable values live in `defaults/main.yml`.
- No plaintext secrets in git: `vm_template` takes its Proxmox credentials
  from the `PROXMOX_*` environment variables, the same ones the dynamic
  inventory plugin uses, so nothing secret is committed. Compose projects
  keep secrets in the rendered `.env` (0600, `no_log`) only; see
  `docs/docker-compose.md`.
- Comments: clear, directive, short; see `AGENTS.md`.
- `yamllint .` and `ansible-lint` are expected to pass clean (configs at the
  repo root).

## CI

`.github/workflows/ci.yml` runs `yamllint .` and `ansible-lint`, plus the
`tests/docker_compose/run-test.sh` integration test (which runs the
playbook against a privileged `debian:trixie` container, so Debian-specific
behavior is covered there). Triggers: pull requests (any branch), pushes
to main (post-merge check), and manual `workflow_dispatch`.

## Renovate

Dependency updates run through the Renovate GitHub App installed on the
repo, not a workflow here; it reads `renovate.json`. That config extends
`config:recommended` and adds a regex custom manager for the container image
pins in `roles/docker_compose/templates/`. Every pin carries a
`# renovate: datasource=docker depName=<image>` comment above its `image:`
line, so a Renovate PR bumps that tag in the template. Collection pins in
`requirements.yml` and the CI action pins are picked up by Renovate's built-in
managers.

## Scheduling

Runs are scheduled through Semaphore (config not in this repo): templates
point at `playbooks/*.yml` and the inventory directory
`inventories/production/`. When playbook paths, variable names or the
inventory change, update the Semaphore templates accordingly (the `-i` value
moves from the `proxmox.yml` file to the directory).
