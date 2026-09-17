# Vector config improvement — task list & progress log

**Status: DEPLOYED & LIVE-VERIFIED** — branch deployed to the lab; stack01 + oss01 verified in VictoriaLogs (see "Live verification after deployment"). All 4 host variants render, pass `vector validate --no-environment`, topology-checked, runtime smoke-tested with Vector 0.57.0; playbook passes `ansible-playbook --syntax-check` and ansible-lint (production profile, 0 findings). Cron messages are additionally parsed into low-cardinality labels (`cron_user`, `cron_action`, `cron_detail`) — see "Cron message handling" below.

**2026-09-17 update (branch `fix-logging`):** root-caused and fixed the `vector.service` log flood that dominated the VictoriaLogs streams (see "The vector.service flood — root cause & fix"), added structured parsing of the pfSense-style `filterlog` CSV stream from the firewall (see "Network device logs — filterlog parsing & device findings"), and audited the explicit include list for coverage gaps + restored an explicit group-membership list in the playbook (see [vector-logging-coverage-research.md](vector-logging-coverage-research.md)). Optional follow-ups remain open (task list items 15–16, 20).

Branch: `feat/vector-improvements` (based on `main`); fixes continue on `fix-logging`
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
- [ ] 15. Decide whether to drop Vector's own logs (`unit:"vector.service"`) in `normalize_local`. **Superseded by the flood fix:** after the explicit-include fix, `vector.service` drops from ~50–76k events/day to a ~56–97 event/day baseline (startups, one-off notices) — no longer dominant. Dropping it entirely is now optional/cosmetic; one-line VRL `abort()` if wanted
- [ ] 16. Evaluate normalizing `session-*.scope` units to a stable value (each SSH session creates a new VictoriaLogs stream; pre-existing behavior, optional cleanup)
- [x] 17. Root-cause the `vector.service` flood: per-host error inventory from VictoriaLogs + Vector/glob source-code analysis → two recurring ERROR classes (glob EACCES, file-read EACCES) + one INFO class (apt hardlink fingerprint collision). See "The vector.service flood — root cause & fix"
- [x] 18. Fix the flood in the template: replace `include: /var/log/*/*.log` with an explicit per-app include list derived from 30 days of actually-collected files, plus `exclude: /var/log/apt/term.log`. All 4 variants render + validate
- [x] 19. Investigate network device logs (sw-vc, 10.26.8.1): verify syslog parsing correctness, catalog device-side oddities, and fix the one real parsing gap — unstructured `filterlog` CSV → new `parse_filterlog` transform with `fl_*` fields
- [ ] 20. Device-side follow-ups (not Vector's job; see "Network device logs" section): confirm whether `re1`'s 30 s rsh polling of sw-vc is intentional (rsh is deprecated/insecure), investigate `ge-1/0/2` link flapping on sw-vc, fix the ACME script that double-encodes its NOTICE severity into the message body
- [x] 21. Coverage audit of the explicit include list: top-level system logs are already in VL via journald (no gap, no regression — old pattern never matched them); MariaDB `/var/log/mysql` and ProFTPD `/var/log/proftpd` were tracked silently under the old pattern → added to the include list (`controls.log` excluded). See [vector-logging-coverage-research.md](vector-logging-coverage-research.md)
- [x] 22. Restore explicit group membership in the playbook: `vector_log_groups` variable + per-group `getent` check, only existing groups appended (syntax-check + lint + logic test passed)
- [x] 23. Local end-to-end test on a live host (this machine): old pattern reproduces all three error classes (23× each in 75 s as uid 1001); new config produces zero errors; events verified in VictoriaLogs and through the Grafana API
- [x] 24. Re-validate everything after the include-list update: 4 rendered variants valid, ansible-lint production 0 findings, `parse_filterlog` 50/50 on real captured events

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

### `fix-logging` changes (2026-09-17)

**`manage_vector/templates/vector.yaml.j2`:**
- **File source redesign** (`auto_discover_files` → `app_log_files`): `include: /var/log/*/*.log` replaced by an explicit per-app include list (data-derived from 30 days of collected files per host, plus MariaDB/ProFTPD which were tracked silently under the old pattern), because the broad pattern emits a glob EACCES ERROR for every restricted `/var/log/<dir>` on every scan cycle and exclude patterns cannot stop that (verified in Vector/glob source). `exclude: /var/log/apt/term.log` stops the apt hardlink fingerprint INFO flood; `exclude: /var/log/proftpd/controls.log` stops the unreadable-control-log file-read flood. Details: "The vector.service flood — root cause & fix" below and [vector-logging-coverage-research.md](vector-logging-coverage-research.md).
- **New `parse_filterlog` transform** (log server only, between `normalize_syslog` and the sink): decomposes the pfSense-style filterlog CSV message into `fl_*` fields; guarded so anything non-filterlog or malformed passes through untouched. Details: "Network device logs — filterlog parsing & device findings" below.
- Sink input rewired: `normalize_syslog` → `parse_filterlog` (log server variants only).

**`manage_vector/main.yml`:** play/task names updated to stop claiming "Auto-Discovery" (the file source now uses an explicit include list). Group membership is now driven by an explicit `vector_log_groups` variable (`www-data`, `mysql`, `zabbix`, `adm`, `docker`) with a per-group `getent` existence check — only groups that exist on the host are appended, so the list stays explicit in code while remaining safe across hosts.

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

## The vector.service flood — root cause & fix (2026-09-17)

**Symptom:** `unit:"vector.service"` dominated the VictoriaLogs streams — ~50–76k events/day per host, up to ~93% of all events on a host. Vector writes its own logs to journald, which feeds back into VL (self-feedback), so every pathological log line it generates is amplified into the very system meant to observe it.

**Live measurement (2026-09-17, 24 h window per host):**

| Host | total vector.service | "Failed to glob path" ERRORs | apt fingerprint INFOs | "Failed reading file for fingerprinting" ERRORs | benign baseline (other) |
|------|---------------------:|-----------------------------:|----------------------:|--------------------------------------------------:|------------------------:|
| zeus   | 75,694 | 25,199 | 25,199 | 25,199 | 97 |
| web01  | 75,632 | 25,192 | 25,192 | 25,192 | 56 |
| filesrv| 50,603 | 25,276 | 25,274 | 0        | 53 |
| stack01| 50,599 | 25,264 | 25,264 | 0        | 71 |
| oss01  | 50,527 | 25,216 | 25,217 | 0        | 94 |
| jellyfin| 50,505 | 25,224 | 25,225 | 0       | 56 |

(python01 was low because its Vector had just been redeployed the same day.)

Three distinct recurring message classes make up ~99.8% of the volume; each fires once per file-source scan cycle (~every 3.4 s ≈ 25.2k events/day per path):

1. **`ERROR ... Failed to glob path ... Permission denied (os error 13)`** — the include pattern `/var/log/*/*.log` makes Vector's file source re-glob `/var/log/<dir>/*.log` for *every* subdirectory of `/var/log`. Directories that are deliberately restricted produce EACCES on `read_dir`:
   - zeus: `/var/log/ceph` (kept 700 by ceph)
   - web01, filesrv, stack01, oss01: `/var/log/chrony`
   - jellyfin: `/var/log/private` (private journals; ownership not verifiable without host access — the journald source already reads all journals via its socket, so nothing is lost)
   - python01: `/var/log/forticlient` (vendor agent, root-only)
2. **`ERROR ... Failed reading file for fingerprinting ... Permission denied (os error 13) error_code="reading_fingerprint"`** — the directory *is* listable, but one specific file inside is unreadable:
   - zeus: `/var/log/lxc/lxc-monitord.log`
   - web01: `/var/log/proftpd/controls.log` (the only `.log` in that dir — no proftpd data was ever collected, so nothing is lost)
3. **`INFO ... More than one file has the same fingerprint`** — apt keeps `/var/log/apt/history.log` and `/var/log/apt/term.log` as a hardlink pair (same inode). Vector tracks one path and logs an INFO per scan cycle about the other. Confirmed on every host (~25.2k/day each).

The benign baseline (56–97 events/day) is startup/shutdown messages, docker-source notices, a few transient ES-sink retry WARNs, and file-addition notices — all normal.

### Key finding: `exclude` patterns cannot stop the glob errors

The first fix attempt was to keep `/var/log/*/*.log` and add `exclude` entries for every failing path. **That does not work**, verified in the Vector v0.58 source (`lib/file-source/src/paths_provider.rs`) and the `glob` crate v0.3.3 it uses:

- The glob iterator walks directories to expand `/var/log/*/*.log`. When `read_dir()` on a subdirectory fails with EACCES, the iterator yields an **error item for that directory** — before any candidate file path exists (`fill_todo`: `Err(e) => todo.push(Err(GlobError { path, error: e }))`).
- Vector's `paths_provider` maps every such error to the `PathGlobbingError` ERROR event **upstream of the exclude filter**. Exclude patterns are only evaluated against successfully discovered candidate files.
- Consequence: excluding `/var/log/chrony/**/*` filters nothing, because no candidate from that directory is ever produced — the EACCES ERROR fires every scan cycle regardless.

(Excludes *do* work at file level for discoverable paths — which is why they are still the right tool for the apt hardlink pair below.)

### The fix: explicit include list (config-side, no permission changes)

Since only two mechanisms can stop a directory-level EACCES — making the directory readable, or never globbing it — and the restricted directories are kept that way by their owning packages by design (loosening ceph/forticlient/private dirs would be bad security practice for marginal logging value), the fix narrows the include pattern instead:

- `auto_discover_files` → renamed **`app_log_files`**; `include: /var/log/*/*.log` replaced by an explicit list of the app directories actually in use:
  ```yaml
  include:
    - /var/log/apt/*.log
    - /var/log/mysql/*.log
    - /var/log/proftpd/*.log
    - /var/log/vzdump/*.log
    - /var/log/zabbix-agent/*.log
    - /var/log/zabbix/*.log
    - /var/log/nginx/*.log
    - /var/log/redis/*.log
    - /var/log/unattended-upgrades/*.log
    - /var/log/jellyfin/*.log
  exclude:
    - /var/log/apt/term.log          # hardlink duplicate of history.log
    - /var/log/proftpd/controls.log  # root-only, unreadable by Vector
  ```
- The list is **data-derived, not guessed**: `stats by (file) count()` over 30 days per host in VictoriaLogs shows exactly which files the file source has ever collected — all are direct children of `/var/log/<app>/`, and the union across hosts is the list above. Two directories were additionally recovered from *silent* tracking (no events, no errors under the old pattern): `/var/log/mysql` (MariaDB on web01/oss01) and `/var/log/proftpd` (web01). No currently-collected log is lost. Top-level system logs (`/var/log/syslog`, `auth.log`, …) are deliberately absent: on Debian they are journald mirrors (verified per host), so collecting them too would double-count — see [vector-logging-coverage-research.md](vector-logging-coverage-research.md).
- **A pattern for a directory that does not exist on a host is a silent no-op** (glob crate: `metadata()` fails → entry skipped, no error), so one shared list safely covers all 7 hosts.
- Restricted directories are simply never globbed → no EACCES ERRORs. If you later want e.g. ceph or chrony logs, grant Vector read access to that path on the host *and* add its directory to the include list.
- `exclude: /var/log/apt/term.log` keeps one member of the hardlink pair (the canonical `history.log`) → stops the ~25k/day fingerprint INFO flood. On hosts where Vector was previously tracking `term.log`, the next scan sees the same fingerprint under a new path and logs a **one-time** "Watched file has been renamed" INFO, then continues from its checkpoint — no data loss or duplication.
- The old `/var/log/journal/**/*` and `/var/log/installer/**/*` excludes are dead weight now (those dirs are never globbed) and were removed.

### Verification performed (2026-09-17)

1. All 4 rendered variants (logserver/client × docker/no-docker) parse as YAML and pass `vector validate --no-environment` (Vector 0.58.0 locally; deployed hosts run 0.57.0 — both accept the config).
2. Glob semantics verified against source, not just docs: Vector v0.58.0 tarball (`lib/file-source/src/paths_provider.rs`, `src/internal_events/file.rs`) + glob crate v0.3.3 (`fill_todo` in `src/lib.rs`).
3. Per-host inventory of collected files pulled from VictoriaLogs (30 d, `stats by (file) count()` per host) — the include list is that union.
4. Local runtime reproduction of EACCES-as-non-root, later completed on a live host (this machine, Vector 0.58.0, uid 1001): a test tree with an owner-`chmod 000` directory, an owner-`chmod 000` file and an apt hardlink pair reproduces all three error classes under the old pattern (23× each in 75 s) and zero errors under the new config; events verified in VictoriaLogs and via the Grafana API. See [vector-logging-coverage-research.md](vector-logging-coverage-research.md).

**Expected after deployment:** `vector.service` volume drops from ~50–76k events/day to the benign ~56–97 event/day baseline per host; glob/fingerprint/file-read errors stop entirely; all previously collected application logs keep flowing unchanged (checkpoints continue). Verify post-deploy with:
`_time:24h host:"<host>" AND unit:"vector.service" | stats count()` and the same three message-pattern counts as in the table above (all should be 0 except the baseline).

## Network device logs — filterlog parsing & device findings (2026-09-17)

Investigation of the two network devices that forward syslog to the log server (`oss01:514`): **sw-vc** (FreeBSD optical transport switch, source IP `10.26.3.6`, ~3.7k events/day) and **10.26.8.1** (FreeBSD pfSense-style firewall, public IP `31.187.237.80`, ~56k events/day).

### Parsing correctness

- Both devices: **no malformed lines** (zero events with an empty `appname`), timestamps correct (UTC). The syslog source + `normalize_syslog` handle everything they receive; `_msg` always keeps the full message text.
- sw-vc's dominant stream is `rshd` (2,880/24 h) — see device findings below. Its remaining streams (`cron`, `fpc1`, `kernel`, `rpd`, ...) are plain-text messages that need no further parsing.
- 10.26.8.1's dominant stream is **`filterlog`** (50,772/24 h ≈ 90% of all its events): pf block logs sent as a **CSV line in the message body** (pfSense "raw filter log" format). As received, each event was just `unit:"filterlog"` + an opaque CSV string — the one real parsing gap found.

### filterlog CSV layout (empirically verified against live events)

Common prefix (10 fields), then protocol-specific fields:

| idx | v4/v6 | meaning |
|----:|-------|---------|
| 0 | rule | rule number |
| 1 | subrule | subrule number |
| 2 | anchor | anchor (empty in samples) |
| 3 | tracker | tracker id |
| 4 | iface | interface (e.g. `lagg0.300`, `gif0`) |
| 5 | reason | match/nat/... |
| 6 | action | block/pass |
| 7 | direction | in/out |
| 8 | ipver | `4` or `6` |
| 9..15 | v4: tos, ecn, ttl, id, offset, flags / v6: class, flow, hoplimit, proto_text, proto_id | protocol metadata (proto text at **16** for v4, **12** for v6) |
| 16/12 | proto | `tcp`/`udp`/`icmp`/`gre`/... (case varies by device firmware: observed `tcp` and `TCP`) |
| then | length | packet length |
| +2/+3 | src, dst | source/destination address (**18/19** for v4, **15/16** for v6) |
| then | proto-specific | tcp/udp: sport, dport, ... (**20/21** for v4, **17/18** for v6); icmp: type, id; gre: datalength |

Sample (IPv4 TCP block): `1,6,,1000000103,lagg0.300,match,block,in,4,0x20,,240,1622,0,none,6,tcp,40,104.232.79.58,31.187.237.80,60000,6119,0,S,2712206561,,1024,,`

### The fix: `parse_filterlog` transform (log server only)

A new `remap` stage between `normalize_syslog` and the `to_vlogs` sink decomposes the CSV into queryable fields, **only when `appname == "filterlog"`**, and never touches `.message`:

| field | example |
|-------|---------|
| `fl_rule`, `fl_subrule`, `fl_tracker` | `1`, `6`, `1000000103` |
| `fl_iface`, `fl_reason`, `fl_action`, `fl_direction`, `fl_ipver` | `lagg0.300`, `match`, `block`, `in`, `4` |
| `fl_proto` | normalized to lowercase (`tcp`, `udp`, `icmp`, `gre`) |
| `fl_src`, `fl_dst` | `104.232.79.58`, `31.187.237.80` |
| `fl_sport`, `fl_dport` | only for tcp/udp (absent for icmp/gre) |

All accesses are length- and type-guarded, so malformed or non-filterlog lines pass through unchanged (VRL gotchas hit along the way: array index access is typed "string or undefined", so fallible calls like `downcase(parts[N])` need the two-value form `proto, err = downcase(parts[N]); if err == null { ... }`; and `?? ""` after an index access is a compile error E651).

**Verification:** 6 hand-crafted edge-case events through `vector vrl -o` (IPv4/IPv6 TCP incl. uppercase proto, ICMPv4, GRE, malformed line, non-filterlog appname) — all correct; then **end-to-end on 50 real filterlog events pulled from VictoriaLogs: 50/50 parsed, 0 unparsed** (protos tcp=45/udp=4/icmp=1; ifaces lagg0.300=48/gif0=1/lagg0.11=1; all `block`). New events in VL are queryable e.g. as `host:"10.26.8.1" AND fl_action:"block" AND fl_iface:"lagg0.300" | stats by (fl_src) count()`.

### Device-side findings (not Vector issues; for the record)

**sw-vc:**
- **`rshd` polling from `re1` every 30 s** (`root@re1 as root: cmd='ls -i /var/etc/filters/filter-define.conf'`, 2,880 events/day). rsh is deprecated and insecure (cleartext auth); confirm this management poll is intentional and consider migrating to SSH/SNMP.
- **`ge-1/0/2` link flapping:** 27 LINK_DOWN events in 7 days, the only affected port — check cable/transceiver.
- `cron` MAIL status `0x0001` failures every 5 min: no MTA configured on the device; harmless but noisy (could silence the mail command).
- `fpc1` i2c access retries and kernel `ALARM ASSERT/CLEAR`: hardware warnings from the line card — worth a glance at the chassis if they persist.

**10.26.8.1:**
- **ACME double-encoding (device script bug, still present):** events carry `severity=notice` *and* the message body starts with a literal `NOTICE ` prefix — the ACME renewal script logs through syslog with the severity word baked into the text. Fix belongs in the device's script; Vector intentionally does not strip it (would modify data).
- `php-fpm emerg` from webConfigurator admin auth: pfSense logs all webUI authentication as `emerg` by design — not an attack indicator.
- `openvpn err: tls-crypt unwrap error: packet too short` from external IPs: scanner noise on UDP 1194, normal for a public endpoint.
- `filterdns` ("Adding Action: pf table: ... host: ...", ~111/day): config-reload noise at warning severity; left unparsed (low value).
- Block traffic itself: all sampled events are `block`; top source is internal `10.26.11.20` (~1.2k/24 h on `lagg0.11`), the rest external scanners hitting the public IP — expected for a firewall log.

## Notes / follow-ups (not done on purpose)

- `hosts: all` playbook scope unchanged (existing behavior; run with `-l` as before).
- Docker detection is a one-time stat at play time: if a daemon is installed *after* the last run, re-run the playbook to pick up the source.
- Old VL events keep their raw journald labels; only new events are stripped. Queries using e.g. `_SYSTEMD_UNIT` should migrate to `unit`.
