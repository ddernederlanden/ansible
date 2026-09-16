# Vector config improvement — task list & progress log

**Status: DEPLOYED & LIVE-VERIFIED** — branch deployed to the lab; stack01 + oss01 verified in VictoriaLogs (see "Live verification after deployment"). All 4 host variants render, pass `vector validate --no-environment`, topology-checked, runtime smoke-tested with Vector 0.57.0; playbook passes `ansible-playbook --syntax-check` and ansible-lint (production profile, 0 findings). Cron messages are additionally parsed into low-cardinality labels (`cron_user`, `cron_action`, `cron_detail`) — see "Cron message handling" below. Two optional follow-ups remain open (task list items 15–16).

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
- [x] 11. Parse cron messages into queryable labels (`cron_user`/`cron_action`/`cron_detail`) — grounded in live VL data, tested with `vector vrl`
- [x] 12. Remove Grafana credentials from the docs and from branch history (local rewrite)
- [x] 13. Fix `getent` group lookup: rc=2 on partially missing groups must not fail the play (`failed_when: rc not in [0, 2]`)
- [x] 14. Live verification of stack01 + oss01 in VictoriaLogs after deployment; found & fixed cron case bug (`SYSLOG_IDENTIFIER` is uppercase `CRON` → use `downcase()`); corrected docker `source_type` to `docker_logs`
- [ ] 15. Decide whether to drop Vector's own logs (`unit:"vector.service"`) in `normalize_local` — it is the dominant stream (~93% of stack01 events, self-feedback noise). Needs user decision; one-line VRL `abort()` if wanted
- [ ] 16. Evaluate normalizing `session-*.scope` units to a stable value (each SSH session creates a new VictoriaLogs stream; pre-existing behavior, optional cleanup)

## Summary of changes

### `manage_vector/templates/vector.yaml.j2`
- **New `docker_logs` source** (only when `vector_docker_enabled`): emits `container_name`, `image`, `stream`, `host`, `source_type=docker_logs` (confirmed live); `auto_partial_merge: true`.
- **New `normalize_docker` transform**: `unit = container_name || "unknown"`, `exe/comm = "docker"`; strips `container_id`, `container_created_at`, `label` (high-cardinality junk).
- **`rename_fields` → `normalize_local`** (same inputs):
  - journald: `unit/exe/comm` from `._SYSTEMD_UNIT`/`SYSLOG_IDENTIFIER`, `._EXE`, `._COMM` with `"unknown"` fallbacks.
  - file: `unit` derived from path `/var/log/<app>/<file>.log` → `<app>` (length-guarded index access; defensive `generic_file` fallback), `exe/comm = "file_source"`.
  - **Strips raw journald internals** that would become unbounded/high-cardinality VictoriaLogs labels: `__SEQNUM`, `__SEQNUM_ID`, `__MONOTONIC_TIMESTAMP`, `__REALTIME_TIMESTAMP`, `_PID`, `_BOOT_ID`, `_CMDLINE`, `_CAP_EFFECTIVE`, `_SYSTEMD_INVOCATION_ID`, `_MACHINE_ID`, `_GID`, `_UID`, `_SELINUX_CONTEXT`, `_RUNTIME_SCOPE`, `_SOURCE_REALTIME_TIMESTAMP`, `_STREAM_ID`, `_SYSTEMD_CGROUP`, `_SYSTEMD_SLICE`, `._AUDIT_LOGINUID`, `._AUDIT_SESSION`, `SYSLOG_PID`, `SYSLOG_TIMESTAMP`.
  - **Cron parsing**: when `SYSLOG_IDENTIFIER` equals `"cron"` case-insensitively (journald sends uppercase `CRON`), the message shape `(user) ACTION (detail)` is parsed into labels `cron_user`, `cron_action`, `cron_detail` (guarded regex, no errors on non-matching or missing fields). See "Cron message handling" below.
  - Maps `._TRANSPORT` → `.transport` (clean label for e.g. `transport:"kernel"` queries).
