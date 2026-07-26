# 04 — Redundant DNS & Automated Sync (Pi-hole v6 + Nebula Sync)

## Overview

This project adds redundancy to network-wide DNS/ad-blocking by running a second Pi-hole instance as a Proxmox VM alongside the original physical Pi Zero 2 W, with the two kept in automatic configuration parity by [Nebula Sync](https://github.com/lovelaze/nebula-sync) — a modern tool built for Pi-hole v6's REST API, replacing the archived, v6-incompatible Gravity Sync.

## Why redundancy, and why sync

A single Pi-hole is a single point of failure for the entire network's name resolution — not just ad-blocking. If it's down for any reason, every device loses DNS. Two independent instances as primary/secondary DNS on the router means either can go down with zero impact.

But redundancy alone creates a subtler problem: since the router alternates between resolvers, two instances with *different* configurations produce **inconsistent answers for the same query** depending on which one responds. This wasn't hypothetical — it surfaced as a real incident (below) and is why automated sync was added instead of treating the instances as "close enough."

## The incident that motivated it

After configuring both instances as primary/secondary DNS, YouTube videos began freezing and stuttering intermittently. Query Log analysis first suggested a blocked ad-domain (the commonly reported Pi-hole + YouTube interaction) — but testing with **only one Pi-hole active at a time** isolated the real cause: with either single instance, YouTube worked normally. The problem was inconsistency *between* the two, not either individually. Their lists and versions had drifted apart from manual, ad-hoc mirroring.

## Architecture

```
        ┌─────────────────────────┐
        │  Router (BE550)         │
        │  Primary DNS:   .11     │
        │  Secondary DNS: .12     │
        └───────────┬─────────────┘
                    │
     ┌──────────────┴──────────────┐
     │                             │
┌────▼────────────────┐   ┌────────▼─────────────┐
│ Primary Pi-hole     │   │ Replica Pi-hole      │
│ (physical Pi Zero   │   │ (Debian 13 VM,       │
│  2 W) 192.168.0.11  │   │  Proxmox) .12        │
└────────▲────────────┘   └────────▲─────────────┘
         │    REST API (app passwords)  │
         └────────────┬─────────────────┘
                      │
          ┌───────────▼────────────┐
          │ nebula-sync LXC        │
          │ systemd timer: 6h      │
          └────────────────────────┘
```

Nebula Sync runs in its own small LXC — not on either Pi-hole — and periodically pushes the primary's full configuration (Pi-hole's own Teleporter export/import, over the API) to the replica.

## Environment

| Component | Details |
|---|---|
| Primary | Physical Pi Zero 2 W (`192.168.0.11`) |
| Replica | Debian 13 VM on Proxmox (`192.168.0.12`) |
| Sync tool | Nebula Sync (dedicated LXC, native binary, no Docker) |
| Auth | Per-instance **app passwords** — not the main admin credential |
| Schedule | Every 6 hours via `nebula-sync.timer` |
| Scope | Full sync (Teleporter) + config sync + gravity rebuild on replica |

## Deployment decisions worth noting

**Nebula Sync over Gravity Sync** — Gravity Sync is archived and incompatible with Pi-hole v6; Nebula Sync is purpose-built for the v6 REST API rather than SSH-copying files.

**App passwords, not the admin password** — the sync tool's access is scoped and independently revocable.

**Dedicated LXC** — consistent with the lab-wide pattern (Twingate connector, Suricata): every service gets its own minimal container, nothing bolted onto other guests or the hypervisor.

**systemd `.service` + `.timer` over cron** — clean status and log visibility via `systemctl status` / `journalctl`:

```ini
[Unit]
Description=Run Nebula Sync every 6 hours

[Timer]
OnCalendar=*-*-* 00/6:00:00
Persistent=true

[Install]
WantedBy=timers.target
```

## Setup steps

1. Deployed the replica as a Debian 13 VM on Proxmox (`vmbr0`), standard Pi-hole installer.
2. Reserved a static DHCP lease for it on the router.
3. Set the router's DNS to both instances — this is what surfaced the YouTube incident above.
4. Generated an app password on each instance (Settings → Web Interface/API).
5. Created the `nebula-sync` LXC and installed the binary directly.
6. Configured `/etc/nebula-sync/.env` with both instance addresses, app passwords, `FULL_SYNC=true`, `RUN_GRAVITY=true`.
7. **Troubleshot a `403 Forbidden`** on the replica — Pi-hole v6 requires explicit elevated privileges before app-password sessions may perform Teleporter-level (destructive) operations. The controlling setting isn't reliably toggleable from the web UI when the current session itself lacks the permission (a chicken-and-egg lock); resolved via CLI on **both** instances:
   ```bash
   sudo pihole-FTL --config webserver.api.app_sudo true
   ```
8. Discovered and corrected a **version mismatch** (the physical Pi was behind on Core/FTL/Web) via `pihole -up`, removing a second potential source of inconsistent answers.
9. Ran a manual sync and confirmed the full chain: authentication → Teleporter → config sync → gravity rebuild → session cleanup.
10. Enabled the systemd service + timer for automated 6-hour syncs.

## Verification

- [x] Manual sync completes end-to-end (`Sync completed`)
- [x] Timer active and scheduled (`systemctl status nebula-sync.timer`)
- [x] Blocklists and domain counts match between primary and replica
- [x] A change on primary (new allowlist entry) propagates to the replica on sync
- [x] YouTube and general browsing show no inconsistency symptoms with both resolvers active

## Lessons learned

- A seemingly unrelated symptom (video stuttering) was a DNS consistency issue — "the network is slow" complaints deserve a DNS-specific check, especially with multiple resolvers in play.
- Pi-hole v6's permission model distinguishes session types for destructive operations; `webserver.api.app_sudo` is the specific, poorly-surfaced knob.
- Version parity matters before automating replication between two instances of anything — resolving the mismatch early avoided a second, compounding source of drift.
- Changing **one variable at a time** (one resolver active, then the other) was the step that isolated the true cause instead of accepting the first plausible explanation.

## Next steps

- Directly verify DoH/DoT upstream settings survive sync as expected
- Revisit the 6-hour cadence if faster propagation of manual changes becomes desirable
