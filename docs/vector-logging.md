# Vector logging — design & operational notes

Evergreen knowledge about the Vector → VictoriaLogs stack managed by
`roles/vector` (playbook `playbooks/manage_vector.yml`). Dated task lists and
verification logs from the original rollout live in git history
(`docs/vector-improvements.md`, `docs/vector-logging-coverage-research.md`,
both removed in the repo restructure — recoverable via `git log`).

Topology: every host runs Vector; the logserver (`vector_logserver_hostname`,
default `oss01.itty.nl`) additionally accepts syslog on :514 and forwards
everything to VictoriaLogs through the Elasticsearch sink. Hosts differ along
two axes: logserver vs client, and docker logs on/off (`vector_docker_enabled`,
`auto` by default — detected from `/var/run/docker.sock`).

## Architecture

Per-variant pipeline (all four variants render from one template):

- **journald** source → `normalize_local`: derives `unit`/`exe`/`comm` from
  `._SYSTEMD_UNIT`/`SYSLOG_IDENTIFIER`, `._EXE`, `._COMM` with `"unknown"`
  fallbacks, maps `._TRANSPORT` → `.transport`, and strips the raw journald
  internals that would become unbounded/high-cardinality VictoriaLogs labels
  (`_PID`, `_CMDLINE`, `__SEQNUM*`, `_BOOT_ID`, `_MACHINE_ID`, `_SYSTEMD_CGROUP`,
  `SYSLOG_PID`, `SYSLOG_TIMESTAMP`, …). The full message text is preserved
  verbatim in `_msg` — nothing readable is dropped, only per-event junk.
- **docker_logs** source (only when `vector_docker_enabled`) → `normalize_docker`:
  `unit = container_name`, `exe/comm = "docker"`; strips `container_id`,
  `container_created_at`, `label` (high-cardinality junk). The `source_type`
  label equals the source component name: query `source_type:"docker_logs"`,
  not `"docker"`. `auto_partial_merge: true`.
- **file** source (`app_log_files`) → `normalize_local` (file branch): `unit`
  from the path `/var/log/<app>/<file>.log` → `<app>`; `exe/comm = "file_source"`.
- **syslog** source (logserver only) → `normalize_syslog`: `unit = appname ||
  "network_device"`, `exe/comm = "network"`; defensively strips a trailing
  `:port` from `.host` (IPv4-with-port pattern only). Syslog `.host` semantics:
  message carries a hostname → `.host` = that hostname (plus a `hostname`
  field); no hostname → `.host` = peer IP. `source_ip` is always the peer IP
  without port.
- **parse_filterlog** (logserver only, between `normalize_syslog` and the
  sink): see "Network device logs" below.
- **Sink** (`to_vlogs`): VictoriaLogs Elasticsearch sink with `api_version: v8`,
  `compression: gzip`, `healthcheck.enabled: false`, and the
  `_msg_field`/`_stream_fields`/`_time_field` query params. Stream fields:
  `host,unit,exe,comm`.

**Keep the `app_log_files` component ID stable across config changes.** Renaming
a source component invalidates its checkpoints; with the default
`read_from: beginning` the new process re-reads every tracked file from offset
0 — a one-time backfill burst into VictoriaLogs (seen live: mysql error.log
lines from 2021 re-arriving). If a rename is ever unavoidable, set
`read_from: end` explicitly.

## File source: explicit include list

The file source uses an explicit per-app include list, **not**
`include: /var/log/*/*.log`:

- The broad pattern makes Vector re-glob `/var/log/<dir>/*.log` for *every*
  subdirectory of `/var/log` on every scan cycle. Restricted directories
  (`/var/log/ceph`, `/var/log/chrony`, `/var/log/forticlient`, …) produce a
  glob EACCES ERROR per directory per cycle (~25k/day each), amplified by
  Vector's self-feedback loop (Vector logs to journald → journald feeds
  VictoriaLogs).
- **`exclude` patterns cannot stop directory-level glob errors.** Verified in
  the Vector file-source and glob-crate source: when `read_dir()` fails with
  EACCES the iterator yields an error item *before any candidate file path
  exists*, and the error event is emitted upstream of the exclude filter.
  Excludes only work at file level for successfully discovered paths.
- The list is **data-derived, not guessed**: `stats by (file) count()` over 30
  days per host in VictoriaLogs shows exactly which files were ever collected.
  A pattern for a directory that does not exist on a host is a silent no-op
  (the glob crate skips entries whose `metadata()` fails), so one shared list
  safely covers all hosts.
- Excludes in use: `/var/log/apt/term.log` (hardlink duplicate of
  `history.log` — same inode; without the exclude Vector logs a
  "More than one file has the same fingerprint" INFO per cycle) and
  `/var/log/proftpd/controls.log` (root-only, unreadable — file-level exclude
  works here because the file *is* discovered).
- **Top-level system logs are deliberately absent**: on Debian,
  `/var/log/syslog`, `auth.log`, `kern.log`, … are rsyslog mirrors of what
  journald already sends (verified per host via `SYSLOG_IDENTIFIER` events
  carrying `source_type:"journald"`); adding them would double-count. A
  RHEL-style host would be different (`/var/log/messages`, `/var/log/secure`
  do *not* reach journald there) and would need its own entries.
