# Docker Compose via Ansible

Conventions for running Docker Compose workloads from this repo
(`roles/docker_compose` + `playbooks/docker_compose.yml`).

## One generic role, per-app templates

- All projects are declared in the `docker_compose_projects` list in
  host_vars/group_vars; the `docker_compose` role owns the logic (render,
  mount points, secret files, `.env`, `docker compose` via
  `community.docker.docker_compose_v2`).
- Per-app compose templates live in `roles/docker_compose/templates/<app>/`
  and are referenced by their relative path from the project entry; the
  role logic stays app-agnostic. Templates are named `docker-compose.yml.j2`
  and render `docker-compose.yml` (the repo-wide `.yml` rule). Developer-supplied compose files can be
  used as-is (they are still templated), so upstream files can be adopted
  without maintaining a fork; pin image tags either way.
- Ports, networks, named volumes and image versions are declared in the
  compose file; the role adds host-side concerns only (directories, secret
  files, `.env`, pull policy, state). Per-app templates may expose override
  hooks with the pinned values as defaults (e.g. `frigate_image`,
  `frigate_ui_port`, `onepassword_connect_api_port`), set in host_vars when
  a host needs a different tag or a colliding port.
- The role installs Docker from the official Docker apt repository (Docker's
  own steps: remove conflicting packages, add their repo, install `docker-ce`
  + plugins) and only when at least one compose project is defined on the
  host. Set `docker_compose_install_docker: false` where Docker is managed
  elsewhere.
- The `docker` service is only managed on systemd hosts; containers and
  other non-systemd setups run dockerd outside the role.

## Secrets

- Secrets live only in the project's `env:` mapping (rendered `.env`, 0600,
  `no_log`) or in `secret_files:` entries (`content`, `owner`, `group`,
  `mode`, written with `no_log` and `diff: false`, refused when empty);
  they are never committed and never printed.
- Base64-encoded secrets arrive from Semaphore as environment variables and
  are decoded in host_vars, e.g. `{{ lookup('env', 'OP_CONNECT_CREDENTIALS_B64')
  | b64decode }}` for the 1Password Connect credentials JSON (written for
  container uid/gid 999, mode 0640, never world-readable).
- Projects can pull secrets from 1Password Connect instead of base64
  environment variables: declare `onepassword_secrets` entries
  (`{item, field, env?}`) and the shared `onepassword_secrets` library role
  fetches each field on the Ansible controller (the controller holds
  `OP_CONNECT_TOKEN` and can reach Connect; the target hosts are firewalled
  off from it), merging the values into the project's `.env`. Set
  `onepassword_secrets_url` and `onepassword_secrets_vault` in group_vars;
  an empty value fails the run before anything is written.
- Controller-side secrets (like the Connect API token for ad-hoc
  `onepassword.connect` collection use) come from environment variables in
  the Semaphore template, the same pattern as `PROXMOX_*` for vm_template.

## Volumes and mounts

- Prefer direct folder (bind) mounts: they are easily readable on the host.
- NFS paths mounted via fstab on the host are used as regular folder mounts
  inside containers; list the mount point under the project's `volumes:` so
  the role creates it when missing (a no-op when it is already a mount).
- Directories a non-root container user writes to (e.g. 1Password Connect's
  sqlite database, `opuser` uid/gid 999) use the dict form
  `{path, owner, group, mode}` under `volumes:` so the role fixes ownership,
  not just existence; keep cached-secret directories 0700.
- `state: absent` removes containers and the compose network but keeps the
  project directory and data; `remove_volumes` is never set by the role.

## Adopting a compose app

The standard for new and adopted stacks (onepassword-connect, frigate,
immich and ruby follow it):

1. Mirror the live stack into `roles/docker_compose/templates/<app>/docker-compose.yml.j2`:
   keep services, mounts, healthchecks and resource limits as-is; drop
   installer boilerplate. Name the render `docker-compose.yml`.
