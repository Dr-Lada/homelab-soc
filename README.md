# Home Lab & SOC Environment on Proxmox VE

## Overview

This repository documents the design, deployment, and operational tuning of my personal home lab and Security Operations Center (SOC). What began as single-purpose hardware (a Raspberry Pi running Pi-hole) has evolved into a monitored, redundant environment hosted on a dedicated Proxmox VE node.

The project has two goals:

1. **Infrastructure reliability** — high-availability core services (redundant DNS, Zero Trust remote access, automated disaster-recovery backups) with no single point of failure introduced by the lab itself.
2. **Security monitoring & triage** — a real detection pipeline: passive network IDS, centralized SIEM ingestion, a measured noise baseline, custom rule tuning verified with `wazuh-logtest`, and real-time alert delivery.

Every document below describes not just *what* was built, but *why* each decision was made, what broke along the way, and how it was root-caused — because the troubleshooting is the point.

> **Sanitization note.** Nothing in this repository identifies a real host or credential, and the omissions are deliberate rather than incidental:
>
> - **Addresses are placeholders.** The public WAN address is shown as `203.0.113.55` and observed third-party scanners as `198.51.100.x` — both RFC 5737 documentation ranges. Internal hosts use `192.168.0.0/24` examples that do not match the real layout.
> - **Webhook URLs, API keys, tokens and key material are placeholders**, without exception.
> - **Network-facing hardware is described by capability, not model.** The switch and router are given as "5-port managed switch with port mirroring" and "Wi-Fi 7 router" rather than part numbers. Those two devices are the only kit here adjacent to an untrusted network, and a model number is a lookup away from a CVE list. Internal compute hardware is named, because it is unreachable from outside and its specifications matter to the design decisions.
> - **Software versions are named**, because nothing in this lab accepts inbound connections — remote access is outbound-only ZTNA with no port forwarding anywhere. An attacker positioned to use a version number is already inside and can enumerate it directly, so withholding it would cost the reader detail while buying nothing.
>
> That last distinction is the point of the exercise: sanitization should follow the threat model rather than blanket-redacting anything that looks technical.

---

## Architecture

```
                        [ Internet / WAN ]
                                │
                          ┌─────┴─────┐
                          │    ONT    │
                          └─────┬─────┘
                                │
                    ┌───────────▼────────────┐
                    │  5-port managed switch │  WAN-side managed switch
                    │  (port mirroring)      │
                    └─────┬────────────┬─────┘
              WAN feed    │            │  Mirror feed (copy of all WAN traffic)
                    ┌─────▼─────┐ ┌────▼─────────────────────────────┐
                    │  Router   │ │  Proxmox VE host (MS-A2)         │
                    │ (Wi-Fi 7) │ │                                  │
                    └─────┬─────┘ │  vmbr0 (mgmt) ── all guests      │
                          │       │  vmbr1 (promisc, no IP,          │
                  LAN 192.168.0.0/24        MAC learning off)        │
                          │       │  ┌────▼────────┐                 │
        ┌─────────────────┤       │  │ Suricata VM │ ens19, passive  │
        │                 │       │  └────┬────────┘                 │
  ┌─────▼──────┐          │       │       │ eve.json (alerts)        │
  │ Primary    │          │       │  ┌────▼────────┐                 │
  │ Pi-hole    │          │       │  │ Wazuh SIEM  │ rules + triage  │
  │ (Pi Zero)  │          │       │  └────┬────────┘                 │
  └────────────┘          │       │       │ level 7+ only            │
  ┌────────────┐          │       │       ▼                          │
  │ Fedora     │◄─────────┼───────┤  Discord webhook (SOC channel)   │
  │ desktop    │  NFS     │       │                                  │
  │ (backup    │  backups │       │  Also hosts:                     │
  │  target)   │          │       │   ├─ Replica Pi-hole VM          │
  └────────────┘          │       │   ├─ nebula-sync LXC (DNS sync)  │
                          │       │   ├─ twingate-connector LXC      │
                          │       │   └─ dc01 VM (Windows AD lab)    │
                          │       └──────────────▲───────────────────┘
                          │                      │ outbound-only ZTNA
                          │             ┌────────┴────────┐
                          │             │ Remote client   │
                          │             │ (mobile/laptop) │
                          │             └─────────────────┘
```

---

## Project Index