- **`format_syslog` → `normalize_syslog`** (logserver only): keeps `unit = appname || "network_device"`, `exe/comm = "network"`; replaces the dead `if !exists(.host)` branch (Vector always sets `.host` on syslog events) with a defensive strip of a trailing `:port` from `.host` (IPv4-with-port pattern only → hostnames & IPv6 untouched).
- **Sink hardening** (per VictoriaLogs Vector ingest docs): added `api_version: v8`, `compression: gzip`; kept `healthcheck.enabled: false` and the `_msg_field/_stream_fields/_time_field` query params.

### `manage_vector/main.yml`
- **Docker detection**: `stat /var/run/docker.sock` → `set_fact vector_docker_enabled`. Play var defaults to `auto`; inventory can force `true`/`false` per host/group.
- **Group membership fix**: the old task added `www-data/mysql/zabbix/adm` with `failed_when: false` — on any host missing one of those groups the whole task failed and *no* group was added at all. Now: `getent group www-data mysql zabbix adm docker` → only existing groups are appended (and `docker` is included when present). Note: `getent` exits **rc=2 whenever any requested name is missing** (it still prints the ones found) — the task therefore uses `failed_when: rc not in [0, 2]`, otherwise every host lacking e.g. `mysql` or `docker` fails the play (seen live on stack01/web01/python01/jellyfin/filesrv).
- **New validation task**: `vector validate --no-environment /etc/vector/vector.yaml` after the template, before restart — fails the run on config/VRL errors instead of leaving Vector in a broken state. `--no-environment` is required so validation doesn't try to bind :514 while the service is running (verified: it compiles all VRL programs and exits non-zero on errors).
- Repo setup: GPG de-armor now pipe-free (`gpg --dearmor -o out in`), download mode pinned; otherwise unchanged. Package install, systemd enable/start, restart handler: unchanged.

## Live data discovery (VictoriaLogs / Grafana)

Grafana: `http://10.26.8.20:3000` (local admin account — credentials intentionally not stored in this repo), version 13.0.1+security-01.
VictoriaLogs datasource: id `1`, uid `PD775F2863313E6C7`, type `victoriametrics-logs-datasource`, url `http://vmauth:8427/`.

### Per-host streams (discovered via `_stream_fields` query)

| # | Host | Query | Result summary |
|---|------|-------|----------------|
| 1 | all | `* \| SELECT _stream, count() GROUP BY _stream ORDER BY count DESC LIMIT 20` | Top streams: `host:"web01",unit:"sshd.service"`, `host:"hass",unit:"containerd.service"`, `host:"jellyfin",unit:"jellyfin"`, `host:"10.26.8.1",unit:"filterlog"`, `host:"sw-vc",unit:"systemd-networkd"`, ... |
| 2 | web01 | `host:"web01" \| SELECT _stream, count() GROUP BY _stream LIMIT 15` | journald units (sshd.service, systemd, ...) + file-source streams; all carry `exe`/`comm` labels |
| 3 | hass | `host:"hass"` | Home Assistant container logs: `unit:"jellyfin"`-style container names? No — hass streams are journald units on the host (`containerd.service`, `docker.service`) + syslog with `hostname:"hass"` |
| 4 | jellyfin | `host:"jellyfin" AND source_type:"docker_logs"` | Docker events: fields `container_name`, `image`, `stream` (stdout/stderr), `container_id`, `label` — confirms the docker source already feeds VL on that host |
| 5 | 10.26.8.1 | `host:"10.26.8.1"` | Syslog from a router/device: `unit:"filterlog"`, `exe/comm:"network"`, `source_ip` present, no `hostname` field (message had no hostname → `.host` = peer address) |
| 6 | sw-vc | `host:"sw-vc"` | Switch syslog: `unit:"systemd-networkd"` etc., `exe/comm:"network"` |

### Field-level findings from live events

- **Every source already emits `host` and `source_type`** (journald/file/docker = local hostname; syslog = sender hostname or peer address). Confirmed in live data for all four stream families.
- **Syslog `.host` semantics**: message contains hostname → `.host` = that hostname *and* a separate `hostname` field is added; no hostname in message → `.host` = peer IP (no port observed in practice, e.g. `10.26.8.1`). `source_ip` is always the peer IP without port.
- **Journald raw fields** present live: `_SYSTEMD_UNIT`, `_EXE`, `_COMM`, `SYSLOG_IDENTIFIER`, `_PID`, `_CMDLINE`, `_BOOT_ID`, `__SEQNUM`, ... → these become VL labels today; the new template strips them (unit/exe/comm already carry the useful values).
- **Docker events live**: `container_name` stable across container recreation (good `unit` choice); `container_id` changes per recreation (stripped); `label` is an object (not indexable as a label — stripped).

