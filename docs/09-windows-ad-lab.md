# 09 — Windows Active Directory Lab (Windows Server 2025 on Proxmox)

## Overview

Everything monitored in this lab so far runs Linux. This project adds the first Windows system: a one-domain-controller Active Directory forest, `lab.internal`, running as a VM on the Proxmox VE node and built from Microsoft's Windows Server 2025 evaluation ISO.

It is a foundation, not a finished project. This stage covers building the domain, verifying it with real checks, proving that a backup of it restores, and recording the faults hit on the way. Sending the domain controller's logs to the Wazuh SIEM would be the natural next stage and is **not done yet**; the last section is explicit about what is and is not covered.

## Environment

| Component | Details |
|---|---|
| Hypervisor | Proxmox VE 9 (the existing lab node) |
| Guest | VM `dc01` (ID 105), Windows Server 2025 Standard Evaluation, Desktop Experience, build 26100 |
| Resources | 2 vCPU, 6 GiB RAM, 80 GB disk on `local-lvm` |
| Disk and network | VirtIO SCSI single (IO thread, discard on), VirtIO NIC on `vmbr0` |
| Firmware | OVMF (UEFI) with a TPM 2.0 state disk, q35 machine type |
| Guest tooling | `virtio-win` 0.1.271 driver package, QEMU guest agent |
| Domain | Forest `lab.internal`, NetBIOS name `LAB`, functional level Windows Server 2025 |
| DNS | AD-integrated DNS on the domain controller; everything outside the domain forwarded to the lab's Pi-hole |
| Management | Remote Desktop, LAN only |
| Licence | Evaluation edition, 180 days |

## Build decisions

### Evaluation ISO, not the VHD or the Azure image

Microsoft's evaluation page offers three starting points: an Azure image, a ready-made VHD, and an ISO. The ISO is the ordinary installation path and runs on any hypervisor. The VHD is a pre-built disk rather than an installer, and the Azure option is a cloud VM, which would not run on the lab's own node.

The evaluation lasts 180 days and must be activated over the internet within the first 10 days, so the VM needs outbound access from the start.

### Checking the images before trusting them

Both images, the Windows Server ISO and the VirtIO driver disc, were downloaded on a workstation and copied to the hypervisor's ISO store with `scp`. A `sha256sum` was taken at each end and compared:

```bash
sha256sum <image>.iso
scp <image>.iso pve:/var/lib/vz/template/iso/
ssh pve 'cd /var/lib/vz/template/iso && sha256sum <image>.iso'
```

Both pairs matched. A truncated or corrupted installer image fails late and confusingly, so a one-minute check removes a whole class of suspects before the install starts.

### VirtIO drivers

Windows ships no driver for a VirtIO disk, so Setup shows an empty disk list until the storage driver (`vioscsi`) is loaded from a second virtual CD. After installation, the VirtIO driver package and the QEMU guest agent give Proxmox clean shutdowns and the guest's IP address.

