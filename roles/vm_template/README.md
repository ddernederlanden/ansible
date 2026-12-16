# vm_template

Role that builds Proxmox VM templates from cloud-init images: downloads the
image, registers it as a template on the Proxmox node and cleans up the
downloaded files afterwards.

Runs from the controller (`hosts: localhost`): the Proxmox API calls happen
on the machine running the playbook, and the cloud images are downloaded to
(and cleaned up from) `vm_template_download_host` — the Proxmox host itself,
since the templates import the images from its directory storage. The
controller therefore needs (root) SSH access to that host, which must be
present in the inventory you run with.

## Requirements

- `community.proxmox` collection (see `requirements.yml`).
- Python deps on the controller: the role installs `python3-venv` via apt
  and `proxmoxer>=2.3` in a virtualenv (`vm_template_venv_path`) —
  community.proxmox 2.x needs it; Debian's apt is older and PEP 668
  forbids system-wide pip installs.
- Proxmox credentials from the environment, exactly like the dynamic
  inventory plugin gets them: `PROXMOX_USER` plus `PROXMOX_TOKEN_ID` /
  `PROXMOX_TOKEN_SECRET` (or `PROXMOX_PASSWORD`). The tasks resolve them
  from the env; no secrets file, nothing secret in git. Without them the
  play fails immediately on the missing `api_user` argument.

## Usage

```
ansible-playbook -i inventories/production/proxmox.yml playbooks/vm_template.yml
```

Everything is overridable: `vm_template_template_defs` (the list of image /
template definitions) and the individual `vm_template_*` values, via `-e` or
an inventory.