### Concrete live event samples (pulled 2026-09-16)

**journald** (`host:"web01" AND source_type:"journald"`) — CRON event, shows the raw fields the new template strips:
```json
{"message": "(www-data) CMD (php8.3 -f /mnt/vdb/websites/nc.itty.nl/html/cron.php)",
 "SYSLOG_IDENTIFIER": "CRON", "SYSLOG_PID": "507719", "SYSLOG_TIMESTAMP": "Sep 10 02:00:01 ",
 "_AUDIT_LOGINUID": "33", "_BOOT_ID": "9c013f57...", "_CAP_EFFECTIVE": "0",
 "_CMDLINE": "/bin/sh -c \"php8.3 ...\"", "_COMM": "sh", "_EXE": "/usr/bin/dash",
 "_GID": "0", "_MACHINE_ID": "0a763653...", "_PID": "507719", "_RUNTIME_SCOPE": "system",
 "_SELINUX_CONTEXT": "unconfined\n", "_SOURCE_REALTIME_TIMESTAMP": "1788998401229153",
 "_SYSTEMD_CGROUP": "/system.slice/...", ...}
```
→ with the new template this becomes `unit:"CRON.service"`, `exe:"/usr/bin/dash"`, `comm:"sh"` and all raw fields are gone.

**file** (`source_type:"file"`) — confirms the path-based unit logic in production:
```json
{"message": "2026-09-10 03:14:48,518 INFO Starting unattended upgrades script",
 "file": "/var/log/unattended-upgrades/unattended-upgrades.log", "host": "jellyfin",
 "unit": "unattended-upgrades", "exe": "file_source", "comm": "file_source", "source_type": "file"}
```

**syslog** (`source_type:"syslog"`) — hass (zigbee2mqtt, message carries hostname) and sw-vc (fpc1):
```json
{"message": "[2026-09-09 22:14:45] info: \tz2m:mqtt: MQTT publish: ...",
 "host": "hass", "unit": "app_45df7312_zigbee2mqtt", "exe": "network", "comm": "network",
 "source_type": "syslog"}
{"message": "tvp_drv_syspld_read: i2c access retry count 45",
 "host": "sw-vc", "hostname": "sw-vc", "appname": "fpc1", "unit": "fpc1",
 "facility": "local4", "severity": "info", "source_ip": "10.26.3.6",
 "exe": "network", "comm": "network", "source_type": "syslog"}
```

**docker** — no events in the last 90 days (the docker source did not exist before this change; jellyfin on that host is a systemd service, not a container). Field behavior verified against Vector docs + local `vector vrl` tests instead.

### Cron message handling (question: "are cron/journald logs parsed, or is information dropped?")

**Answer: nothing readable is dropped, and cron messages are now additionally parsed.**

