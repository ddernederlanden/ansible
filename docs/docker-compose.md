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
- Relocating a bind-mount source is declarative: add `relocate_from` to a
  `volumes:` dict entry and the role stops the project, moves the old path into
  `path` with `mv`, then brings the stack back up against the new path, so the
  move is gitops and idempotent. The stack is stopped during the move, so any
  volume, including a database data dir, can be relocated.

## Adopting a compose app

The standard for new and adopted stacks (onepassword-connect, frigate,
immich, logstack and ruby follow it):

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
5. Create the 1Password item, bring the old stack down, move its data into
   the project dir (under `docker_compose_projects_base`), run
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
sha256 over the staged compose plus `.env`), pulls the images, and queues the
swap. Queued oneshots (`docker-compose-<name>-update.service`) are triggered
with `--no-block` once as the last action of the play, after every project has
been processed: triggering mid-run would let a self-updating stack recreate
its own container while later projects are still deploying, killing the play
and leaving the scheduler task stuck in a running state. The oneshot then
waits out `handover.delay` (default `docker_compose_handover_delay`, 15s)
before swapping, so the play can finish and the scheduler record the result
before the container running it is recreated; set `delay: 0` to swap
immediately. The oneshot dumps the database, brings up the staged stack,
waits for the gated service's healthcheck, then promotes (staged becomes
live) or rolls back and writes `.last-failed`. The two most recent database
dumps are kept in `backups/`; older ones are pruned. A play that fails before
the trigger never swaps; the next run re-decides from the markers.

Two facts worth stating explicitly. The handover dump is a pre-swap backup
only: the oneshot never restores it, and a rollback restores the previous
compose config, not database data, so a database major-version migration
needs a manual dump/restore step outside the handover. Postgres 18+ images
changed layout: PGDATA is version-specific (`/var/lib/postgresql/<major>/docker`)
and the declared VOLUME is `/var/lib/postgresql`, so a compose file must mount
the version root (`./data/postgres:/var/lib/postgresql`) rather than the old
`.../data` path, or postgres:19 refuses to start on old-style data. The image
bump and the mount change must land together, with a one-time dump/restore
relocation of the existing cluster (move it outside the mount root first).

A rerun with no change is a no-op. A rerun whose config hashes like the last
failure hard-errors until the template or secret changes (or `.last-failed`
is removed). The gated service must define a healthcheck; the unit install and
trigger need root, so the full swap is exercised on a real self-update.

## Scheduling

Semaphore templates run `playbooks/docker_compose.yml` against the inventory
directory `inventories/production/`. Variable names and playbook paths
changed here need matching template updates; Semaphore templates also carry
the secret environment variables (`OP_CONNECT_CREDENTIALS_B64`,
`OP_CONNECT_TOKEN`).
