# 03 — Centralized SIEM & Alert Triage (Wazuh + Discord)

## Overview

This project turns raw IDS telemetry into an operable alert pipeline. A **Wazuh manager** VM ingests Suricata's `eve.json` ([doc 02](./02-ids-suricata.md)), applies custom severity mapping and noise suppression, and delivers only genuinely actionable alerts to a Discord SOC channel via a custom Python integration.

The pipeline was not tuned by guesswork: it ran in **soak mode for ~36 hours** to collect a measured baseline of background noise, and every tuning decision below traces back to those numbers. Along the way, two non-obvious platform behaviors were root-caused and fixed: Wazuh's actual rule-precedence model, and a silent event-loss bug in its JSON decoder.

## Pipeline

```
┌──────────────┐   eve.json    ┌───────────────┐   level 7+ only   ┌──────────────────┐   embeds   ┌─────────────┐
│ Suricata VM  │──────────────►│ Wazuh manager │──────────────────►│ custom-discord.py│───────────►│ Discord SOC │
│ (NIDS)       │  JSON decode  │ local_rules   │    integration    │ (webhook wrapper)│            │ channel     │
└──────────────┘               └───────────────┘                   └──────────────────┘            └─────────────┘
```

Severity policy:

| Wazuh level | Meaning | Destination |
|---|---|---|
| 0 | Pure noise (STUN) | Not even logged |
| 3 | Informational / non-actionable background | Dashboard + archives only |
| 7 | Suricata severity 2 (Medium) | Discord — orange embed |
| 10 | Suricata severity 1 (High) | Discord — red embed |

## Ingestion (`/var/ossec/etc/ossec.conf`)

```xml
<localfile>
  <log_format>json</log_format>
  <location>/var/log/suricata/eve.json</location>
</localfile>
```

## Discord integration

Registration in `ossec.conf` (only level 7+ ever reaches the webhook):

```xml
<integration>
  <name>custom-discord</name>
  <hook_url>https://discord.com/api/webhooks/YOUR_WEBHOOK_URL</hook_url>
  <level>7</level>
  <alert_format>json</alert_format>
</integration>
```

