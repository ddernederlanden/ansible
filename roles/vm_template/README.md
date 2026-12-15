# vm_template

Role that builds Proxmox VM templates from cloud-init images: downloads the
image, registers it as a template on the Proxmox node and cleans up the
downloaded files afterwards.

Runs entirely on the controller (`hosts: localhost`): the Proxmox API calls
and the image downloads happen on the machine running the playbook. Because
the images are imported from Proxmox storage paths, this role expects to run
on the Proxmox host itself (or a machine that shares those paths).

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
ansible-playbook playbooks/vm_template.yml
```

Everything is overridable: `vm_template_template_defs` (the list of image /
template definitions) and the individual `vm_template_*` values, via `-e` or
an inventory.