The version is pinned to `virtio-win` 0.1.271: the [Proxmox wiki](https://pve.proxmox.com/wiki/Windows_VirtIO_Drivers) reports no known issues with it and says it cannot yet recommend the newer 0.1.302 for production.

### Fixed address, and DNS pointing at itself

A domain controller needs a stable address, so the VM was given a fixed IPv4 address, with the Pi-hole as its DNS server, before promotion. Once promoted, its own resolver is `127.0.0.1`, because Active Directory depends on the DNS records the domain controller registers in its own zone. Names outside the domain are forwarded to the lab's Pi-hole ([doc 04](./04-dns-pihole-nebula.md)), so the domain controller's outbound lookups still pass through the same filtering resolver as everything else.

Promotion copied the Pi-hole in as a forwarder on its own. Adding it again returned a warning that it was already configured, which was confirmation rather than a problem.

### The domain name

`lab.internal`. ICANN's Board reserved `.internal` for private use in July 2024, so it will never be delegated in the public DNS ([reported here](https://www.theregister.com/2024/08/08/dot_internal_ratified/)). That makes it safer than an invented public-looking name, and it avoids `.local`, which is reserved for multicast DNS.

### Promotion

```powershell
Install-WindowsFeature AD-Domain-Services -IncludeManagementTools

$params = @{
    DomainName                    = "lab.internal"
    DomainNetbiosName             = "LAB"
    InstallDns                    = $true
    SafeModeAdministratorPassword = (Read-Host -AsSecureString "Directory restore (DSRM) password")
}
Install-ADDSForest @params
```

The directory-restore password is read as a secure string at the prompt, so it appears neither in a script nor in this repository.

## Directory content

A small structure, so there is something real to query and later to monitor: an OU `Lab` with child OUs `Users` and `Groups`, one global security group `IT-Staff`, and three fictional test accounts, each added to the group. The accounts are created in a loop around one `New-ADUser` call, and the shared test password is typed once at a `Read-Host -AsSecureString` prompt.

Checked with:

```powershell
Get-ADUser -Filter * -SearchBase "OU=Users,OU=Lab,DC=lab,DC=internal" | Select-Object Name, Enabled
Get-ADGroupMember "IT-Staff" | Select-Object Name
```

## Scripted user creation

The first accounts were made with a loop pasted into the console. To make that repeatable, [`scripts/New-LabUsers.ps1`](../scripts/New-LabUsers.ps1) reads a CSV file (`GivenName`, `Surname`, `Group`; sample in [`users.sample.csv`](../scripts/users.sample.csv)), creates each user in `OU=Users,OU=Lab`, adds them to the group, and skips anyone who already exists. It supports `-WhatIf`, and the initial password is typed once at a `Read-Host -AsSecureString` prompt, so it is stored in neither the script nor the CSV. Names must use ASCII letters; accented characters were not tested.

Three runs on dc01:

| Run | Result |
|---|---|
| `-WhatIf` | One user skipped as existing, three listed as "What if", nothing created |
| Real run | Three users created, one skipped. `IT-Staff` then had six members. |
| Second real run | All four rows skipped, so it is safe to run twice |

## File share with group permissions

A share `IT` on `C:\Shares\IT`, limited to the `IT-Staff` group:

- **Share level:** `IT-Staff` and `Administrators` have Full. The folder permissions are the real limit.
- **Folder level:** inheritance removed. `IT-Staff` has Modify, and `Administrators` and `SYSTEM` have Full Control. No `Users`, `Everyone` or `Authenticated Users` entry exists.

Checked with `Get-SmbShareAccess` and `icacls`. Not tested: access from a client, because the lab has no domain-joined client yet and ordinary users cannot log on to a domain controller. In production a share would live on a member server rather than on the domain controller; this lab has one server.

## Verification

| Check | Command | Result |
|---|---|---|
| Domain identity | `Get-ADDomain` | `lab.internal`, `LAB`, functional level Windows2025Domain |
| Internal name resolves | `Resolve-DnsName lab.internal` | A record for the domain controller |
| External name resolves through the forwarder | `Resolve-DnsName microsoft.com` | A and AAAA answers |
| Directory health | `dcdiag /q` | Two tests reported failures, both event-log readers (see below); no other test appeared in the output. `dcdiag /test:DFSREvent` repeated on 17 Nov, after the old events left the 24-hour window: passed |
| Backup restores | `Get-ADGroupMember IT-Staff` on a restored copy | The same three users as on the original (see Backup and restore validation) |
| Scripted user creation | `New-LabUsers.ps1`: dry run, real run, second run | Three created, then every row skipped on the repeat |
| Share limited to the group | `Get-SmbShareAccess`, `icacls` | Only IT-Staff, Administrators and SYSTEM are listed |

`dcdiag /q` prints failures only, so a test that is absent from the output passed.

## Backup and restore validation

The weekly backup job ([doc 05](./05-backups-proxmox-nfs.md)) covers every guest, so dc01 is included automatically. It had no backup yet, because it was created after the previous Sunday's run. A backup that has never been restored is an assumption, so one was taken and restored.

**Backup mode.** The job uses `snapshot` mode, which freezes a running guest's filesystem through the guest agent, the same mechanism that froze dc01 during the earlier snapshot. For the manual backup, `stop` mode was used instead. It shuts the guest down cleanly, backs it up and starts it again:

```bash
vzdump 105 --storage <nfs-storage> --mode stop --compress zstd
```

It took 1 minute 42 seconds for an 80 GiB disk, and the archive is 12.7 GiB because two thirds of the disk was empty. The weekly job was not changed. While it stays in `snapshot` mode, dc01 should be shut down at Sunday 07:00, or be given its own `stop`-mode job.

**Restore.** The original was shut down, the archive was restored as a new VM, and the copy's network was disconnected before its first boot, because a copy keeps the original's name and address:

```bash
qm shutdown 105
qmrestore <nfs-storage>:backup/<archive> 205 --storage local-lvm
qm set 205 --name dc01-restoretest
```

The restore took 48 seconds.

**Result.** With the network disconnected, the copy looked broken. NTDS, DNS and KDC were running, and SYSVOL and NETLOGON were shared, but the Active Directory PowerShell commands failed with `Server instance not found on the given port`, and Active Directory Users and Computers said the server was not operational. That happened with the AD Web Services service running and with `-Server localhost`. After the network was reconnected, with the original still shut down, `Get-ADGroupMember IT-Staff` listed the same three users as on the original. The most likely cause is that a domain controller cannot find itself by name when its address is not on the network, but that was not tested separately. The copy was then destroyed. The archive on the NFS storage remains.

**A retention surprise.** The job keeps the last 3 backups per VM ID, and VM IDs get reused. The new backup counted an old archive from an unrelated, deleted VM that once had ID 105, and pruned it. The other old archives were removed by hand.

## What broke

### 1. Promotion refused to run

```text
Verification of prerequisites for Domain Controller promotion failed. Role change is in progress or this computer needs to be restarted.
```

The message names its own cause: a restart was pending after the role installation and the earlier updates. Restarting, confirming that `Get-WindowsFeature AD-Domain-Services` showed `Installed`, and running the promotion again fixed it. The `$params` variable lives in the PowerShell session, so it has to be entered again after the restart.

### 2. A snapshot of a running VM froze it

The first baseline snapshot, named `clean-install`, was taken from the Proxmox UI with the guest running and Windows Update only just finished or still busy. The task log showed the guest filesystem freeze, the three snapshot volumes (disk, EFI and TPM state) being created, and then:

```text
guest-fsfreeze-thaw problems - VM 105 qga command 'guest-fsfreeze-thaw' failed - got timeout
TASK OK
```

The task reported success, but the guest did not come back properly. The guest agent stopped answering and Remote Desktop dropped. Shutdown from Proxmox failed with a config-lock timeout, and Reboot failed with `QEMU Guest Agent is not running` followed by `VM quit/powerdown failed - got timeout`. Rolling back to the snapshot recovered the VM.

The root cause is not proven. A guest still busy with update servicing during the freeze is the likely reason, but the guest's own logs were not examined. What changed in practice: updates finish first, the guest is shut down cleanly, and later baseline snapshots are taken with the VM off, where there is no freeze to time out.

`TASK OK` at the end of that log is the lesson in miniature. The snapshot existed; the thaw failure was the part that mattered.

### 3. A failing health check was partly reporting the earlier incident

`dcdiag /q` failed two tests. Both read event logs from the last 24 hours, so a failure can be an older incident still inside the window rather than a current fault:

- `SystemLog` printed the events it objected to: the unexpected-shutdown records (event 41 and the "previous system shutdown was unexpected" notice) left by the hung snapshot above, and a Secure Boot certificate notice (event 1801: certificates "updated but not yet applied to the device firmware") that appeared three times in the window. That fully explains this failure, and none of it is a directory fault.
- `DFSREvent` said there were warning or error events in the DFS Replication log since SYSVOL was shared, and that failing SYSVOL replication can cause Group Policy problems. Unlike `SystemLog`, it did not print the events, so the log was read directly. It held three problem events, all on 16 Nov between 12:45 and 13:08: two event 1202 (the service could not contact a domain controller to read its configuration) and one event 6016 (it could not update its configuration in Active Directory). The last came one minute after a restart. dc01 started at least three more times after that, following clean shutdowns at 13:21, 13:38 and 13:56, and once more the next morning, and none of those starts logged a DFS Replication problem. The most likely explanation is start-up timing right after promotion. That is an inference from the log, not proof.

Every other test stayed out of the failure output. A cleaner view of directory health is available with `dcdiag /q /skip:SystemLog /skip:DFSREvent`, but only as a stated, temporary exclusion.

The `DFSREvent` check was repeated on 17 Nov at 13:47, more than 24 hours after the last of the three events (13:08 on 16 Nov), and it passed. That fits the reading that the failure came from the old events inside the test window and not from a current fault. `SystemLog` was not repeated.

## Operations and security notes

- **Management is Remote Desktop, LAN only.** The Proxmox console cannot copy and paste, which made working in it error-prone. Port 3389 is not forwarded anywhere, in keeping with the lab's no-inbound-ports rule ([doc 01](./01-ztna-twingate.md)).
- **Secrets stay out of the repository.** The Administrator password, the directory-restore password and the test-user password were typed at prompts and appear in no script or file in this repository. Addresses are omitted from this document.
- **Clean shutdowns only.** The VM holds the Active Directory database, so it is shut down from inside Windows or with Proxmox's Shutdown, never with Stop. The System log shows the last shutdowns as clean: events 1074 and 6006, with no event 41 or 6008 among the most recent ones.
- **Snapshot rollback is safe here for a specific reason.** With a single domain controller there is no replication partner, so restoring a snapshot cannot cause the replication faults it would in a multi-DC domain. That stops being true the day a second domain controller is added.

## Scope and limits

**Built and verified:** the domain, AD-integrated DNS with forwarding to the Pi-hole, the OU, group and user content, scripted user creation, a share limited to a group, a post-update baseline snapshot, and a backup that was restored and checked.

**Not built:**

- **Windows telemetry in Wazuh.** The domain controller's Security log (logons, failed logons, account lockouts) is the obvious next source. Not done.
- **Group Policy.** Nothing configured beyond the defaults.
- **Hybrid identity with Entra ID.** Conditional Access needs Entra ID P1, and every trial route checked required payment details, so this part is out of scope for now.
