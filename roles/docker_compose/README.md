# docker_compose

Generic, idempotent role for managing Docker Compose projects. One role for
all apps: every project is declared in the `docker_compose_projects` list
(host_vars/group_vars); per-app compose templates live in this role's
`templates/<app>/` and are only referenced from the project entry.

Deploys with `community.docker.docker_compose_v2` (the `docker compose`
CLI), never shell commands. Installs Docker from the official Docker apt
repository (Docker's own steps: remove conflicting packages, add their repo,
install `docker-ce` + plugins) when a compose project is defined on the
host; set `docker_compose_install_docker: false` where Docker is managed
elsewhere.

## Project schema

Each entry in `docker_compose_projects`:

| Key | Required | Default | Meaning |
| --- | --- | --- | --- |
| `name` | yes | - | Unique project name; also the compose project name |
| `state` | no | `present` | `present`, `absent`, `stopped`, `restarted` |
| `project_dir` | no | `<name>` | Project directory; relative values resolve under `docker_compose_projects_base`, absolute paths are used as-is (escape hatch for data that cannot be moved) |
| `compose_files` | no | `[]` | List of `{src, dest}`: compose files rendered as Jinja2 templates into `project_dir` |
| `secret_files` | no | `[]` | List of `{dest, content, owner?, group?, mode?}`: files written verbatim (defaults root:root 0600), `no_log`, `diff: false`, refused when empty |
| `env` | no | `{}` | Variables rendered into `project_dir/.env` (mode 0600, `no_log`) |
| `onepassword_secrets` | no | `[]` | List of `{item, field, env?}`: fields fetched at runtime from 1Password Connect and merged into `.env` (`env` defaults to the field label); fetched on the controller by the shared `onepassword_secrets` library role under `no_log`, empty values fail the run |
| `volumes` | no | `[]` | Host directories to create before `up` (bind-mount sources); plain path (root:root 0755) or `{path, owner?, group?, mode?}` dict for container-user-owned directories |
| `pull` | no | `missing` | Image pull policy: `missing`, `always`, `never`, `policy` |
| `recreate` | no | `auto` | Recreate policy passed to compose |
| `remove_orphans` | no | `false` | Remove containers for services not in the compose file |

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

## Conventions

- `secret_files[].dest` is relative to `project_dir` unless absolute;
  `compose_files[].src` resolves against this role's `templates/`
  directory (per-app templates live in `templates/<app>/`), and absolute
  paths work too. A developer-supplied compose file can be dropped in
  as-is (it is still templated, so `${VAR}` hooks can be added where needed
  without maintaining a fork).
- Image tags, ports, networks and named volumes are declared in the compose
  file itself; pin image tags, never track `:latest`.
- Per-app templates may expose override hooks with the pinned values as
  Jinja defaults (e.g. `frigate_image`, `frigate_ui_port`,
  `onepassword_connect_api_port`): set them in host_vars when a host needs
  a different image tag or a port that collides locally. The pin stays
  visible in the template, so bumps are reviewable template edits.
- Secrets live only in `env:` and `secret_files:` (both rendered under
  `no_log`); never in the compose files, so nothing secret is committed or
  logged. Base64 secrets arrive from Semaphore as environment variables and
  are decoded in host_vars; an empty value fails the run before anything is
  written.
- Projects can pull secrets from 1Password Connect instead of base64
  environment variables: declare `onepassword_secrets` entries
  (`{item, field, env?}`); the shared `onepassword_secrets` library role
  fetches each field on the Ansible controller (which holds
  `OP_CONNECT_TOKEN` and can reach Connect; the target hosts are firewalled
  off from it) and the values are merged into the project's `.env`,
  overriding same-named `env:` keys. Configure `onepassword_secrets_url`
  and `onepassword_secrets_vault` (group_vars); an empty value fails the
  run before anything is written.
- For container-user readability without world-readable modes, match the
  file's group to the container user's gid (e.g. 1Password Connect's
  `opuser` is gid 999) and use mode 0640.
- Projects live under `docker_compose_projects_base` by default; set
  `project_dir` to a name for a different directory there, or to an
  absolute path only for data that cannot be moved.
- Bind mounts stay direct folder mounts: they are host-readable, and
  NFS-backed paths (mounted via fstab on the host) simply appear as regular
  directories; list them under `volumes:` so the role creates the mount
  point when it is missing. Use the dict form (`{path, owner, group, mode}`)
  when a non-root container user must write to the directory (e.g. 1Password
  Connect's sqlite database, `opuser` uid/gid 999, mode 0700).
- The role only manages the `docker` service on systemd hosts; containers
  and other non-systemd setups run dockerd outside the role.

## Adopting an existing compose app

1. Copy the app's compose file into `templates/<app>/` (this role's
   templates directory), adding `${VAR}` hooks only where you want
   host-level control; pin the image tags.
2. Add a `docker_compose_projects` entry on the target host pointing at it.
3. Run `playbooks/docker_compose.yml`; move anything secret into `env:`,
   `secret_files:` or `onepassword_secrets:` (1Password Connect).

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

Docker-in-docker note: docker-ce 29 defaults to the containerd/overlayfs
snapshotter, which cannot nest inside this test container; the test docker
daemon runs with `--storage-driver=vfs` (real hosts use overlay2 normally).

The harness is committed and runs in CI (`.github/workflows/ci.yml`):

```
bash tests/docker_compose/run-test.sh
```

It boots a privileged `debian:trixie` container, runs the playbook
(install + deploy + idempotency + secret handling + absent) and asserts
the results; needs only docker and ansible on the machine.