Wrapper executable `/var/ossec/integrations/custom-discord` (invokes the Python formatter with Wazuh's bundled interpreter):

```sh
#!/bin/sh
WPYTHON_BIN="framework/python/bin/python3"
SCRIPT_PATH_NAME="$0"
DIR_NAME="$(cd "$(dirname "${SCRIPT_PATH_NAME}")"; pwd -P)"
SCRIPT_NAME="$(basename "${SCRIPT_PATH_NAME}")"
PYTHON_SCRIPT="${DIR_NAME}/${SCRIPT_NAME}.py"
exec "${DIR_NAME}/../${WPYTHON_BIN}" "${PYTHON_SCRIPT}" "$@"
```

`custom-discord.py` formats alerts as rich embeds (rule ID, level, signature, source/destination, timestamp) and color-codes by level.

## The soak baseline (~36 hours, measured from `eve.json`)

| Metric | Value |
|---|---|
| Total alert events | ~30,100 |
| Suricata severity 3 (informational) | ~26,700 (≈89%) |
| Suricata severity 2 (medium) | ~3,400 |
| Suricata severity 1 (high) | 12 |

Dominant signatures:

| Count | Signature family | Verdict |
|---|---|---|
| ~10,000 | ET INFO STUN Binding Request/Response | Voice/WebRTC keepalives (own traffic) — suppress entirely |
| ~16,000 | ET INFO Discord domain in DNS / TLS SNI | Own Discord usage — informational only |
| ~2,400 | ET CINS Poor Reputation IP (20+ groups) + ET DROP Dshield/Spamhaus | Inbound internet background scanning — log, don't alert |
| ~530 | ET INFO RMM domain (pubnub) | Benign SaaS messaging infra — informational |
| ~60 | ET SCAN inbound (mySQL :3306) + GPL SNMP probes | Inbound port scans against a NAT'd WAN — log, don't alert |

The 12 severity-1 events were individually triaged: a Steam client user-agent (own traffic), stray BitTorrent DHT background pings, a single 6in4 probe, and six "outbound TFTP" alerts that turned out to be **inbound scanners misclassified due to a Suricata `HOME_NET` misconfiguration** — root-caused and fixed in [doc 02](./02-ids-suricata.md). A HIGH channel that produces ~12 events per 36 hours, each worth a human look, is exactly the target state.

## Finding 1 — Wazuh rule precedence: file order is not a mechanism

The first tuning attempt placed suppression rules *above* the severity-promotion rules in `local_rules.xml`, on the assumption that earlier-in-file wins. The soak data disproved this: ~2,500 CINS/Dshield/Spamhaus events — all matching a suppression pattern — still arrived in Discord at level 7, while the suppression rule had **zero** matches.

Sibling rules at the same `if_sid` level do not reliably evaluate in file order. The correct, deterministic mechanism is **parent/child overriding**: make each demotion rule a *child of the promotion rule* via `if_sid`. A child is evaluated only after its parent matches, and its verdict replaces the parent's.

## Finding 2 — Silent event loss in the JSON decoder

While deploying the fixed ruleset, `ossec.log` showed a wall of:

```
wazuh-analysisd: ERROR: Too many fields for JSON decoder.
```

Counting occurrences revealed **~993,000 dropped events since midnight** — nearly a million events per day rejected before rule evaluation, running unnoticed through the entire soak. Suricata's non-alert event types (flow, DNS, TLS records) flatten into more JSON fields than analysisd's default 256-field limit allows, and over-limit events are discarded silently.

Fix — raise the limit via the upgrade-safe override file, then restart:

```bash
echo "analysisd.decoder_order_size=1024" | sudo tee -a /var/ossec/etc/local_internal_options.conf
sudo systemctl restart wazuh-manager
```

Verified by confirming the error counter froze after the restart (residual errors timestamped during shutdown were the old process draining its backlog). Impact assessment: baseline numbers were unaffected because all analysis was performed against `eve.json` directly on the sensor (ground truth) rather than Wazuh's lossy view — a useful accidental lesson about **validating at the source when a pipeline stage is suspect**. If drops ever recur even at the 1024 maximum, the escalation path is trimming `eve.json` output at the source (restricting event types / disabling extended app-layer logging) rather than fighting decoder limits.

## Final ruleset (`/var/ossec/etc/rules/local_rules.xml`)

Design principle: **direction-aware alerting**. Inbound hits from reputation-listed IPs against a NAT'd WAN port are internet background radiation — logged at level 3, never alerted. The demotion patterns deliberately anchor on inbound/source-list signature wording, so an *outbound* connection to a blocklisted IP (a possible internal compromise) still escalates to Discord.

```xml
<group name="ids,suricata,">

  <!-- Severity promotions (parents) -->
  <rule id="100100" level="10">
    <if_sid>86601</if_sid>
    <field name="alert.severity">^1$</field>
    <description>Suricata HIGH: $(alert.signature)</description>
  </rule>

  <rule id="100101" level="7">
    <if_sid>86601</if_sid>
    <field name="alert.severity">^2$</field>
    <description>Suricata Medium: $(alert.signature)</description>
  </rule>

  <!-- Children of 100101: demote non-actionable INBOUND noise to 3.
       Patterns anchor on inbound/source-list wording so OUTBOUND hits
       to blocklisted IPs still escalate to Discord. -->
  <rule id="100105" level="3">
    <if_sid>100101</if_sid>
    <field name="alert.signature">^ET CINS Active Threat Intelligence Poor Reputation IP</field>
    <description>Suricata Threat Feed (inbound noise): $(alert.signature)</description>
  </rule>

  <rule id="100106" level="3">
    <if_sid>100101</if_sid>
    <field name="alert.signature">^ET DROP Dshield Block Listed Source</field>
    <description>Suricata Threat Feed (inbound noise): $(alert.signature)</description>
  </rule>

  <rule id="100107" level="3">
    <if_sid>100101</if_sid>
    <field name="alert.signature">^ET DROP Spamhaus DROP Listed Traffic Inbound</field>
    <description>Suricata Threat Feed (inbound noise): $(alert.signature)</description>
  </rule>

  <rule id="100108" level="3">
    <if_sid>100101</if_sid>
    <field name="alert.signature">^ET SCAN Suspicious inbound</field>
    <description>Suricata Scan (inbound WAN noise): $(alert.signature)</description>
  </rule>

  <rule id="100109" level="3">
    <if_sid>100101</if_sid>
    <field name="alert.signature">^GPL SNMP public access udp</field>
    <description>Suricata (inbound WAN noise): $(alert.signature)</description>
  </rule>

  <!-- ET INFO handling (Suricata severity 3 events) -->
  <rule id="100102" level="0">
    <if_sid>86601</if_sid>
    <field name="alert.signature">^ET INFO Session Traversal Utilities for NAT</field>
    <description>Suricata: Suppressed STUN Noise</description>
  </rule>

  <rule id="100103" level="3">
    <if_sid>86601</if_sid>
    <field name="alert.signature">^ET INFO</field>
    <description>Suricata Info: $(alert.signature)</description>
  </rule>

</group>
```

## Verification with `wazuh-logtest`

Rather than waiting for the internet to scan the WAN again, a real Dshield event was extracted from `eve.json` (a blocklisted IP probing TCP/2376, the Docker API port) and replayed through Wazuh's rule engine:

```bash
sudo /var/ossec/bin/wazuh-logtest
# paste the raw eve.json alert line
```

Result — the event that previously produced a level-7 Discord alert now lands exactly where designed:

```
**Phase 3: Completed filtering (rules).
        id: '100106'
        level: '3'
        description: 'Suricata Threat Feed (inbound noise): ET DROP Dshield Block Listed Source group 1'
```

Phase 2 of the same test doubled as verification of the decoder fix: the event flattened to ~38 fields and decoded cleanly.

## Verification checklist

- [x] Suricata `eve.json` ingested and decoded by Wazuh (JSON decoder, post-fix, zero drop errors)
- [x] Reputation-list / inbound-scan noise demoted to level 3 — confirmed via `wazuh-logtest` replay of a real event
- [x] STUN noise suppressed entirely (level 0)
- [x] Severity 1 → level 10, severity 2 → level 7 promotions intact for everything not explicitly demoted
- [x] Level 7+ alerts deliver formatted Discord embeds within seconds
- [x] Baseline documented; every severity-1 soak event individually explained

## Lessons learned

- **Baseline first, tune second.** Suppressing what you *assume* is noise risks suppressing signal; ~36 hours of measured data made every demotion defensible with a number.
- **Understand the engine, not just the syntax.** The file-order assumption was plausible, produced no errors, and silently failed. The `if_sid` parent/child pattern is Wazuh's actual precedence mechanism — and `wazuh-logtest` is the difference between believing a rule works and knowing it does.
- **Pipelines fail silently; count everything.** A million events a day were vanishing with no dashboard symptom at all — only an error log and a `grep -c` exposed it. Any stage that can drop data needs a way to see that it's dropping data.
- **Direction is the cheapest triage signal.** The same blocklisted IP means "background radiation" inbound and "possible compromise" outbound; encoding that distinction into the ruleset keeps the alert channel quiet without going blind.

## Next steps

- Extend the soak with the corrected `HOME_NET` and re-verify the severity-1 distribution
- Add Wazuh agents on lab hosts to correlate network alerts with host telemetry (also addresses the pre-NAT attribution gap from doc 02)
- Trim `eve.json` at the source if decoder pressure returns; consider restricting logged event types to what the SIEM consumes
- Grafana/ELK dashboards over the level-3 archive for trend analysis of background noise
