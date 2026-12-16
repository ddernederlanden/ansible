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
- Python deps on the controller (`python3-apt`, `python3-pip`,
  `python3-proxmoxer`) — the role installs them via apt on localhost.
- Real Proxmox credentials in `playbooks/vars/vars_priv.yml` (gitignored).
  Copy the keys from `roles/vm_template/defaults/main.yml` and fill in the
  real values. Without that file the play fails immediately — deliberately,
  so the placeholder token is never used.

## Usage

```
ansible-playbook -i inventories/production/hosts.yml playbooks/vm_template.yml
```

Everything is overridable: `vm_template_template_defs` (the list of image /
template definitions) and the individual `vm_template_*` values, via `-e` or
an inventory.