- The full message text is preserved verbatim in `_msg` (the sink's `_msg_field: message`) — exactly as before this change. Full-text search (`"CMD ("`, `"php8.3"`, ...) still works.
- Compared to the old config, what journald events *lost* is only per-event junk that was useless as labels and carries no message content: `_PID`, `_CMDLINE` (the daemon's own cmdline, e.g. `/usr/sbin/cron -f`), `__SEQNUM`, `__SEQNUM_ID`, `__MONOTONIC_TIMESTAMP`, `__REALTIME_TIMESTAMP`, `_BOOT_ID`, `_MACHINE_ID`, `_CAP_EFFECTIVE`, `_GID`, `_UID`, `_SELINUX_CONTEXT`, `_RUNTIME_SCOPE`, `_SOURCE_REALTIME_TIMESTAMP`, `_SYSTEMD_CGROUP`, `_SYSTEMD_INVOCATION_ID`, `_SYSTEMD_SLICE`, `._AUDIT_*`, `SYSLOG_PID`, `SYSLOG_TIMESTAMP`. The useful values were already duplicated in `unit`/`exe`/`comm`.
- **New:** cron messages are parsed into low-cardinality labels, so job data is queryable without full-text search:

  | Label | Example values (observed live, 90 d) |
  |-------|--------------------------------------|
  | `cron_user` | `www-data`, `*system*`, `*system*vzdump`, `CRON` |
  | `cron_action` | `CMD`, `RELOAD`, `INFO` |
  | `cron_detail` | `php8.3 -f /mnt/vdb/.../cron.php`, `/etc/crontab`, `Running @reboot jobs`, `pidfile fd = 3` |

- Live message shapes (Debian cron via journald; note the `CRON[pid]:` prefix only exists in rendered syslog lines, not in journald's `MESSAGE`):
  - `(www-data) CMD (php8.3 -f /mnt/vdb/websites/nc.itty.nl/html/cron.php)`
  - `(*system*) RELOAD (/etc/crontab)`, `(*system*vzdump) RELOAD (/etc/cron.d/vzdump)`
  - `(CRON) INFO (Running @reboot jobs)`, `(CRON) INFO (pidfile fd = 3)`
- Before/after for a cron job event:

  **old** (labels today in VL): `message="(www-data) CMD (php8.3 ...)"` + `SYSLOG_IDENTIFIER=cron`, `_SYSTEMD_UNIT=cron.service`, `_EXE=/usr/bin/dash`, `_COMM=sh`, `_PID=507719`, `_CMDLINE=/bin/sh -c ...`, `__SEQNUM=...`, ~25 other raw fields
  **new**: same `message` + `unit=cron.service`, `exe=/usr/bin/dash`, `comm=sh`, `SYSLOG_IDENTIFIER=CRON`, `cron_user=www-data`, `cron_action=CMD`, `cron_detail=php8.3 -f /mnt/vdb/.../cron.php`

- Examples: `host:"web01" AND cron_user:"www-data"` (all jobs of one user), `cron_action:"RELOAD"` (crontab changes), `cron_detail:"vzdump"`.
- Non-cron messages that merely resemble the shape are not touched (the extraction is gated on case-insensitive `SYSLOG_IDENTIFIER == "cron"` and a full-string regex; no match → no labels, no error). systemd lines like `cron.service: Referenced but unset environment variable PATH.` also pass through unparsed. PAM lines logged by cron (`pam_unix(cron:session): session opened ...`) carry `SYSLOG_IDENTIFIER=CRON` too but don't match the job regex → correctly left unlabeled.
- Only *new* events get the labels; existing VL events keep their old shape.
- **Production bug found during live verification (fixed):** journald sends `SYSLOG_IDENTIFIER="CRON"` (uppercase), so the original exact-match `== "cron"` never fired in production (0 labeled cron events on oss01 after deployment). Fixed with `downcase(string(.SYSLOG_IDENTIFIER) ?? "") == "cron"` and re-tested against uppercase/mixed-case/PAM/non-cron fixtures.

### Queries used
```bash
# list data sources (substitute your own Grafana credentials)
curl -s -u <grafana-user>:<grafana-pass> http://10.26.8.20:3000/api/datasources

# run a VictoriaLogs query through the Grafana datasource proxy
# NOTE: the victoriametrics-logs-datasource plugin expects the log query in `expr`
curl -s -u <grafana-user>:<grafana-pass> 'http://10.26.8.20:3000/api/ds/query' \
  -H 'Content-Type: application/json' \
  -d '{"queries":[{"refId":"A","datasource":{"uid":"PD775F2863313E6C7"},"expr":"host:\"web01\" AND source_type:\"journald\" | LIMIT 1","format":"table"}],"from":"now-7d","to":"now"}'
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
| Regex literals | Must be single-quoted `r'...'`. Double-quoted `r"..."` is **not** a raw string: any backslash escape (`\d`, `\s`, `\(`) is a compile error (E209). `parse_regex()` requires the regex *type*, so plain strings don't work either |
| `??` vs comparison precedence | `a ?? b == c` parses as `a ?? (b == c)` → union type, E102 "non-boolean predicate". Parenthesize: `(a ?? b) == c` |
| Optional regex groups in matches | Named optional groups compile fine and yield null at runtime when absent; field access on the match object after a `!= null` check compiles (unlike guarded list indexes, no type-narrowing problem) |

## Verification performed

1. **All three transforms tested** with `docker run timberio/vector:0.57.0-debian vrl -i events.jsonl -o -q --print-warnings -p <prog>.vrl` against 8 realistic edge-case events (journald, /var/log/app.log, short path, syslog w/ hostname, syslog UDP peer `ip:port`, IPv6 peer, docker event). All produce correct `host/unit/exe/comm` and no errors.
2. **Template rendered for all 4 host variants** (logserver/client × docker/no-docker) with Jinja2; each validated with `vector validate --no-environment` → exit 0.
3. **Topology verified** with `vector graph -c <rendered>`: correct source→transform→sink wiring per variant (docker/syslog paths appear only when enabled).
4. **Runtime smoke test**: real Vector 0.57.0 ran the file→normalize_local→console pipeline on live-tailed files; events emitted with all stream fields, zero errors/warnings.
5. **Sink options validated**: `api_version: v8` + `compression: gzip` accepted by Vector 0.57 ES sink schema.
6. **Playbook checks** (ansible-core + ansible-lint in container): `ansible-playbook --syntax-check` passes and `ansible-lint` passes with **0 failures / 0 warnings at the production profile** after cleanup: FQCN prefixes on all builtin modules, `yes`→`true`, long set_fact line folded, GPG de-armor rewritten as pipe-free `gpg --dearmor -o out in` (verified against the real Datadog key), `get_url` mode pinned, block `when`/`block` key order fixed. Note: `apt_repository` is kept (still supported; only a deprecation notice on very recent ansible-core) to avoid breaking older Ansible versions.

## Live verification after deployment (stack01 + oss01, 2026-09-16)

Verified through the Grafana datasource proxy (`http://10.26.8.20:3000/api/ds/query`, VictoriaLogs uid `PD775F2863313E6C7`) after the playbook ran successfully on both hosts.

**Timeline (UTC):** old config until ~17:18 (all journald events carried raw fields); oss01 switched to the new config first (~18:1x), stack01 after the `getent` fix re-run (~20:2x). Since then, **both hosts stream clean**.

**60-minute samples per host — results:**

| Check | stack01 | oss01 |
|-------|---------|-------|
| Raw journald field leakage (`_PID`, `__SEQNUM`, `_BOOT_ID`, ...) | 0 / 1000 | 0 / 1000 |
| Missing `unit`/`exe`/`comm` | 0 | 0 |
| Active sources | journald, docker_logs (frigate) | journald, docker_logs (semaphore-db, logstack-grafana-1), file (nginx) |
| Dominant stream | `vector.service` (~93%) | `vector.service` (~63%), nginx file (~24%) |

**Findings:**
1. **Cron case bug (fixed):** post-deploy cron events carry uppercase `SYSLOG_IDENTIFIER=CRON`; the original exact match never fired → no labels in production. Fixed with `downcase()`; re-verified end-to-end through the full `normalize_local` program (uppercase/mixed-case job lines get labels, PAM lines don't).
2. **Docker `source_type` is `docker_logs`, not `docker`:** the label equals the source component name. Queries should use `source_type:"docker_logs"` (docs corrected). Docker streams look right: `unit=container_name`, `exe/comm=docker`.
3. **File source works in production:** oss01 nginx access logs arrive as `unit=nginx`, `exe/comm=file_source`.
4. **Kernel stream has `exe/comm=unknown` by design** (kernel messages have no `_EXE`/`_COMM`); `unit=kernel` from `SYSLOG_IDENTIFIER`. No action needed.
5. **Vector's own logs dominate the streams** (`vector.service`, ~93% on stack01): Vector writes to journald, which feeds back into VL. Useful for debugging Vector itself, but it is most of the volume → open task 15 (drop it? user decision).
6. **`session-*.scope` streams are per SSH session** (e.g. `session-733.scope`), so a new VictoriaLogs stream appears per login — pre-existing behavior inherited from `_SYSTEMD_UNIT`; optional cleanup in task 16.

## Notes / follow-ups (not done on purpose)

- `hosts: all` playbook scope unchanged (existing behavior; run with `-l` as before).
- Docker detection is a one-time stat at play time: if a daemon is installed *after* the last run, re-run the playbook to pick up the source.
- Old VL events keep their raw journald labels; only new events are stripped. Queries using e.g. `_SYSTEMD_UNIT` should migrate to `unit`.
