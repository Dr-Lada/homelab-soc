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
| Start-on-boot | Pi-hole VM: `onboot=1`, startup order **1** · nebula-sync LXC: `onboot=1`, order 5 |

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

## Operational changes after several weeks of running

### Role reversal: the VM became primary

The original topology made the physical Pi the primary and the VM the replica, reflecting the order they were built in rather than their capabilities. Two things made that ordering wrong in hindsight: the VM runs on an always-on hypervisor with far more headroom, while the physical Pi is a Raspberry Pi Zero 2 W that proved too resource-constrained to even run an endpoint agent ([doc 06](./06-endpoint-monitoring.md)).

The router's DNS order was swapped, and — more importantly — **the sync direction was reversed**. That second part is the one that actually matters: whichever instance is configured as `PRIMARY` is the source of truth, and the next sync overwrites the other. Changing the router without changing the sync would have meant making configuration changes on the VM and having them silently reverted every six hours.

Worth being precise about what the primary/secondary designation does and doesn't buy: clients do not reliably prefer the first resolver. Most alternate, or race both and take the fastest answer. The practical benefit is a clearer mental model and the freedom to load the constrained device more lightly — not a guarantee that the VM handles most queries.

### A two-scheduler conflict, hiding in plain sight

Checking the sync timer during that work produced an alarming result:

```text
NEXT  LEFT  LAST                          PASSED             UNIT
-     -     Tue 2026-07-21 18:00:22 UTC   2 weeks 3 days ago nebula-sync.timer
```

No next run scheduled, nothing fired in over two weeks. The obvious conclusion — syncing had silently stopped — was wrong. The service journal showed successful syncs every six hours, right up to that morning.

Both observations were true, and the explanation is that **two schedulers were running**:

- A `CRON` variable in the environment file activated the sync tool's own *internal* scheduler
- A systemd `.timer` unit was configured to run the same tool

When the timer fired once, weeks earlier, the process started, read its internal cron setting, and **never exited**. systemd therefore considered the oneshot service to be permanently "activating", which meant the timer could never fire again. One scheduler was doing all the work; the other was jammed open behind it.

The redundancy was harmless. The consequence was not: **a long-lived process pins its configuration at start time.** The sync direction had just been reversed in the environment file, but the running process had loaded the old configuration weeks earlier and was still faithfully syncing the wrong way round. Only the manual test run picked up the change.

The fix was to remove the internal `CRON` setting and let systemd own the schedule exclusively:

```bash
sed -i '/^CRON=/d' /etc/nebula-sync/.env
systemctl restart nebula-sync.service
```

The service then ran once, exited `0/SUCCESS`, and the timer scheduled a real next run. One scheduler, visible in `systemctl list-timers`, and configuration re-read on every execution.

### Right-sizing the blocklists

A gravity update began reporting one source as inaccessible. Investigation showed the URL was live and healthy — but also that the local cached copy held **2.3 million entries**, and the combined database across all lists had reached **2.67 million domains**.

That volume was doing very little extra work. The list in question was a maximal threat-intelligence feed running *alongside* a curated list that already covers the overwhelming majority of real-world threats. The marginal protection was small; the costs were not — long gravity rebuilds, substantial memory pressure on a 416 MB device, and a wider surface for false positives.

Dropping it took the database from ~2.67 million to roughly 340,000 domains. Both instances rebuild gravity quickly now, and the constrained device is no longer holding millions of long-tail entries in memory for threats it will never encounter.

One follow-up detail: after the sync propagated the list change, the replica reported an error counting its gravity domains — the pushed configuration had landed but its database rebuild had not completed cleanly. Running `pihole -g` directly on that instance resolved it. Config replication and database rebuild are separate steps, and the second can fail independently of the first.

### Credential rotation

The API app passwords used by the sync tool were rotated on both instances and updated in the environment file, then verified with a manual sync run. Not prompted by any incident — application credentials that have been read, copied, or pasted anywhere should be treated as spent, and rotating them is a two-minute operation.

