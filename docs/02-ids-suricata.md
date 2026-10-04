# 02 — Network Intrusion Detection (Suricata)

## Overview

This project adds passive network intrusion detection to the home lab: [Suricata](https://suricata.io/) runs in a Proxmox VM and inspects a mirrored copy of **all traffic entering and leaving the network** against the Emerging Threats Open ruleset — the same fundamental NSM approach used in production SOC environments.

It builds directly on the ZTNA project ([doc 01](./01-ztna-twingate.md)) and extends the lab from "securely reachable" to "actively monitored."

## Why a passive IDS instead of an inline IPS

Two architectures were considered:

- **Inline (IPS)** — sits in the traffic path and can block, but becomes a single point of failure: if the sensor dies, the network loses internet.
- **Passive (IDS) via port mirroring** — receives a *copy* of traffic from a switch mirror port. It sees everything, blocks nothing, and its failure has zero impact on the network.

This is a home network relied on daily, and the goal is detection and alert-triage practice (core SOC L1 work), not building a firewall. Passive was the deliberate choice: the router's NAT/firewall keeps providing baseline protection; Suricata adds visibility on top without new failure risk.

The trade-off is that a passive sensor fails silently. It has no traffic to block and no user to complain, so a broken IDS produces quiet rather than errors. Three separate incidents in this document are variations on that one theme.

## Architecture and mirror placement

```
[ ONT ] ──► [ managed switch ] ──► [ Router WAN (PPPoE) ]
                    │
                    │ mirror port (ingress + egress copy of the WAN link)
                    ▼
        [ Proxmox host physical NIC ]
                    │
          ┌─────────▼─────────┐
          │ vmbr1              │  no IP, promiscuous, learning off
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
| Switch | Managed switch supporting ingress + egress port mirroring |
| Mirror config | Source: router-facing WAN link · Destination: Proxmox host NIC |
| Hypervisor | Proxmox VE 9.2 on Minisforum MS-A2 (Ryzen 9 8945HX, 16c/32t) |
| Bridges | `vmbr0` — management, DHCP, internet · `vmbr1` — no IP, promiscuous, MAC learning disabled, mirror feed only |
| Suricata VM | Debian 13, 2 vCPU, 2 GB RAM, 32 GB disk |
| Suricata | 8.0.7 (Debian backports) — upgraded from 7.0.10 in October 2026 to remediate EOL status |
| Ruleset | Emerging Threats Open via `suricata-update` (~52,000 signatures, 0 failed) |
| Encapsulation | PPPoE — Suricata decodes natively, but see *tcpdump on this interface* below |

## Key configurations

### The mirror bridge (`/etc/network/interfaces` on the Proxmox host)

Two settings are required here, and each was discovered by the sensor failing.

```text
auto vmbr1
iface vmbr1 inet manual
    bridge-ports <mirror-facing NIC>
    bridge-stp off
    bridge-fd 0
    up ip link set <mirror-facing NIC> promisc on
    up bridge link set dev <mirror-facing NIC> learning off
```

**Promiscuous mode** — mirrored frames are addressed to MACs the bridge doesn't own; without it the bridge drops them before the VM sees a packet. This was a failure during initial setup: Suricata captured nothing until it was enabled.

**MAC learning disabled** — this one took a year to surface and is documented in full below. In short: a learning bridge fed by a mirror will learn the mirrored MACs on its ingress port and then drop every unicast frame addressed to them, because a bridge never forwards a frame back out the port it arrived on.

### The capture interface inside the VM

```text
auto ens19
iface ens19 inet manual
    up ip link set ens19 up
    down ip link set ens19 down
```

`inet manual` means no IP, which is what a capture interface wants. `auto` is what brings it up at boot — and its absence is the second half of the incident below.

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
    bpf-filter: "pppoes"
    defrag: yes
```

The `bpf-filter` is a later addition. The ISP shares this L2 access segment with other customers, so the mirror also carries their HSRP hellos, switch loop-detection frames, and CPE DHCP. Filtering to PPPoE at the socket keeps that out of the decoder entirely. It is someone else's production network — observed passively, never touched.

**How the HOME_NET requirement was discovered (real incident):** during baseline analysis ([doc 03](./03-siem-wazuh-discord.md)), six `ET TFTP Outbound TFTP Read Request` alerts fired — apparently something inside the network pulling files over TFTP, worth investigating. Extracting the flows showed the opposite:

```
198.51.100.14 → 203.0.113.55:69
198.51.100.87  → 203.0.113.55:69     # Palo Alto Cortex Xpanse research scanner
198.51.100.203  → 203.0.113.55:69
```

External internet scanners probing the WAN for open TFTP — *inbound* traffic wearing an *outbound* signature, because with `HOME_NET: any` the rule's directional constraint was meaningless. Fixing `HOME_NET` to the WAN /32 restored correct direction classification for the entire ruleset, verified by re-checking live alerts afterwards (own WAN IP as source on outbound DNS/STUN, external IPs as source on inbound scans).

---

## Incident 1: the WAN IP rotated, and detection went blind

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

### Remediation: HOME_NET auto-alignment

A caveat that fails within 48 hours is not a mitigation. `/usr/local/sbin/update-homenet.sh`, invoked hourly by a systemd timer:

```bash
#!/bin/bash
# Keep Suricata's HOME_NET aligned with the current WAN IP.
CONF=/etc/suricata/suricata.yaml
NEW=$(curl -s --max-time 10 https://ifconfig.me)
[[ "$NEW" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { logger -t homenet "HOME_NET update FAILED, bad IP from ifconfig.me: $NEW"; exit 1; }
CUR=$(grep -oP 'HOME_NET: "\[\K[0-9.]+' "$CONF")
[ -z "$CUR" ] && { logger -t homenet "HOME_NET update FAILED, HOME_NET not found in $CONF"; exit 1; }
[ "$NEW" = "$CUR" ] && exit 0
cp "$CONF" "${CONF}.bak-homenet"
sed -i "s|HOME_NET: \"\[${CUR}/32\]\"|HOME_NET: \"[${NEW}/32]\"|" "$CONF"
suricata -T -c "$CONF" >/dev/null 2>&1 && systemctl restart suricata && logger -t homenet "HOME_NET updated: $CUR -> $NEW" || logger -t homenet "HOME_NET update FAILED, config test failed"
```

Design points: the fetched value is regex-validated before use, so an empty or error response can't corrupt the config; the config is tested with `suricata -T` **before** the service is restarted, so a bad edit can't take the sensor down; and both success and failure are written to journald under the `homenet` tag, where the SIEM picks them up and alerts (see [doc 03](./03-siem-wazuh-discord.md)). Worst-case exposure drops from "until someone notices" to under an hour.

The timer also runs `OnBootSec=2min`, covering the common case where the address changes during a router reboot while the sensor is down.

Three of the guards above were added later, during a review that found the script had shipped with two latent bugs:

- **An empty `CUR` failed silently as success.** If the `grep -oP` ever missed the `HOME_NET` line, `CUR` would be empty, the `sed` would match nothing, the config test would pass on an unchanged file, Suricata would restart, and the log would read `HOME_NET updated: -> <newip>` as though it had worked. The `-z` guard closes that.
- **`sed -i` with no backup.** The config test protects the *running* process — a bad edit means no restart, so the in-memory config survives. But the on-disk file is then broken and the next reboot fails to start. The `cp` closes that.
- **The bad-IP path used `echo`, not `logger`.** Output from a systemd oneshot lands in the journal under the unit name, not the `homenet` tag, so the SIEM rule watching for `homenet` failures would never have matched it. The one failure mode most likely to occur was the one that couldn't alert.

**One week of operation vindicated the automation.** The journal recorded three separate address changes in seven days:

```text
Jul 30 03:28  <old-A> -> <new-B>
Jul 30 05:35  <new-B> -> <new-C>
Jul 31 03:31  <new-C> -> <new-D>
```

The ISP rotates the address roughly nightly, sometimes more than once, and occasionally moves between allocation ranges entirely. Without the timer, that would have been three separate blindness events, each lasting until someone happened to notice. With it, worst-case exposure is bounded by the check interval — under an hour, unattended.

That is the strongest argument in this repository for the difference between documenting a risk and engineering it away. The caveat was accurate, well-written, and useless.

---

## Incident 2: the bridge that ate the mirror feed

The first reboot of the hypervisor in 40 days left the sensor blind again, for reasons entirely unrelated to `HOME_NET`. Suricata reported `active (running)`. `eve.json` kept growing. Nothing alerted.

Two independent faults, stacked, each hiding the other.

### Fault 1 — the capture interface was never persisted

`ens19` had no stanza in `/etc/network/interfaces`, and `/etc/systemd/network/` was empty. Nothing brought it up at boot. It came back `DOWN` after every restart and had only ever been raised by hand.

This had been true since the sensor was built. Every previous reboot had produced the same failure; nobody had checked, because the service reported healthy and the log file kept growing.

Adding the `auto ens19` stanza fixed it — and revealed the second fault, which the first had been masking.

### Fault 2 — the bridge was dropping unicast

With the interface up, packets began arriving. 4,862 of them. And Suricata's own counters said it was still receiving nothing:

```json
"capture": {
  "kernel_packets": 0,
  "kernel_drops": 0,
  "afpacket": { "polls": 22932, "poll_timeout": 22932, "poll_data": 0 }
}
```

Twenty-three thousand polls, every one timing out, zero returning data. The socket was open and healthy. Nothing was reaching it.

`tcpdump` on the interface explained why, once the pattern registered. Every single packet was **broadcast or multicast** — switch loop-detection frames to `ff:ff:ff:ff:ff:ff`, HSRP hellos to `224.0.0.2`, the CPE's DHCP to `255.255.255.255`. Not one unicast frame. Not one PPPoE frame, which is what actually carries the traffic.

The bridge counters gave the scale:

```text
physical NIC:   RX 785,449 packets
vmbr1:          RX 785,463 packets, dropped 778,663
tap to VM:      TX   5,784 packets
```

785,000 in, 778,000 dropped, fewer than 6,000 delivered — and the survivors were exactly the broadcast and multicast traffic.

**Root cause.** A Linux bridge learns source MAC addresses and maps them to ports. The mirror delivers *both directions* of the WAN link into a single bridge port, so the bridge saw frames sourced from the CPE and from the upstream router arriving on that one port, and learned both there. After that, a unicast frame addressed to either MAC arrives on the port the bridge believes that MAC lives on — and a bridge never forwards a frame back out its ingress port. Every one was discarded.

Broadcast and multicast flood to all ports regardless of the forwarding table. That is why ISP chatter survived and the actual traffic did not.

The forwarding database confirmed it directly — seven learned MACs, all on the mirror port, including the CPE and two Cisco HSRP virtual addresses matching the hellos seen in the capture.

**Fix:**

```bash
bridge link set dev <mirror-facing NIC> learning off
bridge fdb flush dev <mirror-facing NIC> master
```

With learning disabled the bridge never populates the forwarding table from mirrored traffic, so every unicast frame is unknown, and unknown unicast floods to all ports — including the monitoring tap. PPPoE frames appeared within seconds.

Persisted as an `up` line in the `vmbr1` stanza. Verified by rebooting rather than by reading the config back.

### What this incident is actually about

A Linux learning bridge is the wrong tool for a SPAN feed, and it fails in a way that looks exactly like a healthy sensor. Nothing errors. The service is running, the interface is up with carrier, the log file grows.

The diagnostic that mattered was noticing that *every surviving packet was broadcast or multicast*. That is not a coincidence, it is a signature — and it points at forwarding-table behaviour rather than at anything in Suricata.

---

## Incident 3: remediating an EOL engine (Suricata 7 to 8)

Suricata 7.x reached end of life on 9 July 2026. Running an unsupported IDS engine in a security lab is itself a finding, so this was treated as a remediation, not a feature bump. The sensor was upgraded to 8.0.7 via the Debian backports archive.

The risk in a major-version jump is silent: deprecated keywords and moved paths can leave the engine loading zero rules or dropping capture while `systemctl status` reports healthy. The upgrade was therefore gated on validation, not on the package manager exiting cleanly.

### The sequence

1. **Safety net.** A Proxmox VM snapshot and a full `vzdump` backup to the NFS target were taken before touching the engine. Rollback is seconds; disaster recovery is a file.
2. **Package upgrade.** The custom `suricata.yaml` was preserved by the package manager; the new stock v8 config landed beside it as `suricata.yaml.dpkg-dist` for manual review.
3. **Configuration reconciliation.** Confirmed `HOME_NET` still resolved to the WAN /32. Only that one line is script-owned; the rest of the config is manually managed and survived intact.
4. **Engine testing.** Rebuilt the ruleset with `suricata-update`, then tested the whole configuration against the new engine with `suricata -T`: 53,098 rules loaded, 0 failed. None of the documented 7-to-8 breaking changes applied to this configuration.
5. **Telemetry verification.** Restarted the service and verified capture the only way that counts: the AF_PACKET counters. `kernel_packets` climbed steadily, `poll_data` climbed with it, `kernel_drops` stayed at zero, and `decoder.pkts` tracked `kernel_packets` almost exactly — proving the new engine was natively decoding the PPPoE feed, not just opening a socket.

`systemctl status` and a growing `eve.json` were not accepted as evidence. A blind sensor produces a healthy-looking log; only a climbing packet counter proves capture.

### What remains

Capture is verified. The remaining check is operational: confirming alert volume returns to the tuned baseline of roughly 240–290 alerts/hour over a full 24-hour window, to prove the `threshold.conf` demotions still apply under the new engine.

---

## Testing whether the sensor is actually capturing

Both incidents above shared a symptom: everything looked healthy. Three checks are commonly used and only one of them works.

**`systemctl status suricata` proves nothing.** Suricata runs happily against an interface delivering zero packets.

**`eve.json` growing proves nothing.** Suricata writes `stats` events every few seconds whether or not a single packet arrives. A blind sensor produces a steadily growing log file with a current timestamp. During incident 2, `eve.json` had been modified seconds earlier and contained nothing but stats.

**Capture counters are the real test:**

```bash
sudo grep -a stats /var/log/suricata/eve.json | tail -1 | jq '.stats.capture, .stats.decoder.pkts'
```

Run twice, ten seconds apart. `kernel_packets` must be climbing. `poll_data` at zero with `poll_timeout` equal to `polls` means the socket is open and nothing is arriving.

A quicker qualitative check is the event-type mix:

```bash
sudo tail -500 /var/log/suricata/eve.json | jq -r .event_type | sort | uniq -c
```

Healthy output is a mix of `flow`, `dns`, `tls`, `quic`, `alert`, `stats`. All-`stats` means no capture.

One trap worth knowing: `eve.json` is not rotated on reboot, so counter reads that straddle two Suricata runs can appear to go *backwards*. That is a restart, not a fault.

### A promiscuity detail that misleads

`ip link show` displays only the `IFF_PROMISC` user flag. That flag stays clear when promiscuous mode is held by *socket-level* references — which is how Suricata's AF_PACKET capture takes it. The interface can be fully promiscuous and capturing correctly while showing no `PROMISC` in the flags.

```bash
ip -d link show ens19
```

The `promiscuity` counter is the real state. Measured here: `2` with Suricata running, `0` with it stopped. Both references belong to Suricata's own capture sockets, one per core — which means the `promisc on` line in the interface config contributes nothing at all.

The consequence matters more than the trivia. Capture promiscuity on this sensor depends entirely on Suricata's own AF_PACKET setting. Setting `promisc: no` there would kill capture silently, and no amount of interface configuration would save it.

### tcpdump on this interface

With PPPoE, plain IP filters **silently fail**. The IP header is offset by the encapsulation, so a match never succeeds — and a negated filter therefore passes everything, which looks like the filter working. Use the `pppoes` keyword, which corrects the offset for filters after it:

```bash
sudo tcpdump -i ens19 -nn "pppoes and host <address>"
```

## Setup steps

1. Configured port mirroring on the switch: source = router-facing WAN link, destination = Proxmox host connection.
2. Installed Proxmox VE on the MS-A2 (SVM + IOMMU enabled in BIOS first, Secure Boot off).
3. Built `vmbr0` (management) and `vmbr1` (mirror — no IP, promiscuous, MAC learning off, persistent).
4. Created the Debian 13 VM with two NICs, one per bridge; SSH server only, no desktop.
5. Added a persistent `auto ens19` stanza for the capture interface.
6. Installed Suricata via `apt`; pointed `af-packet` at `ens19`.
7. Set `HOME_NET`/`EXTERNAL_NET` for the pre-NAT topology (see above — corrected after the TFTP incident).
8. Added `bpf-filter: "pppoes"` to exclude the ISP's shared-segment chatter.
9. Pulled the ET Open ruleset with `suricata-update`.
10. Validated with `suricata -T`, then enabled and started the service.
11. Verified live capture end-to-end by confirming `capture.kernel_packets` advancing — not by tailing the log file.

## Verification

- [x] Mirror port active, traffic flowing
- [x] `vmbr1` promiscuous, MAC learning disabled, both persistent across reboots
- [x] `ens19` persistent across reboots — **verified by rebooting**, not by reading the config
- [x] Suricata service active, config validated clean
- [x] Ruleset loaded (~52k rules, 0 failed)
- [x] Capture confirmed by `capture.kernel_packets` advancing and a mixed `event_type` distribution
- [x] Direction classification verified correct after the HOME_NET fix
- [x] `HOME_NET` auto-alignment timer active; script no-ops when the address is current, validates config before restarting, and logs failures under a tag the SIEM watches
- [x] Alert volume recovery confirmed after the WAN IP rotation (1/hour → ~900/hour)
- [x] Capture health check verified by taking the interface down and confirming the alert arrived ([doc 03](./03-siem-wazuh-discord.md))
- [x] Alert triage over a soak baseline — documented in [doc 03](./03-siem-wazuh-discord.md)

The third item used to read *"`vmbr1` promiscuous and persistent across reboots"* and was ticked. It was true of the bridge and false of the guest interface, and the checklist did not distinguish them. A verification item that can be satisfied by reading a config file rather than by testing the behaviour is not a verification item.

## Known limitations

- **No per-device attribution.** Because the tap is pre-NAT, all outbound LAN traffic appears with the WAN IP as source — the sensor cannot tell *which* internal device generated a flow. Attribution requires host-level telemetry (Wazuh agents, and Sysmon on Windows endpoints).
- **No east-west visibility.** LAN-to-LAN traffic never crosses this tap. Lateral movement and internal reconnaissance are invisible here by design.
- **Dynamic WAN IP dependency** for `HOME_NET` — automated rather than eliminated. Worst-case blindness is bounded by the check interval.
- **Encrypted payloads are opaque.** Visibility into TLS traffic is limited to metadata (SNI, JA3-style fingerprints, flow behaviour) — which the ET INFO ruleset already leans on heavily.

## Lessons learned

- **Mirror placement determines what the sensor can and cannot know** — WAN-side placement bought full wired+wireless visibility at the cost of per-device attribution and all east-west traffic. Both sides of that trade should be written down, not discovered later.
- **`HOME_NET` is not boilerplate.** On a pre-NAT tap the standard advice (RFC1918 ranges) is actively wrong, and `any` silently breaks every direction-aware signature. Finding the TFTP misfire required questioning an alert that "looked scary" instead of taking it at face value.
- **A documented risk is not a mitigated risk.** The dynamic-IP caveat was written down, understood, and still caused a day of blindness two days later. Writing "known limitation" protects the author's credibility, not the network.
- **Detection failures are silent by construction.** A broken IDS doesn't page anyone — it gets quiet, and quiet is indistinguishable from a calm day without a baseline. Knowing normal alert volume is what turns silence into a signal.
- **A learning bridge is the wrong tool for a mirror feed**, and it fails in a way that mimics a working sensor. The tell is the traffic mix: if only broadcast and multicast survive, the forwarding table is the suspect.
- **The most useful diagnostic was noticing what was *missing*, not what was present.** Every captured packet being broadcast or multicast is a signature in itself. It took reading the packets rather than counting them.
- **Nothing in this lab restarted cleanly.** One reboot surfaced an unpersisted capture interface and a bridge misconfiguration that had both been latent since build. Configuration that has only ever been applied by hand is not configuration — it is a habit, and it dies with the session.
- **Test the restart path, not the config file.** Every check in this document that could be satisfied by reading a config back has since been replaced by one that requires the behaviour to actually happen.

## Next steps

- Confirm alert volume returns to the tuned baseline (~240-290/hour) over a full 24-hour window to prove the `threshold.conf` demotions still apply under the Suricata 8 engine
- Add a fallback IP-lookup source to the `HOME_NET` script so a single provider outage can't stall re-alignment
- Confirm the mirror duplication previously recorded here is resolved — after the bridge fix, `capture.kernel_packets` and `decoder.pkts` track approximately 1:1 with zero drops, which suggests it was a bridge artifact rather than a switch misconfiguration
- Periodic `suricata-update` via systemd timer instead of manual runs
- Windows endpoint telemetry (Sysmon) to close the attribution gap
