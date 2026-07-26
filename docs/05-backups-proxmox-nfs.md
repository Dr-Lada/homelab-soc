# 05 — Automated Hypervisor Backups via NFS (Proxmox vzdump)

## Overview

This project adds automated, scheduled disaster-recovery backups for the Proxmox host — every VM and LXC in the lab (Twingate connector, Suricata, Wazuh, replica Pi-hole, Nebula Sync) — to network storage on a separate physical machine. Without it, a single drive failure on the Proxmox host would mean rebuilding every project in this repository from scratch.

## Why network storage, not local

The backup destination must live somewhere other than the disk holding the VMs: same-drive backups protect against configuration mistakes, but not against the hardware failure that is the actual consequential risk. Rather than buying dedicated backup hardware immediately, this reuses existing storage on a Fedora desktop over NFS — a deliberate interim solution ahead of a future dedicated NAS.

## Architecture

```
Proxmox VE host (192.168.0.20)
    │
    │  NFS mount: /mnt/pve/proxmox-backups
    ▼
Fedora desktop (192.168.0.30)
    /srv/proxmox-backups        exported via NFS, scoped to the Proxmox IP only
    └── dump/
        └── vzdump-*.vma.zst    one archive per VM/CT per run
```

## Environment

| Component | Details |
|---|---|
| Backup target | Fedora desktop (`192.168.0.30`), `/srv/proxmox-backups` |
| Mounted in Proxmox as | `/mnt/pve/proxmox-backups` (Datacenter → Storage → NFS, content: backups only) |
| Export scope | Proxmox host IP only — not the whole LAN |
| Job | All VMs/CTs, weekly (Sunday 04:00), keep last 3, `zstd`, snapshot mode |

## Key configuration

Export definition on the storage host (`/etc/exports`):

```text
/srv/proxmox-backups 192.168.0.20(rw,sync,no_subtree_check,no_root_squash)
```

**`no_root_squash` is required:** Proxmox's `vzdump` runs as root and must write as root over NFS. Without it, root gets mapped to an unprivileged user on the remote side and the very first backup fails with a permissions error.

**Snapshot mode** backs up running guests via the underlying storage's snapshot capability — no VM downtime during the run.

## Deployment decisions worth noting

**Scoped export and firewall rules, not LAN-wide access.** The export lists only the Proxmox IP, and the firewalld rich rules for NFS/mountd/rpc-bind were likewise scoped to that single source address.

**A known caveat, documented rather than silently ignored:** during setup it surfaced that the Fedora machine had a broad *pre-existing* firewall rule (ports 1025–65535 open to all sources), making the new scoped rules technically redundant at the network layer — any LAN host could already reach the NFS ports. The NFS export list itself still enforces the real mount restriction regardless. The broad rule predates this project; investigating and narrowing it is tracked as follow-up work, not claimed as resolved here.

**Weekly, not daily.** The target is a desktop that isn't always on, and the guests' configurations don't change daily. Sunday 04:00 with a retention of 3 balances loss exposure against demanding a rigid power schedule from a daily-use machine.

## Setup steps

1. Created `/srv/proxmox-backups` on the Fedora desktop.
2. Installed `nfs-utils`; added the export scoped to the Proxmox IP (`rw,sync,no_subtree_check,no_root_squash`).
3. Added firewalld rich rules for NFS, rpc-bind, and mountd, each scoped to the Proxmox source IP.
4. Enabled `nfs-server`; verified the export was live and reachable.
5. Added the share in Proxmox (Datacenter → Storage → Add → NFS), content type: backup files only.
6. Created the backup job: all guests, weekly, retention 3, `zstd`, snapshot mode.
7. Triggered a manual backup and confirmed archives land in `dump/` — visible from both machines and Proxmox's storage browser.

## Verification

- [x] NFS share mounted and healthy on the Proxmox host
- [x] Backup job created with correct schedule, retention, compression
- [x] Manual run confirmed archives written and visible
- [ ] **Full restore test** — proving a backup is *usable*, not merely present
- [ ] Investigate and narrow the pre-existing broad firewall rule on the storage host

## Lessons learned

- A backup destination is only as good as its actual write permissions — `no_root_squash` is exactly the kind of detail that's invisible until the first run fails.
- Scoping new firewall rules narrowly is correct even when a discovered pre-existing rule makes them partially redundant — the new rules stand on their own, and the discovery becomes a documented audit task instead of a silent workaround.
- An untested backup is a hope, not a strategy — the restore test is tracked as an explicit open item, not assumed.

## Next steps

- Perform a full test restore of at least one VM
- Audit and narrow the storage host's legacy firewall rule
- Revisit dedicated NAS hardware once storage needs outgrow the desktop