2. Pin image tags in the template and expose them as override hooks with the
   pin as the Jinja default (`<app>_image`, digest pins included), plus a hook
   per published port (`<app>_ui_port`, ...). Set hooks in host_vars only when
   a host needs a different tag or a locally colliding port. Mark each pinned
   image with a `# renovate: datasource=docker depName=<image>` comment
   directly above its `image:` line so Renovate proposes tag bumps.
3. Secrets never go in the compose file: non-secret config in `env:`, secrets
   via `onepassword_secrets:` (item `<host>-<app>` in the vault granted to
   Connect). Label the 1Password field after the env var it feeds, so no `env:`
   mapping is needed.
4. Declare host directories under `volumes:` with the ownership the container
   expects (dict form for non-root container users). fstab-guaranteed NFS
   mounts stay host-level; do not list or re-permission them.
5. Cutover: create the 1Password item, bring the old stack down, move its data
   into the project dir (under `docker_compose_projects_base`), run
   `playbooks/docker_compose.yml` scoped with `-l <host>`, verify the stack is
   healthy and the data intact, then clean up the old directory.

Apps that also fetch model files (ruby) keep that step in a dedicated role
(`roles/ruby`, `playbooks/ruby.yml`): the role downloads them idempotently
into the models dir and the compose project only serves what is there, so run
the model role before the compose project on a fresh host.

## Self-updating stacks (handover)

A stack that updates itself through this playbook cannot recreate its own
container from inside the play: the recreation would kill the container
running the play. Such projects declare a `handover` block and render their
compose file to a staged name:

```yaml
- name: semaphore
  compose_files:
    - src: semaphore/docker-compose.yml.j2
      dest: docker-compose.yml.staged
  handover:
    db_dump: "docker exec semaphore-db pg_dump -U semaphore semaphore"
    healthcheck_container: semaphore
    healthcheck_timeout: 120
```

The role stages the new config, gates on an unchanged or known-bad state (a
sha256 over the staged compose plus `.env`), pulls the images, then triggers
a host systemd oneshot (`docker-compose-<name>-update.service`)
fire-and-forget as the very last action. The oneshot dumps the database,
brings up the staged stack, waits for the gated service's healthcheck, then
promotes (staged becomes live) or rolls back and writes `.last-failed`.
The two most recent database dumps are kept in `backups/`; older ones are
pruned.

A rerun with no change is a no-op. A rerun whose config hashes like the last
failure hard-errors until the template or secret changes (or `.last-failed`
is removed). The gated service must define a healthcheck; the unit install and
trigger need root, so the full swap is exercised at cutover.

### Cutover (one-time adoption)

A handover stack cannot be adopted by running `playbooks/docker_compose.yml`
against it: the play recreates the stack from inside the container that is
being replaced. `playbooks/docker_compose_cutover.yml` prepares instead of
starting. It stages the compose file and `.env`, pulls the images and installs
the swap unit, but leaves the bind-mount source dirs alone so the old data can
move in. Finish by hand:

1. Pause the stack's schedule so no run triggers the swap mid-cutover, and take
   a manual database backup while the old stack is still up.
2. Run the prepare playbook from a controller with the secret environment
   (`OP_CONNECT_TOKEN`, Connect reachable), scoped to the host:
   `ansible-playbook -i inventories/production/ playbooks/docker_compose_cutover.yml -l <host>`.
3. On the host, stop the old stack (`docker compose down` in its directory) and
   move its data, plus any ssh_keys and playbooks, into the project dir under
   `docker_compose_projects_base`.
4. Start the swap: `systemctl start docker-compose-<name>-update.service`. Its
   own dump warns because the old container is already gone; the step 1 backup
   is the safety net. It brings up the staged stack, waits for the healthcheck,
   then promotes.
5. Verify health and data, remove the old directory, unpause the schedule.

## Scheduling

Semaphore templates run `playbooks/docker_compose.yml` against the inventory
directory `inventories/production/`. Variable names and playbook paths
changed here need matching template updates; Semaphore templates also carry
the secret environment variables (`OP_CONNECT_CREDENTIALS_B64`,
`OP_CONNECT_TOKEN`).
