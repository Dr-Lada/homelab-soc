# 05 — Automated Hypervisor Backups via NFS (Proxmox vzdump)

## Overview

This project adds automated, scheduled disaster-recovery backups for the Proxmox host — every VM and LXC in the lab (Twingate connector, Suricata, Wazuh, replica Pi-hole, Nebula Sync) — to network storage on a separate physical machine. Without it, a single drive failure on the Proxmox host would mean rebuilding every project in this repository from scratch.

This document also covers the **first real failure of the backup job in production**, its root cause, and the remediation — because a backup strategy that hasn't survived contact with reality is a diagram, not a strategy.

## Why network storage, not local

The backup destination must live somewhere other than the disk holding the VMs: same-drive backups protect against configuration mistakes, but not against the hardware failure that is the actual consequential risk. Rather than buying dedicated backup hardware immediately, this reuses existing storage on a Fedora desktop over NFS — a deliberate interim solution ahead of a future dedicated NAS.

## Architecture

```
Proxmox VE host (192.168.0.20)            always on
    │
    │  1. Wake-on-LAN magic packet (~10 min before job)
    │  2. NFS mount: /mnt/pve/proxmox-backups
    │  3. post-job: idle-checked remote shutdown
    ▼
Fedora desktop (192.168.0.30)             daily-use machine, not always on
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
| Job | All VMs/CTs, weekly (**Sunday 07:00**), keep last 3, `zstd`, snapshot mode |
| Wake mechanism | Wake-on-LAN (magic packet) from the Proxmox host to the desktop NIC |

## Key configuration

Export definition on the storage host (`/etc/exports`):

```text
/srv/proxmox-backups 192.168.0.20(rw,sync,no_subtree_check,no_root_squash)
```

**`no_root_squash` is required:** Proxmox's `vzdump` runs as root and must write as root over NFS. Without it, root gets mapped to an unprivileged user on the remote side and the very first backup fails with a permissions error.

**Snapshot mode** backs up running guests via the underlying storage's snapshot capability — no VM downtime during the run.

## Incident: first scheduled run failed (storage offline)

The first fully unattended scheduled run failed immediately:

```
INFO: notified via target `mail-to-root`
TASK ERROR: could not activate storage 'proxmox-backups': storage 'proxmox-backups' is not online
```

**Root cause:** the original schedule (Sunday 04:00) assumed the backup target was reachable — but the target is a daily-use desktop, and it was powered off at 4 AM. The NFS share was unreachable, so the job aborted before backing up anything. No data was lost (the guests were fine); the *backup coverage* silently lapsed, which is the failure mode that matters.

This risk was actually identified in the original design ("the backup target depends on a desktop machine being powered on") — but identified is not the same as mitigated. The incident converted a documented caveat into an engineering task.

## Remediation

Two-part fix: move the schedule to a realistic window, and remove the human dependency entirely with power automation.

### Part 1 — Schedule moved to Sunday 07:00 ✅

A morning slot aligns better with actual machine usage than 04:00 and gives the automation (below) a sane time to wake the target.

### Part 2 — Wake/shutdown automation

The target is woken *by the backup system itself*, and shut down again only when it's safe:

1. **Wake:** at the job's `job-init` phase — which runs *before* Proxmox attempts to activate the storage — a WoL magic packet is sent to the desktop's NIC, then the hook polls storage status until NFS is online.
2. **Backup:** proceeds normally once the storage is confirmed active.
3. **Conditional shutdown:** at `job-end` (and `job-abort`), Proxmox invokes a shutdown script on the desktop over a **scoped SSH channel**. The script powers the machine off **only if no real user session is active** — if the desktop is in use, it stays up. Automation must never yank a machine out from under its user.

#### Persistent WoL on the desktop (`/etc/systemd/network/<nic>-wol.link`)

Many NICs reset their wake flag on reboot; a `.link` file pins it:

```ini
[Match]
MACAddress=<NIC_MAC>

[Link]
WakeOnLan=magic
```

Verified with `ethtool <nic> | grep Wake-on` showing `g` (magic packet) after a reboot. BIOS-level wake-on-PCI-E must also be enabled and ErP/EuP deep-power-off disabled, or the NIC loses standby power when the machine is fully off.

#### Idle-check shutdown script (`/usr/local/sbin/backup-idle-shutdown.sh`, on the desktop)

```bash
#!/bin/bash
# Called by Proxmox after the weekly backup completes.
# Shuts the machine down ONLY if no real user session is active.
# (Greeter/login-screen sessions don't count as "in use".)

