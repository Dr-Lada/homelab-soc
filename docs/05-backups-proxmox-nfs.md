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

**What that retention actually means.** Weekly with `keep-last=3` gives a recovery point objective of up to seven days and three weeks of history — not the one day a daily job would imply. Worth stating explicitly, because it is the number that matters when something is lost and it is easy to misremember in the direction that flatters the design.

## Key configuration

Export definition on the storage host (`/etc/exports`):

```text
/srv/proxmox-backups 192.168.0.20(rw,sync,no_subtree_check,no_root_squash)
```

**`no_root_squash` is required:** Proxmox's `vzdump` runs as root and must write as root over NFS. Without it, root gets mapped to an unprivileged user on the remote side and the very first backup fails with a permissions error.

**Snapshot mode** backs up running guests via the underlying storage's snapshot capability — no VM downtime during the run.

**Storage host firewall: hardened away from a distribution default.** During setup it surfaced that the storage host allowed inbound TCP and UDP across the entire 1025–65535 range, which made the carefully scoped NFS rules redundant at the network layer — any LAN host could already reach those ports. Investigation showed this was not leftover configuration from an earlier project: it ships in the distribution's default workstation firewall zone, which deliberately permits unsolicited traffic above port 1024 so desktop applications can bind high ports without prompting the user.

That default is defensible for a general-purpose desktop. It is harder to defend for a machine that now stores full disk images of every guest in the lab — including the SIEM and the IDS sensor. The threat model here is not the internet (there is no port forwarding anywhere in this environment); it is a compromised device on the same LAN, which is precisely the scenario the rest of the lab exists to detect.

The range was removed, leaving only the explicitly required services and the scoped NFS rich rules:

```bash
sudo firewall-cmd --permanent --zone=<workstation-zone> --remove-port=1025-65535/tcp
sudo firewall-cmd --permanent --zone=<workstation-zone> --remove-port=1025-65535/udp
sudo firewall-cmd --reload
```

Both critical paths were tested immediately before and after the change and produced identical results: the forced-command SSH channel from Proxmox, and NFS storage availability. Anything that later turns out to need inbound access (desktop pairing tools, in-home game streaming) gets a narrow port rule rather than reopening the range.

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
# Excludes: the login greeter, and this script's own SSH session.

MY_SESSION="${XDG_SESSION_ID:-}"

for s in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
    [ "$s" = "$MY_SESSION" ] && continue
    class=$(loginctl show-session "$s" -p Class --value)
    name=$(loginctl show-session "$s" -p Name --value)
    logger -t backup-shutdown "session $s: class=$class name=$name"
    if [ "$class" = "user" ] && [ "$name" != "sddm" ]; then
        echo "Active user session detected - refusing shutdown."
        exit 0
    fi
done