### The redundancy had a hole in it

Promoting the VM to primary made sense on capability grounds. It also quietly moved the more capable resolver onto a platform that, unlike the physical Pi, **does not restart itself**.

That went unnoticed until the hypervisor was rebooted for the first time in forty days and every guest came back stopped — none had `onboot` configured. The Pi Zero would have returned on its own the moment power came back, because it is an independent device. The VM would not, and neither would the sync container.

So the actual failure mode was worse than losing one resolver. After any host restart the network would have been left with **one Pi-hole and no sync**, running whatever configuration it happened to hold, with the designated source of truth offline — the exact configuration-drift scenario this project was built to prevent, reintroduced through an availability gap rather than a sync failure.

Fixed with explicit boot ordering, and **DNS deliberately placed first**:

```bash
qm set <pihole-vm>   --onboot 1 --startup order=1,up=15
pct set <nebula-sync> --onboot 1 --startup order=5
```

DNS starts before anything else on the host, because every other guest may want to resolve names as it comes up. The sync container starts last, after both Pi-hole instances are reachable — a sync that fires against a resolver that has not finished booting is a wasted run at best.

Verified by rebooting the host rather than by reading the configuration back, then **validated for real by a mains power cut** some days later: both resolvers and the sync container returned unattended, in order, with nobody present.

One detail worth noting given `Persistent=true` on the timer: after a host restart the sync fires a catch-up run within seconds of the container booting. That is desirable here — it re-establishes parity immediately — but it is the same behaviour that made a restored backup clone attempt a live sync during a restore test ([doc 05](./05-backups-proxmox-nfs.md)). A persistent timer means a freshly booted instance acts immediately, whether or not it should.

## Verification

- [x] Manual sync completes end-to-end (`Sync completed`)
- [x] Timer active and scheduled (`systemctl status nebula-sync.timer`)
- [x] Blocklists and domain counts match between primary and replica
- [x] A change on primary (new allowlist entry) propagates to the replica on sync
- [x] YouTube and general browsing show no inconsistency symptoms with both resolvers active
- [x] **Both DNS instances and the sync container survive a host restart** — `onboot` with explicit ordering, verified by rebooting
- [x] **Validated by an unplanned power cut** — everything returned unattended, DNS first

## Lessons learned

- A seemingly unrelated symptom (video stuttering) was a DNS consistency issue — "the network is slow" complaints deserve a DNS-specific check, especially with multiple resolvers in play.
- Pi-hole v6's permission model distinguishes session types for destructive operations; `webserver.api.app_sudo` is the specific, poorly-surfaced knob.
- Version parity matters before automating replication between two instances of anything — resolving the mismatch early avoided a second, compounding source of drift.
- Changing **one variable at a time** (one resolver active, then the other) was the step that isolated the true cause instead of accepting the first plausible explanation.
- **A long-running process holds the configuration it started with.** Editing a config file changes what the *next* start reads, not what the current process believes.
- **Two schedulers for one job is worse than either alone.** Not because of the duplicated work, but because the visible one appeared broken while the invisible one silently owned the behaviour.
- **More blocklist entries is not more security.** Two and a half million extra domains bought negligible additional protection while costing rebuild time, memory on the weakest device, and false-positive surface.
- **Configuration replication and state rebuild are separate failure domains.** The list change replicated successfully while the database rebuild that depended on it did not.
- **Redundancy across two platforms is only redundancy if both recover independently.** A physical device reboots itself; a virtual machine reboots only if someone told the hypervisor to start it. Two instances on unequal footing look identical on a diagram and behave very differently after a power cut.
- **Moving a service to better hardware can move it to worse availability**, and the trade is invisible until something restarts. Worth asking of any promotion or consolidation: what did this become dependent on that it wasn't before?

## Next steps

- Directly verify DoH/DoT upstream settings survive sync as expected
- Revisit the 6-hour cadence if faster propagation of manual changes becomes desirable
- Consider whether the sync should run a verification pass after a host restart rather than relying on the catch-up run alone
