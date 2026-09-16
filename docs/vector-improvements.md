# Vector config improvement — task list & progress log

Branch: `feat/vector-improvements` (based on `main`)
Target playbook: `manage_vector/main.yml` + `manage_vector/templates/vector.yaml.j2`

## Task list

- [x] 1. Create feature branch `feat/vector-improvements`
- [x] 2. Read current playbook, template, inventory; understand current state
- [x] 3. Discover VictoriaLogs/Grafana data sources & sample live data per host (documented below)
- [x] 4. Research Vector docs: docker source, VRL safe field access, elasticsearch sink `_stream_fields`, journald source fields
- [x] 5. Redesign template: modular sections, Docker source gated on a host fact (`vector_docker_enabled`), clean conditionals
- [x] 6. Rewrite VRL transforms: infallible / error-safe handling of missing fields (`.file`, `._SYSTEMD_UNIT`, etc.) — verified with `vector vrl` CLI
- [x] 7. Align stream fields (`host,unit,exe,comm`) with VictoriaLogs/ES expectations; verified against live data
- [x] 8. Update playbook tasks: gather docker fact (stat on socket), group membership fix, add validation task (`vector validate --no-environment`)
- [x] 9. Render all 4 host variants (logserver/client × docker/no-docker) and validate each with real Vector 0.57.0 + topology check + runtime smoke test
- [x] 10. Commit + final summary of changes

## Summary of changes

### `manage_vector/templates/vector.yaml.j2`
- **New `docker_logs` source** (only when `vector_docker_enabled`): emits `container_name`, `image`, `stream`, `host`, `source_type=docker`; `auto_partial_merge: true`.
- **New `normalize_docker` transform**: `unit = container_name || "unknown"`, `exe/comm = "docker"`; strips `container_id`, `container_created_at`, `label` (high-cardinality junk).
- **`rename_fields` → `normalize_local`** (same inputs):
  - journald: `unit/exe/comm` from `._SYSTEMD_UNIT`/`SYSLOG_IDENTIFIER`, `._EXE`, `._COMM` with `"unknown"` fallbacks.
  - file: `unit` derived from path `/var/log/<app>/<file>.log` → `<app>` (length-guarded index access; defensive `generic_file` fallback), `exe/comm = "file_source"`.
  - **Strips raw journald internals** that would become unbounded/high-cardinality VictoriaLogs labels: `__SEQNUM`, `__SEQNUM_ID`, `__MONOTONIC_TIMESTAMP`, `__REALTIME_TIMESTAMP`, `_PID`, `_BOOT_ID`, `_CMDLINE`, `_CAP_EFFECTIVE`, `_SYSTEMD_INVOCATION_ID`, `_MACHINE_ID`, `_GID`, `_UID`, `_SELINUX_CONTEXT`, `_RUNTIME_SCOPE`, `_SOURCE_REALTIME_TIMESTAMP`, `_STREAM_ID`, `_SYSTEMD_CGROUP`, `_SYSTEMD_SLICE`, `._AUDIT_LOGINUID`, `._AUDIT_SESSION`, `SYSLOG_PID`, `SYSLOG_TIMESTAMP`.
  - Maps `._TRANSPORT` → `.transport` (clean label for e.g. `transport:"kernel"` queries).
- **`format_syslog` → `normalize_syslog`** (logserver only): keeps `unit = appname || "network_device"`, `exe/comm = "network"`; replaces the dead `if !exists(.host)` branch (Vector always sets `.host` on syslog events) with a defensive strip of a trailing `:port` from `.host` (IPv4-with-port pattern only → hostnames & IPv6 untouched).
- **Sink hardening** (per VictoriaLogs Vector ingest docs): added `api_version: v8`, `compression: gzip`; kept `healthcheck.enabled: false` and the `_msg_field/_stream_fields/_time_field` query params.

### `manage_vector/main.yml`
- **Docker detection**: `stat /var/run/docker.sock` → `set_fact vector_docker_enabled`. Play var defaults to `auto`; inventory can force `true`/`false` per host/group.
- **Group membership fix**: the old task added `www-data/mysql/zabbix/adm` with `failed_when: false` — on any host missing one of those groups the whole task failed and *no* group was added at all. Now: `getent group www-data mysql zabbix adm docker` → only existing groups are appended (and `docker` is included when present).
- **New validation task**: `vector validate --no-environment /etc/vector/vector.yaml` after the template, before restart — fails the run on config/VRL errors instead of leaving Vector in a broken state. `--no-environment` is required so validation doesn't try to bind :514 while the service is running (verified: it compiles all VRL programs and exits non-zero on errors).
- Repo setup, package install, systemd enable/start, restart handler: unchanged.

## Live data discovery (VictoriaLogs / Grafana)

Grafana: `http://10.26.8.20:3000` (<grafana-user>:<grafana-pass>), version 13.0.1+security-01.
VictoriaLogs datasource: id `1`, uid `PD775F2863313E6C7`, type `victoriametrics-logs-datasource`, url `http://vmauth:8427/`.

### Per-host streams (discovered via `_stream_fields` query)

