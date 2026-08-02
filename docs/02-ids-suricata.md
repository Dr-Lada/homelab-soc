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

### Second incident: the WAN IP rotated, and detection went blind

The paragraph that used to sit here read, in effect, *"on a residential connection the WAN IP can change; if it does, this value must be updated or direction classification silently degrades. Automating this is tracked as future work."*

That caveat broke **two days after it was written.**

The ISP rotated the public address. `HOME_NET` still contained the previous one — an address no longer present on the wire. Because most ET signatures are directional (`$EXTERNAL_NET -> $HOME_NET`), a `HOME_NET` that matches nothing means those rules **can never fire**. The sensor did not crash, log an error, or drop a packet. It simply stopped detecting.

Hourly alert volume tells the story:

| Hour | Alerts | State |
|---|---|---|
| 05:00 | 1 | blind |
| 07:00 | 1 | blind |
| 08:00 | 22 | blind |
| 10:00 | 2 | blind |
| **11:00** | **696** | ← `HOME_NET` corrected |
| **12:00** | **906** | recovered |

Roughly 24 hours of near-total blindness, ended by a one-line config change. The only reason it surfaced at all was a manual review of alert counts during an unrelated task — the failure produced *fewer* alerts, not errors, which is the hardest kind of failure to notice.

The single alert that did get through during the blind period was a non-directional signature (an inbound NTP DDoS attempt matched by IP reputation rather than direction) — a useful illustration that "some alerts are still arriving" is not evidence that detection is healthy.

### Remediation: `HOME_NET` auto-alignment

A caveat that fails within 48 hours is not a mitigation. `/usr/local/sbin/update-homenet.sh`, invoked hourly by a systemd timer:

```bash
#!/bin/bash
# Keep Suricata's HOME_NET aligned with the current WAN IP.
CONF=/etc/suricata/suricata.yaml
NEW=$(curl -s --max-time 10 https://ifconfig.me)
[[ "$NEW" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "bad IP: $NEW"; exit 1; }
CUR=$(grep -oP 'HOME_NET: "\[\K[0-9.]+' "$CONF")
[ "$NEW" = "$CUR" ] && exit 0
sed -i "s|HOME_NET: \"\[${CUR}/32\]\"|HOME_NET: \"[${NEW}/32]\"|" "$CONF"
suricata -T -c "$CONF" >/dev/null 2>&1 && systemctl restart suricata \
  && logger -t homenet "HOME_NET updated: $CUR -> $NEW" \
  || logger -t homenet "HOME_NET update FAILED, config test failed"
```

Design points: the fetched value is regex-validated before use, so an empty or error response can't corrupt the config; the config is tested with `suricata -T` **before** the service is restarted, so a bad edit can't take the sensor down; and both success and failure are written to journald under the `homenet` tag, where the SIEM picks them up and alerts (see [doc 03](./03-siem-wazuh-discord.md)). Worst-case exposure drops from "until someone notices" to under an hour.

The timer also runs `OnBootSec=2min`, covering the common case where the address changes during a router reboot while the sensor is down.

**One week of operation vindicated the decision.** The journal recorded three separate address changes in seven days:

```text
Jul 30 03:28  <old-A> -> <new-B>
Jul 30 05:35  <new-B> -> <new-C>
Jul 31 03:31  <new-C> -> <new-D>
```

The ISP rotates the address roughly nightly, sometimes more than once. Without the timer, that would have been three separate blindness events of the kind described above, each lasting until someone happened to notice. With it, worst-case exposure is bounded by the check interval — under an hour, unattended, with no human involvement at any point.

That is the strongest argument in this repository for the difference between documenting a risk and engineering it away. The caveat was accurate, well-written, and useless.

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
- [x] `HOME_NET` auto-alignment timer active; script verified to no-op when the address is already current, and to validate config before restarting
- [x] Alert volume recovery confirmed after the WAN IP rotation (1/hour → ~900/hour)
- [x] Alert triage over a soak baseline — completed, documented in [doc 03](./03-siem-wazuh-discord.md)

## Known limitations

- **No per-device attribution.** Because the tap is pre-NAT, all outbound LAN traffic appears with the WAN IP as source — the sensor cannot tell *which* internal device generated a flow. Attribution would require a second, LAN-side tap or host-level telemetry (Wazuh agents are the planned answer).
- **Dynamic WAN IP dependency** for `HOME_NET` — now automated (hourly re-alignment with config validation, and SIEM alerting on both change and failure), reducing worst-case blindness from indefinite to under an hour rather than eliminating the dependency outright.
- **Encrypted payloads are opaque.** Like any passive sensor, visibility into TLS traffic is limited to metadata (SNI, JA3-style fingerprints, flow behavior) — which the ET INFO ruleset already leans on heavily.

## Lessons learned

- **Mirror placement determines what the sensor can and cannot know** — WAN-side placement bought full wired+wireless visibility at the cost of per-device attribution. Both sides of that trade should be written down, not discovered later.
- **`HOME_NET` is not boilerplate.** On a pre-NAT tap the standard advice (RFC1918 ranges) is actively wrong, and `any` silently breaks every direction-aware signature. The TFTP misfire was the visible symptom of an invisible config bug — and finding it required questioning an alert that "looked scary" instead of taking it at face value.
- **A documented risk is not a mitigated risk.** The dynamic-IP caveat was written down, understood, and still caused a day of blindness two days later. Writing "known limitation" in a document protects the author's credibility, not the network. If a risk is worth documenting, it is worth either engineering away or actively monitoring.
- **Detection failures are silent by construction.** A broken IDS doesn't page anyone — it just gets quiet, and quiet is indistinguishable from "a calm day on the network" without a baseline to compare against. Knowing the sensor's normal alert volume (~700-900/hour here) is what turns silence into a signal; that measurement now runs hourly and alerts on its own (see [doc 03](./03-siem-wazuh-discord.md)).
- **Promiscuous mode must be enabled at every layer** that touches mirrored frames (bridge *and* guest NIC) — a frame dropped at any layer is invisible to all layers above it.
- Validating configs before restart (`suricata -T`) is cheap insurance against taking the sensor down with a typo.

## Next steps

- Add a fallback IP-lookup source to the `HOME_NET` script so a single provider outage can't stall re-alignment
- Add host-level telemetry (Wazuh agents on lab machines) to compensate for the attribution gap
- Periodic `suricata-update` via systemd timer instead of manual runs
