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
| Start-on-boot | `onboot=1`, startup order 2 — second only to DNS |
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

## The trade that came with the migration

Moving the connector into a guest was the right call for isolation and resources. It also introduced a dependency that was not obvious at the time and went unnoticed for months: **the connector is now a guest on the same host it provides access to.**

That was fine while nothing restarted. Then the hypervisor was rebooted for the first time in forty days, and every guest came back stopped — because none had `onboot` configured. The connector included.

The sharp version of the problem: **reboot the hypervisor over Twingate and you cut the branch you are sitting on.** The connector goes down with the host, does not come back, and there is no remote path to start it. Recovery would require physical access. On the Pi Zero this could not have happened, because the Pi was an independent device that boots itself.

Nothing had gone wrong. Nothing would have gone wrong until the first unattended restart, which is precisely when remote access matters most.

Fixed with a deliberate startup order rather than simply enabling `onboot` everywhere:

```bash
pct set <connector> --onboot 1 --startup order=2,up=10
```

DNS starts first so everything can resolve; **the connector starts second, before the SIEM and the sensor**, so that if a later guest fails there is still a way in to fix it. Ordering an availability dependency ahead of the things that depend on it is the whole point.

Verified the only way that means anything — by rebooting the host and confirming the connector returned and the resources were reachable from mobile data without anyone touching it.

**Then validated for real.** A mains power cut took the whole lab down some days later. Every guest returned unattended, in order, connector included. That is the difference between a configuration that is believed to work and one that has been observed working.

Two habits fell out of this and now apply lab-wide:

- Anything that provides *access* to a system must come back before the things it provides access to.
- Never reboot the hypervisor through the connector the hypervisor hosts. Do it from the LAN, or from the Proxmox console, which needs no guest running at all.

## Verification

- [x] New connector (LXC) shows Connected with zero open inbound firewall ports
- [x] Existing resources remained reachable throughout the migration — no access gap
- [x] New resource (Proxmox web UI) scoped to port 8006, reachable remotely
- [x] End-to-end test from mobile data confirmed for all resources
- [x] Old Pi connector cleanly decommissioned
- [x] Negative-access test: confirmed from an external network (mobile data) that an internal host *not* defined as a Resource is unreachable through the client — the ZTNA boundary only opens what is explicitly granted
- [x] **Connector survives a host restart** — `onboot` set with startup order 2, verified by rebooting rather than by reading the config
- [x] **Validated by an unplanned power cut** — connector returned with no intervention

## Lessons learned

- A brief period of apparent "slowness" during testing was an authentication prompt waiting for input, not a performance problem — check whether something is waiting on *you* before troubleshooting infrastructure.
- Running two connectors on one Remote Network during migration is a clean, low-risk cutover pattern — Twingate doesn't force one at a time.
- Third-party services on a Proxmox host belong in a VM or LXC, never on the hypervisor itself — the same principle applied consistently across this lab (Suricata, Nebula Sync, this connector).
- **Consolidation creates dependencies, and they are easy to miss because they cost nothing until something restarts.** Moving the connector from an independent device into a guest was correct on every axis except availability, and that axis stayed invisible for months. The gain was real; so was the trade, and it should have been written down at the time rather than discovered by a reboot.
- **Remote access infrastructure needs a recovery path that does not depend on itself.** The Proxmox console serves that role here — it requires no guest to be running and no connector to be up. Every remote-access design needs an answer to "how do I fix this if this is what's broken?"
- **Boot order is a design decision, not a detail.** Access before workloads, DNS before everything.

## Next steps

- Consider exposing the replica Pi-hole and Suricata VMs as individual Resources if direct access becomes useful beyond the Proxmox console
- Evaluate whether a second connector on independent hardware is worth the complexity, so remote access survives losing the hypervisor entirely rather than merely surviving its reboot