for s in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
    class=$(loginctl show-session "$s" -p Class --value)
    if [ "$class" = "user" ]; then
        echo "Active user session detected - refusing shutdown."
        exit 0
    fi
done

echo "No active user sessions - shutting down in 2 minutes."
/usr/sbin/shutdown -h +2 "Backup complete - automated shutdown (cancel: sudo shutdown -c)"
```

Two deliberate details: the check filters on session **class**, because a display manager's greeter holds a session of its own — a naive "any session exists" test would refuse to shut down forever on a machine sitting at its login screen. And the two-minute delay leaves a cancellation window (`shutdown -c`) for anyone who sits down at exactly the wrong moment.

#### Scoped SSH key (least privilege)

The key is generated on Proxmox; only its public half is installed on the desktop, in `/root/.ssh/authorized_keys`, wrapped in a **forced command**:

```text
command="/usr/local/sbin/backup-idle-shutdown.sh",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ssh-ed25519 <PUBLIC_KEY> proxmox-backup-shutdown
```

Whatever command the client requests, sshd runs the shutdown script instead — so this key cannot open a shell or execute anything else, even if the Proxmox host were compromised. The desktop's sshd also runs `PermitRootLogin prohibit-password`, so root is reachable by key only.

**Verification of the restriction:** connecting with a deliberately bogus command still returns the script's output, proving the forced command intercepts:

```console
$ ssh -i /root/.ssh/backup_shutdown root@<TARGET_IP> anything
Active user session detected - refusing shutdown.
```

#### vzdump hook (`/usr/local/bin/vzdump-target-hook.sh`, on Proxmox)

Registered globally via `script: /usr/local/bin/vzdump-target-hook.sh` in `/etc/vzdump.conf`:

```bash
#!/bin/bash
phase="$1"
TARGET_MAC="<NIC_MAC>"
TARGET_IP="<TARGET_IP>"
STORAGE="proxmox-backups"
SSH_KEY="/root/.ssh/backup_shutdown"

case "$phase" in
  job-init)
    echo "HOOK: sending WoL to backup target"
    wakeonlan "$TARGET_MAC"
    for i in $(seq 1 30); do
      if pvesm status --storage "$STORAGE" 2>/dev/null | grep -qw active; then
        echo "HOOK: storage online after $((i*10))s"
        exit 0
      fi
      sleep 10
    done
    echo "HOOK: storage did not come online within 5 minutes" >&2
    exit 1
    ;;
  job-end|job-abort)
    echo "HOOK: requesting idle-checked shutdown of backup target"
    ssh -i "$SSH_KEY" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        "root@$TARGET_IP" shutdown || true
    ;;
esac
exit 0
```

Design points: polling for storage readiness (rather than a fixed `sleep`) means the job starts as soon as NFS is up and fails loudly if it never is; `grep -qw active` avoids matching `inactive`; shutdown also fires on `job-abort`, so a failed run doesn't leave the desktop powered on all day; and `|| true` prevents an SSH hiccup from marking an otherwise-successful backup as failed.

Status:

- [x] NIC Wake-on-LAN support confirmed (`ethtool`: magic-packet capable)
- [x] WoL enabled persistently across reboots via a systemd `.link` file (verified after reboot)
- [x] BIOS wake-on-PCI-E enabled / ErP deep-power-off disabled
- [x] Wake test from full power-off — magic packet sent from the Proxmox host (remotely, over ZTNA from a mobile client) successfully booted the target
- [x] Storage confirmed `active` in `pvesm status` after an unattended wake
- [x] Scoped SSH channel with forced-command restriction — verified rejecting arbitrary commands
- [x] Idle-check shutdown script — verified refusing to power off an in-use machine
- [x] WoL + shutdown hooks wired into the backup job and registered in `/etc/vzdump.conf`; both phases tested manually
- [ ] Full unattended dry-run: job executed with the desktop at the login screen (no user session), confirming it powers off on its own
- [ ] First successful scheduled Sunday 07:00 run end-to-end

## Proving it works

### First successful run with automation in place

The first job executed with the hooks live completed cleanly across all five guests in under two minutes:

```text
INFO: HOOK: sending WoL to backup target
INFO: HOOK: storage online after 10s
INFO: Starting Backup of VM 100 (qemu) ... suricata
INFO: issuing guest-agent 'fs-freeze' command
INFO: issuing guest-agent 'fs-thaw' command
...
INFO: HOOK: requesting idle-checked shutdown of backup target
INFO: Active user session detected - refusing shutdown.
INFO: Backup job finished successfully
TASK OK
```

Two details worth noting. The `fs-freeze`/`fs-thaw` pair confirms the QEMU guest agent is active, so VM archives are **filesystem-consistent** rather than merely crash-consistent — which matters for the guests running databases. And the shutdown request at the end correctly refused, because a user was logged in: the safety check behaving as designed inside a real job rather than a manual test.

### Restore test

An archive is not a backup until it has been restored. The smallest container archive was restored to an unused VMID so that the live guest was never touched:

```bash
# Restore alongside the original, not over it
pct restore 999 /mnt/pve/proxmox-backups/dump/vzdump-lxc-103-<timestamp>.tar.zst --storage local-lvm