| Document | Core technologies | Objective |
|---|---|---|
| [01 — Zero Trust Remote Access](./docs/01-ztna-twingate.md) | Twingate ZTNA, LXC, Debian | Per-resource remote access with zero open inbound ports |
| [02 — Network IDS](./docs/02-ids-suricata.md) | Suricata 8, port mirroring, Proxmox bridges | Passive inspection of all WAN traffic, wired and wireless |
| [03 — SIEM & Alert Triage](./docs/03-siem-wazuh-discord.md) | Wazuh, custom XML rules, Python, Discord webhooks | Baseline measurement, noise suppression, verified alert pipeline |
| [04 — Redundant DNS & Sync](./docs/04-dns-pihole-nebula.md) | Pi-hole v6, Nebula Sync, REST API, systemd timers | HA local DNS with automated config parity |
| [05 — Automated Backups](./docs/05-backups-proxmox-nfs.md) | Proxmox vzdump, NFS, Fedora | Disaster recovery for the entire virtualized stack |
| [06 — Endpoint Monitoring](./docs/06-endpoint-monitoring.md) | Wazuh agents, SCA, CIS benchmarks | Host-level telemetry and measured configuration baselines |
| [07 — Patch Management & Vulnerability Measurement](./docs/07-patch-management.md) | Wazuh vulnerability detection, unattended-upgrades, apt pinning | Automated patching with a measured feedback loop |
| [08 — Access & Credential Management](./docs/08-access-credential-management.md) | Proton Pass SSH agent (originally 1Password), OpenSSH, access review | No SSH keys at rest, per-use authorization, stale credential revoked |
| [09 — Windows Active Directory Lab](./docs/09-windows-ad-lab.md) | Windows Server 2025, AD DS, AD-integrated DNS, PowerShell, Proxmox vzdump and snapshots | A Windows domain controller that is built, verified, scripted and proven restorable from backup |
| [10 — Cloud Identity with Entra ID](./docs/10-entra-cloud-identity.md) *(work in progress)* | Microsoft Entra ID P2, Conditional Access, PIM, Azure RBAC, Log Analytics, KQL | Tenant administration and Conditional Access rolled out safely, measured with sign-in logs before enforcement |

---

## Key SOC Learnings & Milestones

