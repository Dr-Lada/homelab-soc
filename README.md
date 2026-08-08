# Home Lab & SOC Environment on Proxmox VE

## Overview

This repository documents the design, deployment, and operational tuning of my personal home lab and Security Operations Center (SOC). What began as single-purpose hardware (a Raspberry Pi running Pi-hole) has evolved into a monitored, redundant environment hosted on a dedicated Proxmox VE node.

The project has two goals:

1. **Infrastructure reliability** — high-availability core services (redundant DNS, Zero Trust remote access, automated disaster-recovery backups) with no single point of failure introduced by the lab itself.
2. **Security monitoring & triage** — a real detection pipeline: passive network IDS, centralized SIEM ingestion, a measured noise baseline, custom rule tuning verified with `wazuh-logtest`, and real-time alert delivery.

Every document below describes not just *what* was built, but *why* each decision was made, what broke along the way, and how it was root-caused — because the troubleshooting is the point.

> **Sanitization note:** All IP addresses in this repository are examples. The public WAN address is shown as `203.0.113.55` (RFC 5737 documentation range) and internal hosts use generic `192.168.0.0/24` examples. Webhook URLs, tokens, and credentials are placeholders.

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
                    │  TP-Link TL-SG105E     │  WAN-side managed switch
                    │  (port mirroring)      │
                    └─────┬────────────┬─────┘
              WAN feed    │            │  Mirror feed (copy of all WAN traffic)
                    ┌─────▼─────┐ ┌────▼─────────────────────────────┐
                    │  Router   │ │  Proxmox VE host (MS-A2)         │
                    │  (BE550)  │ │                                  │
                    └─────┬─────┘ │  vmbr0 (mgmt) ── all guests      │
                          │       │  vmbr1 (promisc, no IP)          │
                  LAN 192.168.0.0/24      │                          │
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
                          │       │   └─ twingate-connector LXC      │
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
| [02 — Network IDS](./docs/02-ids-suricata.md) | Suricata 7, port mirroring, Proxmox bridges | Passive inspection of all WAN traffic, wired and wireless |
| [03 — SIEM & Alert Triage](./docs/03-siem-wazuh-discord.md) | Wazuh, custom XML rules, Python, Discord webhooks | Baseline measurement, noise suppression, verified alert pipeline |
| [04 — Redundant DNS & Sync](./docs/04-dns-pihole-nebula.md) | Pi-hole v6, Nebula Sync, REST API, systemd timers | HA local DNS with automated config parity |
| [05 — Automated Backups](./docs/05-backups-proxmox-nfs.md) | Proxmox vzdump, NFS, Fedora | Disaster recovery for the entire virtualized stack |
| [06 — Endpoint Monitoring](./docs/06-endpoint-monitoring.md) | Wazuh agents, SCA, CIS benchmarks | Host-level telemetry and measured configuration baselines |

---

## Key SOC Learnings & Milestones

* **Measured a real alert baseline before tuning.** Ran the full IDS→SIEM pipeline in soak mode for ~36 hours and analyzed ~30,000 alerts directly from `eve.json` before writing a single suppression rule — tuning decisions were driven by counts, not guesses.
* **Root-caused a direction-classification bug.** "Outbound TFTP" alerts turned out to be *inbound* internet scanners misclassified because `HOME_NET` was unset on a pre-NAT tap — on a WAN-side mirror, `HOME_NET` must be the public IP, not an RFC1918 range. Fixing it restored meaning to every direction-aware signature. ([doc 02](./docs/02-ids-suricata.md))
* **Learned how Wazuh rule precedence actually works.** File-order "suppression before promotion" silently failed; the reliable pattern is making demotion rules *children* of the promotion rule via `if_sid`. Verified end-to-end with `wazuh-logtest`. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Found ~1M silently dropped events/day.** Wazuh's JSON decoder was rejecting field-heavy Suricata events over its default 256-field limit — invisible except for `ossec.log` errors. Fixed via `analysisd.decoder_order_size` and verified the drop counter froze. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Caught the sensor going blind — and built the control that makes it impossible to miss again.** An ISP address change left `HOME_NET` stale, silently disabling every direction-aware signature for ~24 hours; alert volume fell from ~900/hour to ~1/hour with no error anywhere. Root-caused, automated the fix, and added an hourly detection-health floor check that alerts when the sensor *stops* producing alerts. ([doc 02](./docs/02-ids-suricata.md), [doc 03](./docs/03-siem-wazuh-discord.md))
* **Validated tuning in production, not just in a test harness.** Archived SIEM alerts show 778 demotion-rule hits in a single day — and revealed a competing IOC ruleset that had been quietly outranking the tuned rules for certain events. ([doc 03](./docs/03-siem-wazuh-discord.md))
* **Direction-aware alerting policy.** Inbound hits from reputation-listed IPs against a NAT'd WAN port are background radiation (logged quietly at level 3); *outbound* connections to those same IPs would indicate internal compromise and still escalate to level 7+.
* **Extended monitoring from the network to the endpoints.** Deployed agents across the lab's hosts for authentication, file-integrity, and inventory telemetry, and captured CIS benchmark baselines — then triaged the results rather than chasing the score, because a generic server checklist applied to a specialized appliance produces failures that would be actively harmful to "fix". ([doc 06](./docs/06-endpoint-monitoring.md))
* **Declined to monitor one host, with measurements.** A 237 MB agent on a 416 MB device serving network-wide DNS would have degraded the service being protected. Measured first, then consciously excluded and documented. ([doc 06](./docs/06-endpoint-monitoring.md))
* **Zero Trust everywhere.** No inbound ports anywhere in the lab — remote access is outbound-only, per-resource, identity-bound ZTNA.

## Repository Structure

```
.
├── README.md
└── docs/
    ├── 01-ztna-twingate.md
    ├── 02-ids-suricata.md
    ├── 03-siem-wazuh-discord.md
    ├── 04-dns-pihole-nebula.md
    ├── 05-backups-proxmox-nfs.md
    └── 06-endpoint-monitoring.md
```