- `/var/log/mysql` (MariaDB) and `/var/log/proftpd` were tracked *silently*
  under the old pattern (no events, no errors — an unreadable dir would have
  errored ~25k/day, its absence proves readability) and were added when the
  list was narrowed. `/var/log/samba` was added as a safe no-op; see the
  open items below for the per-client filename caveat.
- Checked but intentionally **not** added: `/var/ossec/logs` (Wazuh agent,
  outside `/var/log`, root-only), `/var/log/lxc` (only an unreadable
  `lxc-monitord.log` known; no active container logs in 30 days). Revisit if
  either becomes important.

To add a restricted directory later: grant the `vector` user read access on
the host *and* add the directory to the include list.

## Cron message parsing

Cron messages are parsed into low-cardinality labels so job data is queryable
without full-text search: `cron_user`, `cron_action`, `cron_detail` (e.g.
`(www-data) CMD (php8.3 -f .../cron.php)` → `cron_user:"www-data"`,
`cron_action:"CMD"`, `cron_detail:"php8.3 -f .../cron.php"`). Observed values:
users `www-data`, `*system*`, `*system*vzdump`, `CRON`; actions `CMD`,
`RELOAD`, `INFO`.

Implementation notes (learned live):

- Gated on case-insensitive `SYSLOG_IDENTIFIER == "cron"` — journald sends
  uppercase `CRON`, so an exact `== "cron"` match never fires in production
  (found during live verification: 0 labeled events). Use
  `downcase(string(.SYSLOG_IDENTIFIER) ?? "") == "cron"`.
- The `CRON[pid]:` prefix only exists in rendered syslog lines, not in
  journald's `MESSAGE` — match the bare `(user) ACTION (detail)` shape.
- PAM lines logged by cron (`pam_unix(cron:session): ...`) carry
  `SYSLOG_IDENTIFIER=CRON` but do not match the job regex → correctly left
  unlabeled. Non-matching messages pass through untouched (guarded regex,
  no errors).
- Only *new* events get the labels; existing VictoriaLogs events keep their
  old shape. Queries using raw journald labels (`_SYSTEMD_UNIT`, …) should
  migrate to `unit`.

## Network device logs (logserver)

Two devices forward syslog to the logserver: **sw-vc** (FreeBSD optical
transport switch) and the pfSense-style firewall. Both send clean syslog
(no malformed lines, correct UTC timestamps). The firewall's dominant stream
(~90% of its events) is **filterlog**: pf block logs sent as a CSV line in
the message body (pfSense "raw filter log" format).

`parse_filterlog` (logserver only) decomposes the CSV into `fl_*` fields —
`fl_rule`, `fl_subrule`, `fl_tracker`, `fl_iface`, `fl_reason`, `fl_action`,
`fl_direction`, `fl_ipver`, `fl_proto` (lowercased), `fl_src`, `fl_dst`,
`fl_sport`/`fl_dport` (tcp/udp only) — and never touches `.message`. It runs
only when `appname == "filterlog"`; anything malformed passes through
unchanged (verified on 50/50 real captured events).

CSV layout (empirically verified; common prefix of 10 fields, then
protocol-specific):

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
| 16/12 | proto | `tcp`/`udp`/`icmp`/`gre`/... (case varies by firmware) |
| then | length | packet length |
| +2/+3 | src, dst | source/destination address (**18/19** for v4, **15/16** for v6) |
| then | proto-specific | tcp/udp: sport, dport (**20/21** v4, **17/18** v6); icmp: type, id; gre: datalength |

Example query: `host:"<fw>" AND fl_action:"block" AND fl_iface:"lagg0.300" | stats by (fl_src) count()`.