echo "No active user sessions - shutting down in 2 minutes."
/usr/sbin/shutdown -h +2 "Backup complete - automated shutdown (cancel: sudo shutdown -c)"
```

Three deliberate details. The check filters on session **class**, because a display manager's greeter holds a session of its own — a naive "any session exists" test would refuse to shut down forever on a machine sitting at its login screen. It skips its **own** session, because the SSH connection that invokes the script registers as a logged-in user (see the incident below). And the two-minute delay leaves a cancellation window (`shutdown -c`) for anyone who sits down at exactly the wrong moment.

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
- [x] Full unattended dry-run: job executed against the login greeter with no user session, machine powered off on its own
- [x] First scheduled Sunday run: woken from cold by the hook, all guests backed up, job completed successfully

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

### First scheduled unattended run

The first Sunday run under the new design executed on schedule from a genuinely powered-off machine:

```text
INFO: HOOK: sending WoL to backup target
INFO: HOOK: storage online after 40s
INFO: Starting Backup of VM 100 (qemu) ... suricata
...
INFO: Finished Backup of VM 104 (00:02:00)
INFO: Backup job finished successfully
```

Boot time on the target confirmed `07:00:21` against a job start of `07:00:47` — the machine had been shut down the previous evening and was woken by the hook, not by a person. Storage came online in 40 seconds rather than the 10 seconds seen in manual testing, which is the difference between waking a sleeping NIC and cold-booting an entire desktop; the polling loop absorbed it without a fixed-sleep guess.

### The shutdown leg failed — and the bug was the check itself

The same run ended with:

```text
INFO: HOOK: requesting idle-checked shutdown of backup target
INFO: Active user session detected - refusing shutdown.
```

No user was logged in. The desktop's own session records showed the first human login at `08:13`, over an hour after the hook ran at `07:03`.

Adding session logging to the script produced the answer immediately:

```text
session 18: class=manager-early name=plasmalogin
session 19: class=user name=root
```

The greeter (`plasmalogin`) was correctly ignored by the class filter. The blocker was `session 19` — **the SSH session created by the shutdown request itself.** When Proxmox connects to run the script, sshd opens a login session for root, and the script then counts that session as evidence that someone is using the machine. The check was refusing because it had been invoked.

The fix excludes the script's own session before evaluating the rest, as shown in the script above.

Verified in both directions afterwards: still refuses with a user logged in, and shuts the machine down cleanly when triggered against the greeter.

This is the second bug in the same twenty-line script, and both shared a shape: the check behaved correctly in every state it was *observed* in, and incorrectly in the one state it was written for. The first counted the login greeter as a user; the second counted its own invocation. Neither was visible without making the script report what it saw — the logging line added during diagnosis has been kept permanently for that reason.

### Sustained operation

Three consecutive weekly runs verified against the live storage rather than the task log:

```text
vzdump-qemu-100-<week1>.vma.zst   2.09 GB
vzdump-qemu-100-<week2>.vma.zst   2.40 GB
vzdump-qemu-100-<week3>.vma.zst   2.90 GB
```

Every guest present in all three generations, sizes consistent and growing gradually rather than truncating. Storage sits at roughly 20% of capacity.

The growth is worth watching rather than ignoring: the SIEM archive climbed 7.23 → 7.42 → 7.46 GB across the same three weeks, and the sensor's from 2.09 to 2.90 GB, as indexed data and logs accumulate. At 20% used that is not a problem, but a `keep-last=3` policy against a growing dataset has a ceiling, and it is better to know where it is before hitting it.

## Backups and snapshots are not the same tool

Related discipline, worth separating explicitly because the two are easy to conflate.

**Snapshots** are the right tool for a change you might need to undo in the next hour — a package upgrade, a config migration:

```bash
qm snapshot 104 pre-upgrade
# ...do the risky thing...
qm rollback 104 pre-upgrade     # if it goes wrong
qm delsnapshot 104 pre-upgrade  # once satisfied
```

Rolling back is seconds; restoring a multi-gigabyte archive is not. But a snapshot lives on the same storage as the guest, so it protects against nothing that a backup protects against — not drive failure, not host loss, not accidental destruction of the VM.

Two practical notes. On thin-provisioned storage a snapshot grows as the live disk diverges from it, so a forgotten snapshot on a write-heavy guest is a slow leak with an unpleasant ending; delete it once the change is confirmed. And `qm snapshot` without `--vmstate 1` captures disk only, so a rollback boots the guest fresh from that point rather than resuming it mid-flight — which is usually what you want for an upgrade, and is worth knowing rather than discovering.

## Recovery is more than restoring

A later hypervisor reboot — the first in 40 days — exposed a gap this document had not considered. Every guest came back **stopped**. None had start-on-boot configured.

The backups were fine. The restore path was fine. But the simplest possible recovery scenario, a host that reboots, left the entire lab down until someone noticed and started five guests by hand. A power cut at 3 AM would have taken DNS, the IDS sensor, the SIEM and the remote-access connector offline until morning.

The remote-access implication is the sharper one: the Twingate connector ([doc 01](./01-ztna-twingate.md)) is itself a guest. Reboot the host remotely and it does not come back, so there is no way in to fix it.

Fixed with `onboot` and a deliberate startup order — DNS first so everything can resolve, remote access second so there is a way in if something later fails, then the SIEM with a longer settle delay, then the sensor:

```bash
qm set <pihole>   --onboot 1 --startup order=1,up=15
pct set <twingate> --onboot 1 --startup order=2,up=10
qm set <wazuh>    --onboot 1 --startup order=3,up=60
qm set <suricata> --onboot 1 --startup order=4,up=15
```

Then verified the only way that means anything: by rebooting the host and confirming everything returned unattended.

**A disaster recovery plan that only covers data loss is half a plan.** Restoring an archive is the dramatic scenario; the boring one — the host restarts and things do not come back — is far more likely and was completely untested.

## Known gap: failures are still silent

The original incident in this document went unnoticed for days because a failed backup notifies nobody. That remains true.

Proxmox's notification target defaults to local mail, which on a headless hypervisor means root's mailbox and nowhere else. The job can fail every Sunday indefinitely and the only symptom is an absence of new archives — the same shape of silent failure documented throughout [doc 02](./02-ids-suricata.md) and [doc 03](./03-siem-wazuh-discord.md), in a different subsystem.

Proxmox VE 9 supports webhook notification targets under Datacenter → Notifications. Pointing those at the same Discord channel the SIEM uses is the obvious fix and is tracked below.

It is worth naming the pattern rather than just the task: **this is the third subsystem in this repository where the failure mode is silence and the remediation is to alert on absence.** The IDS needed a volume floor. The SIEM needed a capture check. Backups need a job-failure notification. Each was discovered independently, which suggests the question is worth asking of every component up front rather than after each one fails.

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
- [x] **First successful run with hooks live** — all guests, filesystem-consistent VM snapshots, `TASK OK`
- [x] **Full restore test** — archive restored to an isolated VMID, booted, configuration and systemd units verified intact, clone destroyed
- [x] **Scheduled unattended run** — machine woken from cold by the hook at 07:00, all guests backed up, job completed
- [x] Shutdown leg fixed (self-referential session bug) and verified in both directions
- [x] Storage host firewall narrowed — the distribution's default open high-port range removed
- [x] **Three consecutive weekly runs verified against the storage itself**, not the task log — every guest present in all three generations, sizes consistent
- [x] Guest start-on-boot configured and **verified by rebooting the host**, not by reading the config
- [x] **End-to-end scheduled runs with wake, backup *and* shutdown all firing unattended** — the desktop now powers itself off after every weekly run (confirmed November 2026)
- [ ] Backup job failure alerting — currently silent, see *Known gap* above
- [x] **Full VM restore test** — the Windows domain controller VM was backed up, restored as an isolated copy, booted and its directory content verified ([doc 09](./09-windows-ad-lab.md)). Limit: that archive was a manual `stop`-mode backup, not one from the weekly `snapshot`-mode job

## Lessons learned

- A backup destination is only as good as its actual write permissions — `no_root_squash` is exactly the kind of detail that's invisible until the first run fails.
- **A documented risk is not a mitigated risk.** The power-state dependency was written down on day one and still caused the first real failure — writing "known caveat" in a doc doesn't page anyone at 4 AM.
- **Backup failures are silent by default**, and still are here. The job failed and nothing in daily life surfaced it; it was noticed by checking the task log days later. Coverage lapses are invisible in a way that outages are not.
- Automation that powers off a shared-use machine must check for active sessions first — and the first draft of that check was subtly wrong in the exact state it was written for. Reason about what a check does in the state you *aren't* watching it in.
- **Key-based SSH failures are silent by design.** A malformed `authorized_keys` entry caused sshd to skip the key without comment and fall back to a password prompt. Auth debugging starts at the server, not the client.
- **Forced-command SSH keys are a cheap, strong restriction**, and testing one with a deliberately bogus command is a two-second verification that it is real rather than assumed.
- Scoping new firewall rules narrowly is correct even when a broader rule makes them redundant — and when that broader rule turns out to be a *vendor default*, that is a reason to evaluate the choice against this machine's role, not a reason to leave it alone.
- An untested backup is a hope, not a strategy — and the test itself teaches things the backup job never will. Restoring beside the original and cutting the clone's network before first boot are the two habits that keep a verification exercise from becoming an incident.
- **Snapshots are not backups.** They live on the same storage, they grow while they exist, and they protect against a bad change rather than a lost disk. Both are worth having and neither substitutes for the other.
- **Recovery includes restarting, not just restoring.** The dramatic scenario is a lost drive; the likely one is a host that reboots and brings nothing back with it. The second had never been tested here, and it failed.
- **Three subsystems, one failure mode.** The IDS, the SIEM and the backup job each fail by going quiet. Asking "how would I know if this stopped working?" during design, rather than after the first outage, would have caught all three.

## Next steps

- Add failure alerting for the backup job (Proxmox notification webhook → the existing Discord pipeline)
- Restore a Linux VM from a weekly `snapshot`-mode archive, to test the exact path the scheduled job produces
- Watch archive growth against the `keep-last=3` retention ceiling
- Revisit dedicated NAS hardware once storage needs outgrow the desktop
