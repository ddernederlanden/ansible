# docker_compose

Generic, idempotent role for Docker Compose projects: every project is
declared in `docker_compose_projects` (host_vars/group_vars) and managed
by this app-agnostic role via `community.docker.docker_compose_v2`.
Conventions (secrets, volumes, templates, scheduling) live in
`docs/docker-compose.md`.

## Project schema

Each entry in `docker_compose_projects`:

| Key | Required | Default | Meaning |
| --- | --- | --- | --- |
| `name` | yes | - | Unique project name; also the compose project name |
| `state` | no | `present` | `present`, `absent`, `stopped`, `restarted` |
| `project_dir` | no | `<name>` | Project directory; relative values resolve under `docker_compose_projects_base`, absolute paths are used as-is (escape hatch for data that cannot be moved) |
| `compose_files` | no | `[]` | List of `{src, dest}`: compose files rendered as Jinja2 templates into `project_dir`; parent directories for nested `dest` values are created |
| `secret_files` | no | `[]` | List of `{dest, content, owner?, group?, mode?}`: files written verbatim (defaults root:root 0600), `no_log`, `diff: false`, refused when empty |
| `env` | no | `{}` | Variables rendered into `project_dir/.env` (mode 0600, `no_log`) |
| `onepassword_secrets` | no | `[]` | List of `{item, field, env?}`: fields fetched at runtime from 1Password Connect and merged into `.env` (`env` defaults to the field label); fetched on the controller by the shared `onepassword_secrets` library role under `no_log`, empty values fail the run |
| `volumes` | no | `[]` | Host directories to create before `up` (bind-mount sources); plain path (root:root 0755) or `{path, owner?, group?, mode?}` dict for container-user-owned directories. A dict may add `relocate_from`; see Relocating bind mounts |
| `pull` | no | `missing` | Image pull policy: `missing`, `always`, `never`, `policy` |
| `recreate` | no | `auto` | Recreate policy passed to compose |
| `remove_orphans` | no | `false` | Remove containers for services not in the compose file |
| `handover` | no | - | Dict enabling the self-update handover: `{db_dump?, healthcheck_container, healthcheck_timeout?, delay?}`. Stages the config, gates on an unchanged or known-bad state, pulls, and queues a host systemd oneshot triggered after every project is processed; the swap waits out `delay` (default `docker_compose_handover_delay`) before recreating. The compose file must render to a staged name and the gated service needs a healthcheck. See `docs/docker-compose.md` |

`compose_files[].src` resolves against this role's `templates/` directory;
the `dest` values are relative to `project_dir`. Absolute paths work
everywhere.

Example (host_vars):

```yaml
docker_compose_projects:
  - name: myapp
    compose_files:
      - src: myapp/compose.yml.j2
        dest: compose.yml
    secret_files:
      - dest: credentials.json
        content: "{{ lookup('env', 'MYAPP_CREDENTIALS_B64') | b64decode }}"
        owner: root
        group: "999"
        mode: "0640"
    env:
      MYAPP_PORT: "8090"
    onepassword_secrets:
      - item: stack01-frigate
        field: FRIGATE_RTSP_PASSWORD
    volumes:
      - /srv/myapp/data
```

## Adopting an existing compose app

Follow the standard in `docs/docker-compose.md` (mirror the live stack into
`templates/<app>/`, hook images and ports, secrets via `onepassword_secrets:`,
declare mount ownership, then switch over).

## Relocating bind mounts

To move a bind-mount source to a new path from code, add `relocate_from` to a
`volumes` dict entry. The role stops the project, moves the old path into `path`
with `mv` (atomic on the same filesystem, and it removes the source), then the
normal deploy step brings the stack back up against the new path. Because the
stack is stopped during the move, any volume, including a database data dir, can
be relocated. The move runs only while the source exists and the target is
absent, so reruns are no-ops; the target's parent directory must already exist.

## Self-updating projects (handover)

A stack that updates itself through this playbook cannot recreate its own
container from inside the play. Declare a `handover` block and render the
compose file to a staged name (`docker-compose.yml.staged`); the role then
stages, gates, pulls, and queues the swap. The queued oneshots are triggered
once as the last action of the play, after every project has been processed,
so a self-updating stack never recreates its container while later projects
are still deploying. The oneshot waits out `handover.delay` (default
`docker_compose_handover_delay`, 15s) before swapping, giving the play time
to finish and the scheduler time to record the result. The oneshot dumps the
database, waits for the gated service's healthcheck, then promotes or rolls
back. The dump is backup-only: the handover never restores it, and a rollback
restores the previous compose config, not database data. Schema and behaviour
live in `docs/docker-compose.md`.

## Tested (docker)

2026-12-23: end-to-end in a privileged `debian:trixie` container (no
systemd, dockerd started manually; SSH from the controller):

| # | Scenario | Result |
| --- | --- | --- |
| 1 | No projects defined | Install block skipped entirely (gate works) |
| 2 | Legacy host simulation: `docker.io` + `docker-compose` preinstalled, then full run with a test app (nginx: `.env` interpolation, named volume, bind mount, custom network, port, secret file) | Conflicting packages removed, Docker installed from the official repo, stack up, app serves on the mapped port with the `.env` value, secret file written with the right owner/group/mode and correct content |
| 3 | Idempotency | Rerun `changed=0` |
| 4 | Secret handling | Secret content never appears in playbook output; `.env` is mode 0600 |
| 5 | Empty secret source | Run fails before writing with the "unset or empty environment variable" message |
| 6 | `state: absent` | Containers and network removed; project dir and data kept |
| 7 | Full 1Password Connect project (templates/onepassword-connect, stand-in images, credentials from a base64 env var) | api on 8080, sync on 8081, credentials file 0640 root:999 (the connect image's opuser gid), `data/` created; default-tag render passes `docker compose config` with the pinned 1.8.5 images |
| 8 | `onepassword_secrets` against a stub Connect server (fetched value lands in `.env`, static `env:` keys survive, fetched secret never appears in playbook output, rerun `changed=0`, empty field value fails the run with a clear message) | All as expected |
| 9 | frigate template render with hooks unset (pinned defaults) and with overrides set (image tag + ports); both renders pass `docker compose config` | Defaults and overrides render as expected |
| 10 | immich template render with hooks unset (pinned defaults, digest pins) and with overrides set (server/ML/postgres/valkey images + UI port); both renders pass `docker compose config` | Defaults and overrides render as expected |
| 11 | ruby template render with hooks unset (pinned image 2.2.3, port 8080, uid 2002) and with overrides set (image, port, uid/gid, models dir); both renders pass `docker compose config` | Defaults and overrides render as expected |
| 12 | semaphore template render with hooks unset (pinned defaults incl. postgres:19 + version-root mount) and with overrides set (image, UI port); both renders pass `docker compose config` | Defaults and overrides render as expected |

Handover logic (swap script and gating) was verified against a throwaway
busybox stack: healthy promote, unhealthy rollback, no-change skip, known-bad
hard-error, and a bad-tag pull failing before any handover. The unit install
and oneshot trigger need root and are exercised on a real self-update.

Docker-in-docker note: docker-ce 29's containerd/overlayfs snapshotter
cannot nest inside the test container, so the test dockerd runs with
`--storage-driver=vfs` (real hosts use overlay2).

Run it locally with `bash tests/docker_compose/run-test.sh` (needs only
docker and ansible; it runs in CI).