Device-side findings (not Vector's job; for the record):

- sw-vc: `rshd` polled by `re1` every 30 s (~2.9k events/day; rsh is
  deprecated/cleartext — confirm the poll is intentional, consider
  SSH/SNMP); `ge-1/0/2` link flapping (27 LINK_DOWN in 7 days — check
  cable/transceiver); `cron` MAIL status `0x0001` failures every 5 min (no
  MTA on the device; harmless noise); `fpc1` i2c retries + kernel
  `ALARM ASSERT/CLEAR` (line-card hardware warnings).
- firewall: the ACME renewal script double-encodes its severity (message body
  starts with a literal `NOTICE ` while `severity=notice` — fix belongs in
  the device script; Vector intentionally does not rewrite data); `php-fpm
  emerg` from webConfigurator auth is pfSense's by-design logging, not an
  attack indicator; `openvpn tls-crypt unwrap error: packet too short` from
  external IPs is scanner noise on UDP 1194; `filterdns` table-reload notices
  are low-value noise. Sampled blocks are all internal or external scanners —
  expected for a firewall log.

## VRL semantics (empirically verified with the `vector vrl` CLI)

| Behavior | Result |
|----------|--------|
| Out-of-bounds list index (`parts[3]` on short list) | Returns `undefined`, **not** an error |
| `p != ""` when `p` is undefined | Evaluates to **TRUE** → always length-guard before comparing |
| String length function | `length()` — `len()` does not exist |
| Ternary operator | Does not exist; use if/else statements |
| `for` loops / dynamic key iteration | Not possible (`for` is reserved, no dynamic `.[k]`) → field stripping must be an explicit `del` list |
| Deleting fields | `del(."field_name")` (dot before quotes); safe on absent fields (no-op) |
| Fallible functions | Must be handled at compile time: `m = parse_regex(...) ?? null`, `h = string(.x) ?? ""`; a possibly-failing expression as an argument is a compile error (E630). Array index access is typed "string or undefined", so `downcase(parts[N])` needs the two-value form `proto, err = downcase(parts[N]); if err == null { ... }`; `?? ""` after an index access is a compile error (E651) |
| Type narrowing | The compiler does **not** narrow types through runtime conditions — avoid calling fallible functions on values that came from a guarded index |
| Remap error policy (default) | VRL error at runtime → event passes through **unchanged** (partial changes discarded); `drop_on_error: true` drops instead; `drop_on_abort` defaults to true |
| Regex literals | Must be single-quoted `r'...'`. Double-quoted `r"..."` is not raw: backslash escapes are compile errors (E209). `parse_regex()` requires the regex *type* |
| `??` vs comparison precedence | `a ?? b == c` parses as `a ?? (b == c)` → union type, E102. Parenthesize: `(a ?? b) == c` |
| Optional regex groups | Compile fine; yield null at runtime when absent; field access on the match object after a `!= null` check compiles (no narrowing problem there) |

## Playbook notes (roles/vector)

- **`getent` exits rc=2 whenever any requested group name is missing** (it
  still prints the ones found). The role therefore checks each group from
  `vector_log_groups` separately and appends only the existing ones — a
  single multi-name `getent` call would fail the play on any host missing
  e.g. `mysql` or `docker`.
- **Validation task**: `vector validate --no-environment` runs after the
  template and before the restart — it fails the run on config/VRL errors
  instead of leaving Vector broken. `--no-environment` is required so
  validation does not try to bind :514 while the service is running.
- **Docker detection is a one-time stat at play time**: if a daemon is
  installed after the last run, re-run the playbook to pick up the source.
- `apt_repository` is kept (a deprecation notice exists on very recent
  ansible-core) to avoid breaking older Ansible versions.
- Kernel-stream events carry `exe/comm = unknown` by design (kernel messages
  have no `_EXE`/`_COMM`); `unit=kernel` comes from `SYSLOG_IDENTIFIER`.
- The play is `hosts: all` with `ignore_unreachable: true` — powered-off
  hosts are ignored, not failed (fact guards in the tasks keep undefined
  facts from failing controller-side).

## Verification

Local reproduction of the production error classes (method used to prove the
include-list fix): build a test tree with one `chmod 000` directory, one
`chmod 000` file inside a listable directory, and an apt-style hardlink pair;
run Vector as an unprivileged user with the old pattern → all three error
classes reproduce (~23× each in 75 s); with the new config → zero errors.
Events verified in VictoriaLogs and through the Grafana datasource proxy.

Post-deploy checks per host (expect the first to drop from ~50k/day to a
~50–100/day baseline, the rest to 0):

```
_time:24h host:"<host>" AND unit:"vector.service" | stats count()
_time:24h host:"<host>" AND "Failed to glob path" | stats count()
_time:24h host:"<host>" AND "More than one file has the same fingerprint" | stats count()
_time:24h host:"<host>" AND "Failed reading file for fingerprinting" | stats count()
_time:7d  host:"<host>" AND unit:"mysql" | stats count()          # MariaDB log collected
```

Grafana/VictoriaLogs access notes:

- No credentials are stored in this repo or its history. Queries run through
  the Grafana datasource proxy (`/api/ds/query`); the VictoriaLogs datasource
  uid is `PD775F2863313E6C7` (type `victoriametrics-logs-datasource`). The
  plugin expects the log query in `expr`.
- Wildcard values inside a field match (e.g. `file:"/tmp/vtest/*"`) return
  nothing through this datasource — use exact values or full-text matches.

## Open items

- Optionally drop Vector's own logs (`unit:"vector.service"`) in
  `normalize_local` (one-line VRL `abort()`). Since the include-list fix this
  is ~50–100 events/day of baseline — cosmetic, not urgent.
- `session-*.scope` units create one VictoriaLogs stream per SSH login
  (pre-existing behavior inherited from `_SYSTEMD_UNIT`); normalizing them to
  a stable value is optional cleanup.
- Samba on filesrv: if smbd is configured with per-client logs
  (`log file = /var/log/samba/log.%m` → files like `log.david` without a
  `.log` extension), the `*.log` include pattern will not match them — check
  `ls -la /var/log/samba` and widen the pattern (e.g. `/var/log/samba/log.*`)
  if so. If smbd logs to syslog instead, journald already captures it.
- Device-side follow-ups listed under "Network device logs" (rsh polling,
  link flapping, ACME script severity double-encoding).
