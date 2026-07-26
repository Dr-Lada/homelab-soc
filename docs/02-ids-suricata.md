# 02 — Network Intrusion Detection (Suricata)

## Overview

This project adds passive network intrusion detection to the home lab: [Suricata](https://suricata.io/) runs in a Proxmox VM and inspects a mirrored copy of **all traffic entering and leaving the network** against the Emerging Threats Open ruleset — the same fundamental NSM approach used in production SOC environments.

It builds directly on the ZTNA project ([doc 01](./01-ztna-twingate.md)) and extends the lab from "securely reachable" to "actively monitored."

## Why a passive IDS instead of an inline IPS

Two architectures were considered:

- **Inline (IPS)** — sits in the traffic path and can block, but becomes a single point of failure: if the sensor dies, the network loses internet.
- **Passive (IDS) via port mirroring** — receives a *copy* of traffic from a switch mirror port. It sees everything, blocks nothing, and its failure has zero impact on the network.

This is a home network relied on daily, and the goal is detection and alert-triage practice (core SOC L1 work), not building a firewall. Passive was the deliberate choice: the router's NAT/firewall keeps providing baseline protection; Suricata adds visibility on top without new failure risk.

## Architecture and mirror placement

```
[ ONT ] ──► [ TL-SG105E managed switch ] ──► [ Router WAN (PPPoE) ]
                    │
                    │ mirror port (ingress + egress copy of the WAN link)
                    ▼
        [ Proxmox host physical NIC ]
                    │
          ┌─────────▼─────────┐
          │ vmbr1              │  no IP, promiscuous, mirror-only
          └─────────┬─────────┘
                    │
          ┌─────────▼─────────┐
          │ Suricata VM        │
          │ ens19 (no IP)      │──► /var/log/suricata/eve.json
          └───────────────────┘
```

**Key placement decision — WAN side, not LAN side.** The switch sits *between the ONT and the router*. Wi-Fi devices connect to the router's radio and never touch a LAN-side switch, so a LAN-side mirror would miss all wireless traffic. Every device's traffic, wired or wireless, must cross this single WAN link to reach the internet — mirroring there guarantees full visibility.

This placement has consequences for configuration (see *HOME_NET on a pre-NAT tap* below) and one known limitation (see *Known limitations*).

## Environment

| Component | Details |
|---|---|
| Switch | TP-Link TL-SG105E (5-port, ingress+egress port mirroring) |
| Mirror config | Source: router-facing WAN link · Destination: Proxmox host NIC |
| Hypervisor | Proxmox VE 9.2 on Minisforum MS-A2 (Ryzen 9 8945HX, 16c/32t) |
| Bridges | `vmbr0` — management, DHCP, internet · `vmbr1` — no IP, promiscuous, mirror feed only |
| Suricata VM | Debian 13, 2 vCPU, 2 GB RAM, 32 GB disk |
| Suricata | 7.x (Debian repository package) |
| Ruleset | Emerging Threats Open via `suricata-update` (~52,000 signatures, 0 failed) |

## Key configurations

### Promiscuous bridge (`/etc/network/interfaces` on the Proxmox host)

Mirrored frames are addressed to MACs the bridge doesn't own; without promiscuous mode the bridge silently drops them before the VM ever sees a packet (this was a real failure during setup — Suricata captured nothing until it was enabled):

```text
auto vmbr1
iface vmbr1 inet manual
    bridge-ports <mirror-facing NIC>
    bridge-stp off
    bridge-fd 0
    post-up ip link set vmbr1 promisc on
```

### HOME_NET on a pre-NAT tap (`/etc/suricata/suricata.yaml`)

This is the most important — and least obvious — configuration on this sensor.

Because the mirror sits on the **WAN side of the router**, every packet Suricata sees has already been NAT'd. The "internal" address from the sensor's point of view is the **public WAN IP**, not any RFC1918 range. That means both common defaults are wrong here:

- `HOME_NET: any` — direction-aware rules can't distinguish inbound from outbound at all
- `HOME_NET: [192.168.0.0/24, ...]` (the usual guidance) — never matches a single packet on this tap

Correct configuration for this topology:

```yaml
vars:
  address-groups:
    HOME_NET: "[203.0.113.55/32]"     # the current public WAN IP
    EXTERNAL_NET: "!$HOME_NET"

af-packet:
  - interface: ens19
    cluster-id: 99
    cluster-type: cluster_flow
    defrag: yes
```

**How this was discovered (real incident):** during baseline analysis ([doc 03](./03-siem-wazuh-discord.md)), six `ET TFTP Outbound TFTP Read Request` alerts fired — apparently something inside the network pulling files over TFTP, worth investigating. Extracting the flows showed the opposite:

```
104.218.161.102 → 203.0.113.55:69
147.185.132.40  → 203.0.113.55:69     # Palo Alto Cortex Xpanse research scanner
65.49.1.70      → 203.0.113.55:69
```

External internet scanners probing the WAN for open TFTP — *inbound* traffic wearing an *outbound* signature, because with `HOME_NET: any` the rule's directional constraint was meaningless. Fixing `HOME_NET` to the WAN /32 restored correct direction classification for the entire ruleset, which was verified by re-checking live alerts afterwards (own WAN IP as source on outbound DNS/STUN, external IPs as source on inbound scans).

**Caveat:** on a residential connection the WAN IP can change. If it does, this value must be updated or direction classification silently degrades again. A small automation that rewrites the variable on IP change is tracked as future work.

### Ruleset maintenance

```bash
sudo suricata-update
sudo systemctl reload suricata
```

Config is always validated before (re)starting the service:

```bash
sudo suricata -T -c /etc/suricata/suricata.yaml -v
```

## Setup steps

1. Configured port mirroring on the switch: source = router-facing WAN link, destination = Proxmox host connection.
2. Installed Proxmox VE on the MS-A2 (SVM + IOMMU enabled in BIOS first, Secure Boot off).
3. Built `vmbr0` (management) and `vmbr1` (mirror — no IP, promiscuous, persistent).
4. Created the Debian 13 VM with two NICs, one per bridge; SSH server only, no desktop.
5. Installed Suricata via `apt`; pointed `af-packet` at `ens19`.
6. Set `HOME_NET`/`EXTERNAL_NET` for the pre-NAT topology (see above — corrected after the TFTP incident).
7. Pulled the ET Open ruleset with `suricata-update`.
8. Validated with `suricata -T`, then enabled and started the service.
9. Verified live capture end-to-end by tailing `eve.json` — real traffic tagged `"in_iface":"ens19"`.

## Verification

- [x] Mirror port active, traffic flowing
- [x] `vmbr1` promiscuous and persistent across reboots
- [x] Suricata service active, config validated clean
- [x] Ruleset loaded (~52k rules, 0 failed)
- [x] Live traffic confirmed in `eve.json` from the mirror interface
- [x] Direction classification verified correct after the HOME_NET fix (outbound shows WAN IP as source; inbound shows external source)
- [x] Alert triage over a soak baseline — completed, documented in [doc 03](./03-siem-wazuh-discord.md)

## Known limitations

- **No per-device attribution.** Because the tap is pre-NAT, all outbound LAN traffic appears with the WAN IP as source — the sensor cannot tell *which* internal device generated a flow. Attribution would require a second, LAN-side tap or host-level telemetry (Wazuh agents are the planned answer).
- **Dynamic WAN IP dependency** for `HOME_NET`, as described above.
- **Encrypted payloads are opaque.** Like any passive sensor, visibility into TLS traffic is limited to metadata (SNI, JA3-style fingerprints, flow behavior) — which the ET INFO ruleset already leans on heavily.

## Lessons learned

- **Mirror placement determines what the sensor can and cannot know** — WAN-side placement bought full wired+wireless visibility at the cost of per-device attribution. Both sides of that trade should be written down, not discovered later.
- **`HOME_NET` is not boilerplate.** On a pre-NAT tap the standard advice (RFC1918 ranges) is actively wrong, and `any` silently breaks every direction-aware signature. The TFTP misfire was the visible symptom of an invisible config bug — and finding it required questioning an alert that "looked scary" instead of taking it at face value.
- **Promiscuous mode must be enabled at every layer** that touches mirrored frames (bridge *and* guest NIC) — a frame dropped at any layer is invisible to all layers above it.
- Validating configs before restart (`suricata -T`) is cheap insurance against taking the sensor down with a typo.

## Next steps

- Automate `HOME_NET` updates on WAN IP change
- Add host-level telemetry (Wazuh agents on lab machines) to compensate for the attribution gap
- Periodic `suricata-update` via systemd timer instead of manual runs
