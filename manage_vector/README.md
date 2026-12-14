# manage_vector

Installeert en configureert [Vector](https://vector.dev) op alle homelab-hosts
(stuur logbestanden/journald/docker-logs naar VictoriaLogs op `oss01.itty.nl`).

## GPG-sleutel van de Vector-repo (fix, dec 2026)

`apt.vector.dev` is vanaf okt 2026 niet langer signaturen met de Datadog-
sleutels maar met de eigen **"Vector Package Signing (COSE)"**-sleutel
(fingerprint `FBC83025C7F26E39DBCCDCD9ED518768DAA61968`, signing keyid
`3C9F4A9B1ACBAD72`, geldig tot 2031; zie https://setup.vector.dev).

De playbook gebruikte eerder:

1. de **Datadog**-sleutel-URLs (`keys.datadoghq.com/DATADOG_*`) — per ongeluk
   overgenomen van een Datadog-repo-playbook; en
2. `creates:` op de dearmor-taak, waardoor de keyring **nooit** ververst
   werd.

Gevolg op de hosts:

```
Err:6 https://apt.vector.dev stable InRelease
  Sub-process /usr/bin/sqv returned an error code (1), error message is:
  Missing key E49714E41E4A57313AACFC333C9F4A9B1ACBAD72, which is needed to
  verify signature.
Error: The repository 'https://apt.vector.dev stable InRelease' is no longer signed.
```

De fix:

- downloads de Vector COSE-sleutel van
  `https://install.datadoghq.com/vector/keys/vector-packages.asc` en
  **verifieert de fingerprint** vóór installatie (abort bij afwijking);
- dearmor draait opnieuw zodra de sleutel inhoudelijk wijzigt of de keyring
  ontbreekt (geen `creates:` meer) — rotaties/verloop genezen zichzelf;
- verwijdert eerst het verouderde `vector.list`-definitiebestand (alleen als
  het nog naar het oude keyring-pad verwijst — `apt_repository` voegt
  anders een conflicterende Signed-By-regel toe), dan de verouderde
  Datadog-keyring (`datadog-archive-keyring.gpg`);
- yum/RHEL-sectie gebruikt dezelfde Vector-sleutel-URL.

Na een playbook-run is `apt update` weer schoon en blijft de playbook
idempotent (`changed=0` bij herhaalde runs).

## Getest (docker)

2026-12-14: end-to-end in een `debian:trixie`-dockercontainer met systemd
(PID 1), connection-plugin `community.docker.docker`:

| # | Scenario | Result |
| --- | --- | --- |
| 1 | Gebroken staat nagebootst: oude Datadog-keyring + oud `vector.list`-pad; `apt update` faalt met precies dezelfde "Missing key E49714E41E4A57313AACFC333C9F4A9B1ACBAD72"-fout als op de echte hosts | playbook-run herstelpt: nieuwe keyring + fingerprint-verificatie, oud definitiebestand vervangen, `apt update` = `Hit`, vector 0.63.0 geïnstalleerd, config gevalideerd, service `active` |
| 2 | Tweede run (idempotentie) | `changed=0` |
| 3 | Keyring handmatig verwijderd (simuleert veroudering/corruptie) | dearmor draait opnieuw via de stat-guard, run slaagt weer |

Reproduceren (vanuit de repo-root; de `docker`-pythonlibrary op de
controller is vereist voor de connection-plugin):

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

# gebroken output-staat nabootsen (oud Datadog-pad)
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

ansible-playbook -i /tmp/vector-test-inventory.yml manage_vector/main.yml
docker rm -f vector-test
```

Let op: `--cgroupns=private` laat systemd in deze Debian-image niet starten
(exit 255); `--cgroupns=host` werkt wel. `python3-apt` moet in de container
geïnstalleerd zijn zoals op de echte hosts — anders faalt de
auto-install-poging van `apt_repository` alsnog op de kapotte repo (chicken-
and-egg).