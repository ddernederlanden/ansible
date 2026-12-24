#!/usr/bin/env bash
# End-to-end test for roles/docker_compose against a debian:trixie
# container: install path, deploy, idempotency, secret handling, absent.
# Used by .github/workflows/ci.yml; runnable locally (needs docker).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONTAINER="ct-compose-ci"
NETWORK="ct-net-ci"
TEST_PORT=18080
WORKDIR="$(mktemp -d)"

cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

# Dummy secret source, as Semaphore would provide it.
export TEST_SECRET_B64
TEST_SECRET_B64="$(printf 'ci-dummy-credentials' | base64 -w0)"

ssh-keygen -t ed25519 -f "$WORKDIR/id_ed25519" -N '' -q

docker network create "$NETWORK" >/dev/null
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
docker run -d --privileged --name "$CONTAINER" --hostname "$CONTAINER" \
  --network "$NETWORK" debian:trixie sleep infinity

# Bootstrap ssh access; the role manages docker, not this container's sshd.
docker exec "$CONTAINER" apt-get update -qq
docker exec "$CONTAINER" apt-get install -y -qq openssh-server python3 sudo procps >/dev/null
docker exec "$CONTAINER" mkdir -p /root/.ssh
docker cp "$WORKDIR/id_ed25519.pub" "$CONTAINER:/root/.ssh/authorized_keys"
docker exec "$CONTAINER" sh -c \
  'chown root:root /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys'
docker exec -d "$CONTAINER" /usr/sbin/sshd

IP=""
for _ in $(seq 1 30); do
  IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CONTAINER" 2>/dev/null || true)"
  if [ -n "$IP" ]; then break; fi
  sleep 1
done
if [ -z "$IP" ]; then echo "FAIL: container got no IP"; exit 1; fi

cat > "$WORKDIR/inventory.yml" <<EOF
all:
  vars:
    ansible_managed: "Managed by Ansible (test)"
  hosts:
    ct-compose-ci:
      ansible_host: $IP
      ansible_user: root
      ansible_ssh_private_key_file: $WORKDIR/id_ed25519
      ansible_ssh_common_args: >-
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
EOF

SSH_OK=0
for _ in $(seq 1 30); do
  if ssh -i "$WORKDIR/id_ed25519" -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null "root@$IP" true 2>/dev/null; then
    SSH_OK=1
    break
  fi
  sleep 1
done
if [ "$SSH_OK" != 1 ]; then echo "FAIL: ssh never came up"; exit 1; fi

run_playbook() {
  ansible-playbook -i "$WORKDIR/inventory.yml" \
    "$REPO_ROOT/playbooks/docker_compose.yml" \
    -e "@$REPO_ROOT/tests/docker_compose/vars/test-app.yaml" \
    -e "test_app_src=$REPO_ROOT/tests/docker_compose/files/compose.yaml.j2" \
    -e "test_app_host_port=$TEST_PORT"
}

# Phase 1: exercise the install path and file rendering. The compose step
# is expected to fail here: the container has no systemd, so the role skips
# its service task and the daemon is not up yet.
run_playbook || echo "first run did not complete (expected: daemon not up yet)"

# Phase 2: start dockerd explicitly and wait for it. docker-ce's overlayfs
# snapshotter cannot nest inside this container, hence vfs.
docker exec -d "$CONTAINER" sh -c \
  'rm -f /var/run/docker.sock; exec /usr/bin/dockerd --storage-driver=vfs >/var/log/dockerd.log 2>&1'
DAEMON_OK=0
for _ in $(seq 1 60); do
  if docker exec "$CONTAINER" docker info >/dev/null 2>&1; then
    DAEMON_OK=1
    break
  fi
  sleep 1
done
if [ "$DAEMON_OK" != 1 ]; then
  echo "FAIL: dockerd never came up"
  docker exec "$CONTAINER" tail -20 /var/log/dockerd.log 2>/dev/null || true
  exit 1
fi

# Phase 3: the full run must now succeed.
if ! run_playbook; then
  echo "FAIL: playbook failed with the daemon up"
  exit 1
fi

# Idempotency: the next run must change nothing.
if ! run_playbook | grep -q "changed=0"; then
  echo "FAIL: not idempotent"
  exit 1
fi

# The app serves the bind-mounted file on the mapped port (an empty bind
# mount hides the image's default page, hence the marker) and sees the
# .env-interpolated value.
docker exec "$CONTAINER" sh -c 'echo test-app-ok > /srv/test-app/html/index.html'
if ! curl -fsS "http://$IP:$TEST_PORT/" | grep -q "test-app-ok"; then
  echo "FAIL: app not serving the bind-mounted file"
  exit 1
fi
if ! docker exec "$CONTAINER" sh -c \
    'cd /srv/test-app && docker compose exec -T web env' \
    | grep -q "TEST_ENV=test-value-from-env"; then
  echo "FAIL: container env missing the .env value"
  exit 1
fi

# Secret file: mode, owner, group and content; .env must be 0600.
if ! docker exec "$CONTAINER" stat -c '%a %U:%G' /srv/test-app/secret/token.txt \
    | grep -q '^640 root'; then
  echo "FAIL: secret file owner/mode wrong"
  exit 1
fi
if ! docker exec "$CONTAINER" cat /srv/test-app/secret/token.txt \
    | grep -q 'ci-dummy-credentials'; then
  echo "FAIL: secret file content wrong"
  exit 1
fi
if ! docker exec "$CONTAINER" stat -c '%a' /srv/test-app/.env | grep -q '^600$'; then
  echo "FAIL: .env not 0600"
  exit 1
fi

# state: absent removes the containers and keeps the project dir.
ansible-playbook -i "$WORKDIR/inventory.yml" \
  "$REPO_ROOT/playbooks/docker_compose.yml" \
  -e "@$REPO_ROOT/tests/docker_compose/vars/test-app-absent.yaml" >/dev/null
if docker exec "$CONTAINER" docker ps -a --format '{{.Names}}' | grep -q test-app; then
  echo "FAIL: containers still present after absent"
  exit 1
fi

echo "OK: docker_compose role test passed"
