# 09 — Windows Active Directory Lab (Windows Server 2025 on Proxmox)

## Overview

Everything monitored in this lab so far runs Linux. This project adds the first Windows system: a one-domain-controller Active Directory forest, `lab.internal`, running as a VM on the Proxmox VE node and built from Microsoft's Windows Server 2025 evaluation ISO.

It is a foundation, not a finished project. This stage covers building the domain, verifying it with real checks, and recording the faults hit on the way. Sending the domain controller's logs to the Wazuh SIEM would be the natural next stage and is **not done yet**; the last section is explicit about what is and is not covered.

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

## Verification

| Check | Command | Result |
|---|---|---|
| Domain identity | `Get-ADDomain` | `lab.internal`, `LAB`, functional level Windows2025Domain |
| Internal name resolves | `Resolve-DnsName lab.internal` | A record for the domain controller |
| External name resolves through the forwarder | `Resolve-DnsName microsoft.com` | A and AAAA answers |
| Directory health | `dcdiag /q` | Two tests reported failures, both event-log readers (see below); no other test appeared in the output |

`dcdiag /q` prints failures only, so a test that is absent from the output passed.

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
- `DFSREvent` said there were warning or error events in the DFS Replication log since SYSVOL was shared, and that failing SYSVOL replication can cause Group Policy problems. Unlike `SystemLog`, it did not print the events, so the cause is **not yet known**. An unclean shutdown shortly after promotion is a plausible trigger, and a single domain controller has no replication partner, but that is an expectation rather than a finding.

Every other test stayed out of the failure output. A cleaner view of directory health is available with `dcdiag /q /skip:SystemLog /skip:DFSREvent`, but only as a stated, temporary exclusion. The full `dcdiag` should be run again once the 24-hour window has aged out, and the DFS Replication log read directly if `DFSREvent` still fails.

## Operations and security notes

- **Management is Remote Desktop, LAN only.** The Proxmox console cannot copy and paste, which made working in it error-prone. Port 3389 is not forwarded anywhere, in keeping with the lab's no-inbound-ports rule ([doc 01](./01-ztna-twingate.md)).
- **Secrets stay out of the repository.** The Administrator password, the directory-restore password and the test-user password were typed at prompts and appear in no script or file in this repository. Addresses are omitted from this document.
- **Clean shutdowns only.** The VM holds the Active Directory database, so it is shut down from inside Windows or with Proxmox's Shutdown, never with Stop.
- **Snapshot rollback is safe here for a specific reason.** With a single domain controller there is no replication partner, so restoring a snapshot cannot cause the replication faults it would in a multi-DC domain. That stops being true the day a second domain controller is added.

## Scope and limits

**Built and verified:** the domain, AD-integrated DNS with forwarding to the Pi-hole, the OU, group and user content, with a post-update baseline snapshot.

**Not built:**

- **Windows telemetry in Wazuh.** The domain controller's Security log (logons, failed logons, account lockouts) is the obvious next source. Not done.
- **Group Policy.** Nothing configured beyond the defaults.
- **Hybrid identity with Entra ID.** Conditional Access needs Entra ID P1, and every trial route checked required payment details, so this part is out of scope for now.