# Disconnect the clone's network BEFORE first boot
pct set 999 --net0 name=eth0,bridge=vmbr0,link_down=1

pct start 999
pct exec 999 -- systemctl is-system-running
pct exec 999 -- ls -la /etc/nebula-sync/
pct exec 999 -- systemctl list-timers nebula-sync.timer --no-pager
```

Results: the container booted, its configuration file was present with its original content and timestamp, and its systemd timer was loaded and scheduled. The restore recovered **working state**, not just a bootable filesystem.

The network-disable step turned out to be necessary rather than cautious. The restored container's timer is configured `Persistent=true`, so it fired a catch-up run within seconds of boot — with the network live, a duplicate service would have attempted a configuration sync against the production DNS instances. **A restored guest wakes up believing it is the original**, and anything it talks to on the network will believe that too. Isolate first, verify second.

Cleanup afterwards (`pct stop 999`, `pct destroy 999`) removed the clone and its logical volume, leaving the original untouched throughout.

## Setup steps (original deployment)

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
- [x] First unattended failure root-caused and remediated (this document)
- [x] Wake/shutdown automation built and component-tested (checklist above)
- [x] **First successful run with hooks live** — all five guests, filesystem-consistent VM snapshots, `TASK OK`
- [x] **Full restore test** — archive restored to an isolated VMID, booted, configuration and systemd units verified intact, clone destroyed
- [ ] Full unattended dry-run with no user session present
- [ ] First successful fully unattended scheduled run under the new design
- [ ] Investigate and narrow the pre-existing broad firewall rule on the storage host

## Lessons learned

- A backup destination is only as good as its actual write permissions — `no_root_squash` is exactly the kind of detail that's invisible until the first run fails.
- **A documented risk is not a mitigated risk.** The power-state dependency was written down on day one and still caused the first real failure — writing "known caveat" in a doc doesn't page anyone at 4 AM. If a risk is real enough to document, it's real enough to either engineer away or actively monitor.
- **Backup failures are silent by default.** The job failed and nothing anywhere in daily life surfaced it — it was noticed by checking the task log, days later. Coverage lapses are invisible in a way that outages are not; alerting on failed backup jobs is part of the same remediation.
- Automation that powers off a shared-use machine must check for active sessions first — "the job finished" is not sufficient permission to pull the plug. The first draft of that check was subtly wrong: it treated *any* systemd session as "in use", including the display manager's own greeter, which would have made the machine refuse to shut down in exactly the unattended scenario it was written for. Filtering on session class fixed it — a good reminder to reason about what a check does in the state you *aren't* watching it in.
- **Key-based SSH failures are silent by design.** A malformed `authorized_keys` entry (a duplicated `ssh-ed25519` prefix from a manual paste) caused sshd to skip the key without comment and fall back to a password prompt. Nothing in the client output said "your key is malformed" — the diagnosis came from reading the line character by character after the server log showed only a password failure. Auth debugging starts at the server, not the client.
- **Forced-command SSH keys are a cheap, strong restriction.** Testing the key with a deliberately bogus command — and getting the intended script's output anyway — is a two-second verification that the restriction is real rather than assumed.
- Scoping new firewall rules narrowly is correct even when a discovered pre-existing rule makes them partially redundant — the new rules stand on their own, and the discovery becomes a documented audit task instead of a silent workaround.
- An untested backup is a hope, not a strategy — and the test itself teaches things the backup job never will. Restoring beside the original rather than over it, and cutting the clone's network before first boot, are the two habits that keep a *verification* exercise from becoming an *incident*: a restored guest boots believing it is the original, and every service it can reach will agree.

## Next steps

- Complete the unattended dry-run and confirm the first scheduled Sunday run end-to-end
- Add failure alerting for the backup job (Proxmox notifications → existing Discord pipeline is the natural fit)
- Extend the restore test to a full VM (not just an LXC) once there is spare storage headroom
- Audit and narrow the storage host's legacy firewall rule
- Revisit dedicated NAS hardware once storage needs outgrow the desktop