* **Measured a real alert baseline before tuning.** Ran the full IDS→SIEM pipeline in soak mode for ~36 hours and analyzed ~30,000 alerts directly from `eve.json` before writing a single suppression rule — tuning decisions were driven by counts, not guesses.
* **Root-caused a direction-classification bug.** "Outbound TFTP" alerts turned out to be *inbound* internet scanners misclassified because `HOME_NET` was unset on a pre-NAT tap — on a WAN-side mirror, `HOME_NET` must be the public IP, not an RFC1918 range. Fixing it restored meaning to every direction-aware signature. ([doc 02](./docs/02-ids-suricata.md))
* **Learned how Wazuh rule precedence actually works.** File-order "suppression before promotion" silently failed; the reliable pattern is making demotion rules *children* of the promotion rule via `if_sid`. Verified end-to-end with `wazuh-logtest`. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Found ~1M silently dropped events/day.** Wazuh's JSON decoder was rejecting field-heavy Suricata events over its default 256-field limit — invisible except for `ossec.log` errors. Fixed via `analysisd.decoder_order_size` and verified the drop counter froze. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Caught the sensor going blind twice, and learned that an untested control is a hypothesis.** An ISP address change left `HOME_NET` stale, silently disabling every direction-aware signature for ~24 hours. Root-caused it, automated the fix, and added an hourly alert-volume floor check. Weeks later the sensor went blind again for an unrelated reason — and that check ran on schedule throughout and reported healthy every hour, because it buckets by clock hour against a floor set at ~18% of baseline, and a 68-minute outage split across two buckets never approached it. Added a second control measuring `capture.kernel_packets` directly every five minutes, then proved it by taking the capture interface down and confirming the alert arrived. ([doc 02](./docs/02-ids-suricata.md), [doc 03](./docs/03-siem-wazuh-discord.md))
* **A Linux bridge silently ate the mirror feed.** After a hypervisor reboot the sensor decoded ISP broadcast chatter and zero PPPoE — every packet of real traffic missing. The mirror delivers both directions into one bridge port, so the bridge learned the CPE and upstream router MACs there and then dropped every unicast frame addressed to them, because a bridge never forwards back out its ingress port. 778,663 of 785,463 packets discarded. The tell was that every surviving packet was broadcast or multicast. ([doc 02](./docs/02-ids-suricata.md))
* **Four suppression rules that had never once fired.** They carried no `if_sid`, which left them as top-level rules competing with the classifiers they were written to override — and when two independent rules match one event, traversal order decides, not intent. The proof was already in the alert stream: a rule meant to suppress reputation hits at level 0 sat alongside those same hits arriving at level 3. Removed rather than repaired; working equivalents already existed. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Measured patching instead of assuming it.** Vulnerability detection had been reporting an unpatched hypervisor for weeks — in the indexer, where nobody was looking. Patched every host, then watched findings fall from 4,708 to 1,791 with the index's delete counter confirming the drop was real. Roughly 40% survived on every host: CVEs acknowledged with no fix shipped. "Patch everything" gets you 60% of the way and then stops. ([doc 07](./docs/07-patch-management.md))
* **Zeros in a security dashboard mean one of two things.** A Fedora workstation reported 2,801 packages to inventory and matched zero CVEs — not a clean host, an unmeasured one, because vulnerability feeds are per-distribution. The SIEM server never appeared in its own inventory at all. Both are gaps in the coverage matrix rather than green cells. ([doc 06](./docs/06-endpoint-monitoring.md), [doc 07](./docs/07-patch-management.md))
* **Nothing in the lab restarted cleanly.** One hypervisor reboot surfaced three independent faults, each the same shape: no guest had start-on-boot configured, the capture interface had never been persisted, and the SIEM package repository had been left enabled so agents drifted ahead of their manager. All three had worked indefinitely and all three would have failed at the first power cut. Fixed, then verified by rebooting rather than by reading the config back — and validated for real when a mains power cut hit days later and everything returned unattended. ([doc 01](./docs/01-ztna-twingate.md), [doc 04](./docs/04-dns-pihole-nebula.md))
* **An access review found a stale root credential.** Migrating interactive SSH onto an agent-held key forced an inventory of which hosts trusted which keys — and turned up one granting root on the hypervisor, provisioned months earlier for a tool no longer in use, still fully valid. Two other keys on the same host looked equally deletable and turned out to be platform-generated. Revoked with verification between each step; no SSH private keys now sit on disk. ([doc 08](./docs/08-access-credential-management.md))
* **A snapshot of a busy Windows guest froze it.** A baseline snapshot of the new domain controller, taken from the Proxmox UI while the VM was running, logged a `guest-fsfreeze-thaw` timeout and then `TASK OK`. The snapshot existed, but the guest stopped answering the agent, dropped Remote Desktop and refused both Shutdown and Reboot until a rollback recovered it. The cause is not proven; baseline snapshots are now taken with the VM shut down. ([doc 09](./docs/09-windows-ad-lab.md))
* **A failing health check can be reporting an older incident.** `dcdiag` failed two tests that read the last 24 hours of event logs. One printed the unexpected shutdown left by that hung snapshot plus a repeating Secure Boot certificate notice; the other did not print its events, so the DFS Replication log was read directly: three start-up errors right after promotion, none since. Repeated once those events were more than 24 hours old, that test passed. ([doc 09](./docs/09-windows-ad-lab.md))
* **A restored domain controller looked broken until its network came back.** Restoring the backup into a copy and disconnecting its network, to avoid a duplicate identity, left the services running and the shares up, yet every Active Directory tool failed to find a server. Reconnecting it with the original shut down showed the same group members as the original. The likely cause is that a domain controller cannot find itself without its address. The same exercise showed the weekly job's `snapshot` mode is a risk for a running dc01. ([doc 09](./docs/09-windows-ad-lab.md))
* **Validated tuning in production, not just in a test harness.** Archived SIEM alerts show 778 demotion-rule hits in a single day — and revealed a competing IOC ruleset that had been quietly outranking the tuned rules for certain events. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Direction-aware alerting policy.** Inbound hits from reputation-listed IPs against a NAT'd WAN port are background radiation (logged quietly at level 3); *outbound* connections to those same IPs would indicate internal compromise and still escalate to level 7+.
* **Extended monitoring from the network to the endpoints.** Deployed agents across the lab's hosts for authentication, file-integrity, and inventory telemetry, and captured CIS benchmark baselines — then triaged the results rather than chasing the score, because a generic server checklist applied to a specialized appliance produces failures that would be actively harmful to "fix". ([doc 06](./docs/06-endpoint-monitoring.md))
* **Declined to monitor one host, with measurements.** A 237 MB agent on a 416 MB device serving network-wide DNS would have degraded the service being protected. Measured first, then consciously excluded and documented. ([doc 06](./docs/06-endpoint-monitoring.md))
* **Zero Trust everywhere.** No inbound ports anywhere in the lab — remote access is outbound-only, per-resource, identity-bound ZTNA.

## Two recurring patterns

Four independent subsystems in this repository fail the same way: **by going quiet.**

The IDS goes blind and produces fewer alerts, not errors. The SIEM's decoder drops a million events a day with no dashboard symptom. The backup job fails and notifies a mailbox nobody reads. A suppression rule stops matching and simply produces nothing, which is indistinguishable from working perfectly.

Each was found separately, and each remediation was the same in shape: alert on the *absence* of expected output rather than on the arrival of bad output. The lesson that took four occurrences to see clearly is that **"how would I know if this stopped working?" is a design question, not a post-incident one.**

The second pattern appeared later. **Consolidation creates dependencies that cost nothing until something restarts.** Moving the remote-access connector and the primary DNS resolver onto the hypervisor was correct on every axis except availability — and that axis stayed invisible for months, because nothing had restarted. A physical device reboots itself; a guest reboots only if someone told the host to start it.

## Repository Structure

```
.
├── README.md
├── scripts/
│   ├── New-LabUsers.ps1
│   └── users.sample.csv
└── docs/
    ├── 01-ztna-twingate.md
    ├── 02-ids-suricata.md
    ├── 03-siem-wazuh-discord.md
    ├── 04-dns-pihole-nebula.md
    ├── 05-backups-proxmox-nfs.md
    ├── 06-endpoint-monitoring.md
    ├── 07-patch-management.md
    ├── 08-access-credential-management.md
    ├── 09-windows-ad-lab.md
    └── 10-entra-cloud-identity.md
```
