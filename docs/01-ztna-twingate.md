# 01 — Zero Trust Remote Access (Twingate)

## Overview

This project replaces traditional "port forward + VPN" remote access with a **Zero Trust Network Access (ZTNA)** model using [Twingate](https://www.twingate.com/). Instead of opening inbound ports on the router or granting full-subnet VPN access, each internal service is individually defined as a **Resource**, reachable only by an authenticated user in an authorized **Group**, over an outbound-only connection.

The connector originally ran on a Raspberry Pi Zero 2 W and was later migrated to a dedicated LXC container on the Proxmox host as the lab grew — documented below as a deliberate architectural evolution, not a fix for something broken.

## Why ZTNA instead of a traditional VPN

A conventional home VPN setup typically requires:

- Port forwarding on the router — an open inbound port, i.e. permanent attack surface
- Broad access to the entire local subnet once a client connects

Twingate's model instead uses an **outbound-only connector**: a lightweight agent inside the network that establishes an outbound connection to Twingate's relay infrastructure. No inbound firewall rules exist at all. Access is granted **per resource**, tied to identity and group policy rather than "anyone with the VPN password."

In practice:

- No open ports on the home router
- A compromised or lost device exposes only the specific resources its user was granted — not the LAN
- Access is revocable centrally and instantly, per resource, per user

## Architecture

```
                  ┌────────────────────────┐
                  │  Twingate Cloud /      │
                  │  Control Plane (AuthN) │
                  └───────────┬────────────┘
                              │ outbound TLS only
┌─────────────────────────────▼─────────────────────────────┐
│ Home lab subnet (192.168.0.0/24)                          │
│                                                           │
│   Proxmox VE host                                         │
│   ┌──────────────────────────┐                            │
│   │ LXC: twingate-connector  │──► reaches Resources       │
│   │ (Debian 13, vmbr0)       │     over the LAN:          │
│   └──────────────────────────┘     ├─ Proxmox UI (:8006)  │
│                                    ├─ Pi-hole admin (:80) │
│                                    └─ Desktop SSH (:22)   │
└─────────────────────────────▲─────────────────────────────┘
                              │ authenticated, per-resource
                     ┌────────┴─────────┐
                     │ Twingate client  │
                     │ (phone/laptop,   │
                     │  off-network)    │
                     └──────────────────┘
```

## Environment

| Component | Details |
|---|---|
| Connector host | LXC container (`twingate-connector`) on Proxmox VE — Debian 13, 1 vCPU, 512 MB RAM, `vmbr0` |
| Deployment method | systemd service (`twingate-connector.service`) via Twingate's Linux deploy script |
| Remote Network | `home-lab` (On-Premise) |
| Resources | Physical Pi-hole (`:80`), Fedora desktop (`:22`), Proxmox web UI (`:8006`) |
| Access policy | `homelab-admin` group, directly assigned per resource |
| Previous connector host | Raspberry Pi Zero 2 W (retired after migration) |

## Why the connector was migrated off the Pi

The original deployment ran the connector on the same Pi Zero 2 W hosting Pi-hole — a reasonable start, but it tied core remote-access infrastructure to the most resource-constrained device in the lab. Once a dedicated Proxmox host existed, the connector moved into its own lightweight LXC container there.

**Why an LXC, not the Proxmox host directly:** the hypervisor OS should stay minimal and dedicated to virtualization. Third-party services belong in guests; an LXC gives the connector proper isolation at negligible overhead.

**Zero-downtime cutover:** both connectors (Pi and LXC) ran simultaneously on the same Remote Network, were independently verified, and only then was the Pi's connector decommissioned — no gap in remote access at any point.

## Setup steps (migration)

1. Created the `twingate-connector` LXC (Debian 13 template, 1 vCPU, 512 MB, `vmbr0`, DHCP).
2. Installed baseline tooling (`curl`, `sudo`).
3. In the Twingate Admin Console, added a new Connector to `home-lab` (Linux deployment), generating fresh Access + Refresh tokens.
4. Ran the generated install command in the container.
5. Watched the connector transition `Offline → Authentication → Online` via `journalctl`; confirmed **Connected** in the console with both connectors live.
6. Added the Proxmox web UI (`:8006`) as a new Resource under the `homelab-admin` policy.
7. Verified end-to-end from a phone on mobile data (Wi-Fi off): both pre-existing and new resources reachable.
8. Decommissioned the Pi connector (`systemctl stop` + `disable`), then removed it from the console.

## Verification

- [x] New connector (LXC) shows Connected with zero open inbound firewall ports
- [x] Existing resources remained reachable throughout the migration — no access gap
- [x] New resource (Proxmox web UI) scoped to port 8006, reachable remotely
- [x] End-to-end test from mobile data confirmed for all resources
- [x] Old Pi connector cleanly decommissioned
- [x] Negative-access test: confirmed from an external network (mobile data) that an internal host *not* defined as a Resource is unreachable through the client — the ZTNA boundary only opens what is explicitly granted

## Lessons learned

- A brief period of apparent "slowness" during testing was an authentication prompt waiting for input, not a performance problem — check whether something is waiting on *you* before troubleshooting infrastructure.
- Running two connectors on one Remote Network during migration is a clean, low-risk cutover pattern — Twingate doesn't force one at a time.
- Third-party services on a Proxmox host belong in a VM or LXC, never on the hypervisor itself — the same principle applied consistently across this lab (Suricata, Nebula Sync, this connector).

## Next steps

- Consider exposing the replica Pi-hole and Suricata VMs as individual Resources if direct access becomes useful beyond the Proxmox console
