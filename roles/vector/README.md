# manage_vector

Installs and configures [Vector](https://vector.dev) on all homelab hosts
(forwards log files/journald/docker logs to VictoriaLogs on `oss01.itty.nl`).

## GPG key of the Vector repo (fix, Dec 2026)

Since Oct 2026 `apt.vector.dev` no longer signs with the Datadog keys but
with its own **"Vector Package Signing (COSE)"** key (fingerprint
`FBC83025C7F26E39DBCCDCD9ED518768DAA61968`, signing keyid `3C9F4A9B1ACBAD72`,
valid until 2031; see https://setup.vector.dev).

The playbook previously used:

1. the **Datadog** key URLs (`keys.datadoghq.com/DATADOG_*`) — picked up by
   mistake from a Datadog-repo playbook; and
2. `creates:` on the de-armor task, which meant the keyring was **never**
   refreshed.

Result on the hosts:

```
Err:6 https://apt.vector.dev stable InRelease
  Sub-process /usr/bin/sqv returned an error code (1), error message is:
  Missing key E49714E41E4A57313AACFC333C9F4A9B1ACBAD72, which is needed to
  verify signature.
Error: The repository 'https://apt.vector.dev stable InRelease' is no longer signed.
```

The fix:

- downloads the Vector COSE key from
  `https://install.datadoghq.com/vector/keys/vector-packages.asc` and
  **verifies the fingerprint** before installing (aborts on mismatch);
- de-armor runs again as soon as the key content changes or the keyring is
  missing (no more `creates:`) — rotations/expiry heal themselves;
- removes the stale `vector.list` definition file first (only while it still
  points at the old keyring path — `apt_repository` would otherwise append a
  conflicting Signed-By line), then the stale Datadog keyring
  (`datadog-archive-keyring.gpg`);
- the yum/RHEL section uses the same Vector key URL.

After a playbook run `apt update` is clean again and the playbook stays
idempotent (`changed=0` on repeated runs).

## Tested (docker)

2026-12-14: end-to-end in a `debian:trixie` docker container with systemd
(PID 1), connection plugin `community.docker.docker`:

| # | Scenario | Result |
| --- | --- | --- |
| 1 | Reproduced the broken state: old Datadog keyring + old `vector.list` path; `apt update` fails with exactly the same "Missing key E49714E41E4A57313AACFC333C9F4A9B1ACBAD72" error as on the real hosts | playbook run repairs it: new keyring + fingerprint verification, old definition file replaced, `apt update` = `Hit`, vector 0.63.0 installed, config validated, service `active` |
| 2 | Second run (idempotency) | `changed=0` |
| 3 | Keyring removed by hand (simulates expiry/corruption) | de-armor runs again via the stat guard, run succeeds again |

Reproducing (from the repo root; the `docker` python library on the
controller is required for the connection plugin):

```
docker build -t vector-test-img -f - . <<'EOF'
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    systemd systemd-sysv python3 sudo curl gnupg procps iproute2 ca-certificates kmod \
    && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
EOF

docker run -d --name vector-test --privileged --cgroupns=host \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /tmp \
  -e container=docker vector-test-img
sleep 8

# reproduce the broken output state (old Datadog path)
docker exec vector-test bash -c '
  curl -s https://keys.datadoghq.com/DATADOG_APT_KEY_CURRENT.public -o /tmp/dd.pub
  gpg --batch --yes --dearmor -o /usr/share/keyrings/datadog-archive-keyring.gpg /tmp/dd.pub
  echo "deb [signed-by=/usr/share/keyrings/datadog-archive-keyring.gpg] https://apt.vector.dev stable vector-0" \
    > /etc/apt/sources.list.d/vector.list
  apt-get install -y -qq python3-apt'

cat > /tmp/vector-test-inventory.yml <<'EOF'
all:
  hosts:
    vector-test:
      ansible_connection: community.docker.docker
      ansible_host: vector-test
      ansible_user: root
EOF

ansible-playbook -i /tmp/vector-test-inventory.yml playbooks/manage_vector.yml
docker rm -f vector-test
```

Note: `--cgroupns=private` prevents systemd from starting in this Debian
image (exit 255); `--cgroupns=host` works. `python3-apt` must be installed
in the container as on the real hosts — otherwise the auto-install attempt
of `apt_repository` still fails on the broken repo (chicken-and-egg).
