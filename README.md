# ansible

Ansible playbooks and roles for the homelab fleet: Debian/Ubuntu and
AlmaLinux hosts, Proxmox VE for VMs, Semaphore for scheduling.

## Layout

- `ansible.cfg`: `roles_path = roles`; no default inventory (pass `-i`
  explicitly).
- `requirements.yml`: pinned collections; install once per controller with
  `ansible-galaxy collection install -r requirements.yml`.
- `inventories/production/`: dynamic Proxmox inventory (`proxmox.yml`,
  `community.proxmox` plugin) plus `group_vars/` and `host_vars/`.
- `playbooks/`: thin plays that map hosts to roles:

  | Playbook | Role | What it does |
  | --- | --- | --- |
  | `docker_compose.yml` | `docker_compose` | Manage Docker Compose projects declared in `docker_compose_projects` |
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

# from the repo root:
ansible-playbook -i inventories/production/proxmox.yml playbooks/docker_compose.yml
ansible-playbook -i inventories/production/proxmox.yml playbooks/vector.yml
ansible-playbook -i inventories/production/proxmox.yml playbooks/system_update.yml
ansible-playbook -i inventories/production/proxmox.yml playbooks/unsloth.yml
ansible-playbook -i inventories/production/proxmox.yml playbooks/vm_template.yml
ansible-playbook -i inventories/production/proxmox.yml playbooks/users.yml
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

## Scheduling

Runs are scheduled through Semaphore (config not in this repo): templates
point at `playbooks/*.yml` and `inventories/production/proxmox.yml`. When
playbook paths or variable names change, update the Semaphore templates
accordingly.
