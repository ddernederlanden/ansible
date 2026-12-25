# onepassword_secrets

Library role: fetches secret fields from a 1Password Connect server and
exposes them as a fact. It has no playbook of its own; other roles include
it when they need secrets from 1Password (`docker_compose` uses it for the
`onepassword_secrets` project key).

## Usage

Declare what to fetch in `onepassword_secrets_items` and include the role;
the fetched values land in `onepassword_secrets_values` (a dict keyed by the
env name):

```yaml
# host_vars (or passed as include vars by another role, as docker_compose
# does with its per-project onepassword_secrets key)
onepassword_secrets_items:
  - item: stack01-frigate
    field: FRIGATE_RTSP_PASSWORD
  - item: stack01-immich
    field: DB_PASSWORD   # env defaults to the label, which is the var immich reads

- name: Fetch secrets from 1Password
  ansible.builtin.include_role:
    name: onepassword_secrets
```

## Declaration schema

Each entry in `onepassword_secrets_items`:

| Key | Required | Meaning |
| --- | --- | --- |
| `item` | yes | Item title in the vault |
| `field` | yes | Field label inside the item (a Secure Note body is labeled `notesPlain`) |
| `env` | no | Key the value gets in `onepassword_secrets_values`; defaults to `field` |

## Configuration

Set in group_vars (the values are not host-specific):

| Variable | Meaning |
| --- | --- |
| `onepassword_secrets_url` | Connect endpoint, reachable from the Ansible controller |
| `onepassword_secrets_vault` | Vault granted to the Connect server (name or ID) |
| `onepassword_secrets_token` | Connect token; defaults to `lookup('env', 'OP_CONNECT_TOKEN')` |

## Guarantees

- The fetch runs on the Ansible controller (`delegate_to: localhost`):
  that is where `OP_CONNECT_TOKEN` lives and the only place that can reach
  Connect (target hosts are firewalled off from it).
- The fetch and the token are `no_log`; the fetched values only ever reach
  the `onepassword_secrets_values` fact.
- An empty configuration or an empty field value fails the run with a
  clear message before the caller consumes anything.
- The values fact is reset on every include, so a previous include's
  values never leak into the next one.

## Requirements

- `onepassword.connect` collection (pinned in `requirements.yml`).
- A running Connect server whose token is exported as `OP_CONNECT_TOKEN`
  in the controller environment (the Semaphore template).