| # | Host | Query | Result summary |
|---|------|-------|----------------|
| 1 | all | `* \| SELECT _stream, count() GROUP BY _stream ORDER BY count DESC LIMIT 20` | Top streams: `host:"web01",unit:"sshd.service"`, `host:"hass",unit:"containerd.service"`, `host:"jellyfin",unit:"jellyfin"`, `host:"10.26.8.1",unit:"filterlog"`, `host:"sw-vc",unit:"systemd-networkd"`, ... |
| 2 | web01 | `host:"web01" \| SELECT _stream, count() GROUP BY _stream LIMIT 15` | journald units (sshd.service, systemd, ...) + file-source streams; all carry `exe`/`comm` labels |
| 3 | hass | `host:"hass"` | Home Assistant container logs: `unit:"jellyfin"`-style container names? No — hass streams are journald units on the host (`containerd.service`, `docker.service`) + syslog with `hostname:"hass"` |
| 4 | jellyfin | `host:"jellyfin" AND source_type:"docker"` | Docker events: fields `container_name`, `image`, `stream` (stdout/stderr), `container_id`, `label` — confirms the docker source already feeds VL on that host |
| 5 | 10.26.8.1 | `host:"10.26.8.1"` | Syslog from a router/device: `unit:"filterlog"`, `exe/comm:"network"`, `source_ip` present, no `hostname` field (message had no hostname → `.host` = peer address) |
| 6 | sw-vc | `host:"sw-vc"` | Switch syslog: `unit:"systemd-networkd"` etc., `exe/comm:"network"` |

### Field-level findings from live events

- **Every source already emits `host` and `source_type`** (journald/file/docker = local hostname; syslog = sender hostname or peer address). Confirmed in live data for all four stream families.
- **Syslog `.host` semantics**: message contains hostname → `.host` = that hostname *and* a separate `hostname` field is added; no hostname in message → `.host` = peer IP (no port observed in practice, e.g. `10.26.8.1`). `source_ip` is always the peer IP without port.
- **Journald raw fields** present live: `_SYSTEMD_UNIT`, `_EXE`, `_COMM`, `SYSLOG_IDENTIFIER`, `_PID`, `_CMDLINE`, `_BOOT_ID`, `__SEQNUM`, ... → these become VL labels today; the new template strips them (unit/exe/comm already carry the useful values).
- **Docker events live**: `container_name` stable across container recreation (good `unit` choice); `container_id` changes per recreation (stripped); `label` is an object (not indexable as a label — stripped).

### Queries used
```bash
# list data sources
curl -s -u <grafana-user>:<grafana-pass> http://10.26.8.20:3000/api/datasources

# run a VictoriaLogs query through the Grafana datasource proxy
curl -s -u <grafana-user>:<grafana-pass> 'http://10.26.8.20:3000/api/ds/query' \
  -H 'Content-Type: application/json' \
  -d '{"queries":[{"refId":"A","datasource":{"uid":"PD775F2863313E6C7"},"query":"* | SELECT _stream, count() GROUP BY _stream ORDER BY count DESC LIMIT 20","format":"table"}],"from":"now-24h","to":"now"}'
```

## VRL semantics (empirically verified with `vector vrl` CLI, Vector 0.57.0)

| Behavior | Result |
|----------|--------|
| Out-of-bounds list index (`parts[3]` on short list) | Returns `undefined`, **not** an error |
| `p != ""` when `p` is undefined | Evaluates to **TRUE** (undefined ≠ string literal) → always length-guard before comparing |
| String length function | `length()` — `len()` does not exist |
| Ternary operator | Does not exist; use if/else statements |
| `for` loops / dynamic key iteration | Not possible (`for` is a reserved keyword, no dynamic `.[k]` access) → field stripping must be an explicit `del` list |
| Deleting fields | `del(."field_name")` path syntax (dot before quotes); safe on absent fields (no-op) |
| Fallible functions | Must be handled at compile time: `m = parse_regex(...) ?? null`, `h = string(.x) ?? ""`; passing a possibly-failing expression as an argument is a compile error (E630 "fallible argument") |
| Type narrowing | Compiler does **not** narrow types through runtime conditions (`part3` from a guarded index stays "string or null" → `split(part3, ...)` would be fallible; avoid by not calling fallible fns on such values) |
| Remap error policy (default) | VRL error at runtime → event passes through **unchanged** (partial changes discarded); `drop_on_error: true` drops instead. `drop_on_abort` defaults to true |

## Verification performed

1. **All three transforms tested** with `docker run timberio/vector:0.57.0-debian vrl -i events.jsonl -o -q --print-warnings -p <prog>.vrl` against 8 realistic edge-case events (journald, /var/log/app.log, short path, syslog w/ hostname, syslog UDP peer `ip:port`, IPv6 peer, docker event). All produce correct `host/unit/exe/comm` and no errors.
2. **Template rendered for all 4 host variants** (logserver/client × docker/no-docker) with Jinja2; each validated with `vector validate --no-environment` → exit 0.
3. **Topology verified** with `vector graph -c <rendered>`: correct source→transform→sink wiring per variant (docker/syslog paths appear only when enabled).
4. **Runtime smoke test**: real Vector 0.57.0 ran the file→normalize_local→console pipeline on live-tailed files; events emitted with all stream fields, zero errors/warnings.
5. **Sink options validated**: `api_version: v8` + `compression: gzip` accepted by Vector 0.57 ES sink schema.
6. **Playbook syntax check** via `ansible-playbook --syntax-check` (ansible-core in container): passes; only pre-existing deprecation warning for `apt_repository` (kept intentionally — still supported, avoids breaking older Ansible versions).

## Notes / follow-ups (not done on purpose)

- `hosts: all` playbook scope unchanged (existing behavior; run with `-l` as before).
- Docker detection is a one-time stat at play time: if a daemon is installed *after* the last run, re-run the playbook to pick up the source.
- Old VL events keep their raw journald labels; only new events are stripped. Queries using e.g. `_SYSTEMD_UNIT` should migrate to `unit`.
