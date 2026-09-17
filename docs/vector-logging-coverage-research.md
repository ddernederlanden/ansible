# Vector log-coverage audit — explicit include list & group membership (2026-09-17)

Follow-up research after the flood fix (see [vector-improvements.md](vector-improvements.md),
"The vector.service flood — root cause & fix"). Triggered by three review points:

1. Do top-level system logs (`/var/log/syslog`, `auth.log`, `kern.log`, …) get missed by the explicit include list?
2. The playbook's group-membership task looked like it grants Vector *all* groups — restore an explicit list, if possible.
3. Is `/var/log/mysql` (MariaDB `error.log`) missed by the new include list?

All hosts are Debian (the former AlmaLinux VM `awx.itty.nl` is gone; the playbook still keeps its
AlmaLinux/RHEL section harmlessly). No credentials are stored in this repo or this document —
Grafana access was used from `/tmp` only and never committed.

## Task list

- [x] 1. Determine which top-level system log files exist on Debian hosts and whether the *old* pattern ever matched them → it did not: `/var/log/*/*.log` requires a subdirectory, so top-level files were never collected by the file source (no regression possible).
- [x] 2. Verify per host that journald already carries all syslog traffic (kernel + auth), i.e. the rsyslog mirror files would be duplicates → yes on every host (evidence below).
- [x] 3. Find files that were tracked *silently* under the old pattern and would be lost by the narrowing (VL's `FileAdded` history is incomplete because Vector rate-limits those internal logs to one per callsite per 10 s) → used service-unit inventory + absence of EACCES errors as proof.
- [x] 4. Add the missing directories to the include list: `/var/log/mysql/*.log`, `/var/log/proftpd/*.log` (+ `exclude: /var/log/proftpd/controls.log`).
- [x] 5. Redesign the group-membership task: explicit `vector_log_groups` variable + per-group existence check; only existing groups are appended.
- [x] 6. Local end-to-end test on this machine (Vector 0.58.0, uid 1001): reproduce all three error classes with the old pattern; confirm zero errors with the new config; verify events in VictoriaLogs and through the Grafana API.
- [x] 7. Re-render all 4 template variants, `vector validate`, ansible syntax-check + ansible-lint (production profile), VRL end-to-end re-test of `parse_filterlog` on 50 real captured events.

## Findings

### 1. Top-level system logs: not a gap — journald already has them

On Debian, applications log to `/dev/log`, which systemd-journald owns; rsyslog reads the
journal (`imjournal`) and mirrors it to files. So `/var/log/syslog`, `/var/log/auth.log`,
`/var/log/kern.log`, `/var/log/mail.log` are *copies* of what the journald source already sends.

Evidence (VictoriaLogs, 30 days — syslog-identifier events must have `source_type:"journald"`):

| host | `SYSLOG_IDENTIFIER:"sshd"` | `SYSLOG_IDENTIFIER:"cron"` |
|---|---|---|
| zeus | 111 | 10 |
| web01 | 361 | 6 |
| filesrv | 464 | 9 |
| stack01 | 278 | 0 |
| oss01 | 473 | 2 |
| jellyfin | 221 | 27 |
| python01 | 213 | 10 |

Kernel messages reach journald directly via `/dev/kmsg` on every host. Conclusion: **do not add
top-level files to the file source** — it would double-count every system message. (If a
RHEL-style host ever returns, its `authpriv`/`cron` content does *not* reach journald and
`/var/log/messages`, `/var/log/secure`, … would need to be added for that host.)

### 2. Group membership: explicit list restored

The old task (`getent group www-data mysql zabbix adm docker` in one call) was already limited to
those names, but the explicitness lived only in a command string. It is now a documented variable
with a per-group existence check, so the intent is visible and missing groups are skipped cleanly:

```yaml
vars:
  vector_log_groups:
    - www-data   # /var/log/nginx, /var/log/apache2
    - mysql      # /var/log/mysql (MariaDB)
    - zabbix     # /var/log/zabbix, /var/log/zabbix-agent
    - adm        # dpkg.log, alternatives.log; group of /var/log/mysql on Debian
    - docker     # /var/log/docker (if present)

tasks:
  - name: Controleer welke log-groepen bestaan op deze host
    ansible.builtin.command: "getent group {{ item }}"
    loop: "{{ vector_log_groups }}"
    register: group_checks
    changed_when: false
    failed_when: false

  - name: Geef Vector leesrechten op de bestaande log-groepen
    ansible.builtin.user:
      name: vector
      groups: "{{ group_checks.results | selectattr('rc', 'equalto', 0) | map(attribute='item') | list }}"
      append: true
    when: (group_checks.results | selectattr('rc', 'equalto', 0) | list) | length > 0
```

Verified: `ansible-playbook --syntax-check` OK; ansible-lint production profile 0 findings; the
selection expression was tested with simulated `getent` results (existing groups selected in list
order, missing ones dropped, empty result → task skipped).

### 3. MariaDB & ProFTPD were silently tracked — added to the include list

- **MariaDB** runs on web01 and oss01 (`mariadb.service` units present; no other host has it).
  Debian puts its log at `/var/log/mysql/error.log` (dir `root:adm 750`, Vector is in `adm`).
  Proof it was tracked silently under the old pattern: neither host shows any glob or
  file-read EACCES error from `/var/log/mysql` in VictoriaLogs — an unreadable dir/file would
  have produced ~25k errors/day, exactly like chrony/ceph did. It simply never errored and its
  low event volume made it easy to miss. **Added: `/var/log/mysql/*.log`.**
- **ProFTPD** runs on web01; `/var/log/proftpd` is listable (the old pattern *did* discover
  `controls.log`, then failed reading it — that was one of the measured EACCES sources).
  The directory may also hold a transfer log if enabled. **Added: `/var/log/proftpd/*.log` with
  `exclude: /var/log/proftpd/controls.log`** (file-level excludes work — they are applied before
  tracking starts, so the unreadable control log is never fingerprinted).
- Checked but intentionally *not* added: `/var/log/samba` (filesrv; permissions unknown, smbd
  nearly idle — adding an unreadable dir would recreate the flood), `/var/ossec/logs`
  (Wazuh agent on web01/jellyfin; outside `/var/log`, root-only), `/var/log/lxc`
  (zeus; only `lxc-monitord.log` known, which is unreadable; no active container logs observed
  in 30 days). Revisit if any of these becomes important.

Resulting include list (10 dirs + 2 excludes) — see the template for the full commented version.

## Local end-to-end verification (this machine, Vector 0.58.0, uid 1001)

Test tree under `/tmp/vtest/var/log/` with all three failure modes built in:
`chrony/` dir `chmod 000` (unreadable even to owner), `proftpd/controls.log` file `chmod 000`,
and an apt `history.log`↔`term.log` hardlink pair.

| run | config | result (75 s) |
|---|---|---|
| A | old: `include: /tmp/vtest/var/log/*/*.log` | **23×** `Failed to glob path` (chrony), **23×** `More than one file has the same fingerprint` (apt pair), **23×** `Failed reading file for fingerprinting` (controls.log) — all three production error classes reproduced |
| B | new: explicit per-dir includes + both excludes | **0 errors of any kind**; all 4 readable files tracked (`Found new file to watch`) |

Both runs sink to the real VictoriaLogs instance; verified live:

- VictoriaLogs direct: each of the 4 readable files returned its `[SELFTEST]` marker events with
  correct `file`, `unit`, `exe`, `comm`, `host`, `source_type` fields; `term.log` (excluded) and
  `chrony` (unreadable dir) produced no events.
- Grafana API (`/api/ds/query` against the VictoriaLogs datasource, credentials kept in `/tmp`):
  exact-file query returned the 2 test lines; text-marker query returned all 8 test lines
  (4 files × 2 runs). Note: wildcard values inside a field match (e.g. `file:"/tmp/vtest/*"`)
  return nothing through this datasource — use exact values or full-text matches in queries.

`parse_filterlog` was re-verified end-to-end on the final template: 50/50 real captured filterlog
events parsed, `message` byte-identical after the transform (protos tcp=45/udp=4/icmp=1, all
`block`).

## Post-deploy verification (per host)

```
_time:24h host:"<host>" AND unit:"vector.service" | stats count()          # expect ~50–100, was 50k–76k
_time:24h host:"<host>" AND "Failed to glob path" | stats count()          # expect 0
_time:24h host:"<host>" AND "More than one file has the same fingerprint" | stats count()   # expect 0
_time:24h host:"<host>" AND "Failed reading file for fingerprinting" | stats count()        # expect 0
_time:7d  host:"web01" AND unit:"mysql" | stats count()                    # MariaDB log now collected
```

## Post-deploy verification results (2026-09-17 ~15:00 UTC)

Verified via VictoriaLogs only (no SSH access to the VMs from this machine; VL/Grafana on oss01 reachable).

**Deploy confirmed**: `Vector has started` at 10:53:58–10:54:00 UTC (= 12:54 CEST) on all 7 hosts — zeus, web01, filesrv, stack01, oss01, jellyfin, python01.

**Error classes (queries above), per host** — pre-deploy rate (per hour, 09:53–10:53) → post-deploy total (since 10:54):

| Host | glob EACCES | fingerprint dup | fingerprint read |
|---|---|---|---|
| zeus | 1,052/h → **0** | 1,052/h → **0** | 1,054/h → **0** |
| web01 | 1,046/h → **0** | 1,047/h → **0** | 1,049/h → **0** |
| filesrv | 1,048/h → **0** | 1,050/h → **0** | 1,046/h → **0** |
| stack01 | 1,047/h → **0** | 1,049/h → **0** | 1,052/h → **0** |
| oss01 | 1,052/h → **0** | 1,053/h → **0** | 1,050/h → **0** |
| jellyfin | 1,049/h → **0** | 1,050/h → **0** | 1,052/h → **0** |
| python01 | 1,047/h → **0** | 1,048/h → **0** | 1,049/h → **0** |

Pre-deploy total ≈ 50k errors/day fleet-wide; post-deploy = **0 ERROR events from `vector.service` on every host**. Remaining WARNs are all benign: startup deprecation warnings (`endpoint`, `fingerprint.strategy`), transient "too small to fingerprint" (retried next scan, file then tracked), and one auto-recovered sink retry on web01 at 14:38. No persistent sink failures.

**Live tailing confirmed post-deploy**: nginx access.log (web01 ~833/h, oss01 ~328/h), jellyfin's current daily log (`jellyfin20260917.log`), zabbix_server.log on oss01 (hourly housekeeper lines with matching timestamps), vzdump logs on zeus during backups, docker/journald sources unchanged.

### "Vanished units" — investigated, not a regression

An initial per-unit comparison suggested stack01 (zabbix/unattended-upgrades/apt), jellyfin (unattended-upgrades/apt/zabbix), web01 (mysql/apt) and oss01 (apt) stopped emitting after deploy. Root cause: **measurement artifact + one-time backfill**, not lost tracking:

1. The source component ID changed (`auto_discover_files` → `app_log_files`), invalidating all checkpoints. With default `read_from: beginning`, the new process re-read every tracked file from offset 0 at startup — a one-time duplication of historical content into VL (e.g. zeus vzdump logs, oss01 zabbix_server.log lines from Sept 15, web01 mysql error.log lines from **2021**).
2. That backfill burst landed in the final ~1 s before the old process's window closed, inflating apparent "pre-deploy rates" (stack01 zabbix_agent2.log looked like 14,613/h pre-deploy; a clean pre-window excluding the restart second = **0**).
3. The affected logs were already silent before deploy: web01 `/var/log/mysql/error.log` last written 2021-08-16 (MariaDB there is not writing to it); stack01 zabbix_agent2.log last written Sept 13 (agent only logs errors — healthy = quiet); unattended-upgrades runs daily ~06:48 local and was quiet between runs; apt history.log only writes during apt operations. Post-deploy counts match their true (low/zero) rates.

**Takeaway**: keep the `app_log_files` component ID stable across future config changes, or set `read_from: end` explicitly, to avoid re-backfilling on restarts.

## Samba logs (filesrv)

- **Where**: `/var/log/samba` on filesrv (10.26.3.5). No other host runs smbd/nmbd.
- **Was it active?** Barely. Last 30d: 4 journald events, all PAM session open/close for user `david` on **Aug 24** — nothing in the last ~3 weeks. nmbd never ran.
- **Was it ever collected by Vector?** No — zero file-source events with `unit:"samba"` in 30d, even under the old broad glob. Also zero "Failed to glob path" errors for that path (only `/var/log/chrony` errored on filesrv), so the directory either doesn't exist or is already readable by vector — adding it cannot cause an EACCES flood.
- **Change made**: added `/var/log/samba/*.log` to the shared include list in `manage_vector/templates/vector.yaml.j2` (safe no-op if the dir/files are absent).
- **Open item (needs one command on filesrv)**: `ls -la /var/log/samba`. If smbd is configured with per-client logs (`log file = /var/log/samba/log.%m` → files like `log.david`, no `.log` extension), the `*.log` pattern won't match them and the include should be widened (e.g. `/var/log/samba/log.*`). If smbd logs to syslog instead, journald already captures it.
