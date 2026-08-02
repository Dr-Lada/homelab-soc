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

Position in the file is not what decides the winner. Among sibling rules hanging off the same parent, Wazuh favours the **higher-level** rule, so a level-3 suppression rule will always lose to a level-7 promotion rule no matter which is written first. That is exactly what happened: the level-7 severity mapping won every contest against the level-3 demotion sitting above it.

The deterministic mechanism is **parent/child overriding**: make each demotion rule a *child of the promotion rule* via `if_sid`. A child is evaluated only after its parent has matched, and its verdict replaces the parent's — level ordering no longer applies because the rules are no longer siblings competing for the same event.

This same behaviour resurfaced later from a different direction. A separate, pre-existing custom ruleset on this manager (`0999-malicious-ioc-rules.xml`, matching Suricata events against CDB lists of known-bad IPs and domains) contains rules at **level 9**. Being a sibling at level 9, it outranks the level-7 severity promotion — so any Suricata event from a listed IP fires the IOC rule and never reaches the demotion children at all. That is not a bug: an IP-reputation match arguably *should* outrank generic severity mapping, and empirically it produces roughly one alert every few days. But it explains a confusing observation — behaviour in production not matching `wazuh-logtest` — and it is worth stating plainly:

> `wazuh-logtest` evaluates an event against the **whole** loaded ruleset, but only reveals the winner. If an unexpected rule ID appears in production, another ruleset is competing for the same events. Check what else is loaded before assuming your own rules are broken.

That file was also found in `/var/ossec/ruleset/rules/`, which Wazuh overwrites on upgrade. It has been moved to `/var/ossec/etc/rules/` where custom content belongs.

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

  <!-- Child of 100100: own gaming traffic is not a severity-1 incident -->
  <rule id="100110" level="3">
    <if_sid>100100</if_sid>
    <field name="alert.signature">^ET USER_AGENTS Steam HTTP Client User-Agent</field>
    <description>Suricata Info (own gaming traffic): $(alert.signature)</description>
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

## Production validation (extended soak)

`wazuh-logtest` proves a rule *can* fire. Only production proves it *does*. A second soak — roughly 59 hours after the tuning was deployed — was audited against the SIEM's own archived alerts rather than the sensor's log:

| Rule | Hits | Effect |
|---|---|---|
| 100105 | 522 | CINS reputation hits demoted |
| 100103 | 471 | ET INFO held at dashboard level |
| 100106 | 178 | Dshield demoted |
| 100107 | 46 | Spamhaus demoted |
| 100108 | 24 | Inbound port scans demoted |
| 100109 | 8 | SNMP probes demoted |
| 100101 | 52 | Severity 2 → Discord |
| 100100 | 1 | Severity 1 → Discord |

778 events demoted away from the alert channel in a single day, one genuine high-severity alert delivered. The tuning is doing real work, not passing a synthetic test.

Two additional findings from that window:

**A real attack, correctly surfaced.** Among the severity-1 events was an inbound exploit attempt against the WAN:

```
ET EXPLOIT Realtek SDK - Command Execution/Backdoor Access Inbound (CVE-2021-35394)
```

An unauthenticated RCE against Realtek-based devices, mass-scanned by IoT botnets. Nothing in this network is a Realtek SDK device and the traffic was NAT-blocked, so it went nowhere — but it is exactly the class of event the HIGH channel exists for, and it arrived cleanly rather than buried under reputation-list noise.

**A new noise source: own gaming traffic.** `ET USER_AGENTS Steam HTTP Client User-Agent` is a **severity-1** signature, so every Steam connectivity check was firing a red Discord embed. Fourteen events in the window — outbound, from this network, entirely benign. Demoted via rule 100110 (child of 100100), keeping the HIGH channel reserved for events like the Realtek attempt above.

## Detection health monitoring

The most important lesson of this project came from a failure documented in [doc 02](./02-ids-suricata.md): a stale `HOME_NET` after an ISP address change left the sensor unable to match any direction-aware signature for roughly 24 hours. Nothing crashed. No error was logged. Alert volume simply fell from ~900/hour to ~1/hour, and it was found by accident.

**Every detection failure looks like a quiet day.** A dead mirror port, a broken ruleset update, a stopped service, a stale variable — all produce the same symptom: silence. Alerting only on *events that arrive* cannot catch a system that has stopped producing events.

The fix is to alert on the **absence** of expected volume. `/usr/local/sbin/detection-health-check.sh` on the sensor, hourly:

```bash
#!/bin/bash
# Alert if Suricata's alert volume for the previous hour falls below a floor.
# A sensor that has gone blind (stale HOME_NET, dead mirror port, broken
# ruleset) produces silence, not errors - this is what makes that visible.

EVE=/var/log/suricata/eve.json
FLOOR=50
HOUR=$(date -d '1 hour ago' +%Y-%m-%dT%H)

COUNT=$(tail -n 150000 "$EVE" | grep "\"timestamp\":\"$HOUR" | grep -c '"event_type":"alert"')

if [ "$COUNT" -lt "$FLOOR" ]; then
    logger -t detection-health "LOW ALERT VOLUME: $COUNT alerts in hour $HOUR (floor $FLOOR) - sensor may be blind"
else
    logger -t detection-health "OK: $COUNT alerts in hour $HOUR"
fi
```

The floor of 50 sits far below the healthy baseline (~700–900/hour) and far above the observed blind state (1–22/hour), so it tolerates quiet nights without tolerating blindness.

The sensor's agent ships only the two relevant journald tags to the manager — not the whole journal:

```xml
<localfile>
  <log_format>journald</log_format>
  <location>journald</location>
  <filter field="SYSLOG_IDENTIFIER">^homenet$|^detection-health$</filter>
</localfile>
```

And the manager turns them into alerts:

```xml
<group name="detection_health,">

  <rule id="100120" level="10">
    <program_name>detection-health</program_name>
    <match>LOW ALERT VOLUME</match>
    <description>Detection health: Suricata alert volume below floor - sensor may be blind</description>
  </rule>

  <rule id="100121" level="10">
    <program_name>homenet</program_name>
    <match>HOME_NET update FAILED</match>
    <description>Detection health: HOME_NET auto-update FAILED - sensor may go blind</description>
  </rule>

  <rule id="100122" level="7">
    <program_name>homenet</program_name>
    <match>HOME_NET updated</match>
    <description>Detection health: HOME_NET updated after WAN IP change</description>
  </rule>

  <rule id="100123" level="0">
    <program_name>detection-health</program_name>
    <match>OK:</match>
    <description>Detection health: hourly check OK</description>
  </rule>

</group>
```

Rule 100123 exists specifically to *suppress* the hourly all-clear: the heartbeat stays in the journal for troubleshooting but never reaches Discord. Health monitoring that pages hourly gets muted, and a muted channel is worse than no channel.

Verified end-to-end by injecting a synthetic low-volume message on the sensor and confirming rule 100120 fired at level 10 with a Discord embed delivered.

## One week of steady-state operation

A full week running unattended, with the corrected `HOME_NET`, the tuned ruleset, and health monitoring in place:

| Measure | Result |
|---|---|
| Total Suricata alerts | ~200,000 |
| Reaching Discord (level 7+) | ~115 for the week, roughly 16/day |
| Health checks run | 96, zero false alarms |
| `HOME_NET` auto-corrections | 3, all unattended |
| Decoder events dropped | 0 |

The alert channel's *content* is the point: SIPVicious VoIP scanning across several signature variants, inbound probes against SSH, MSSQL and MySQL, RPC portmap enumeration, SSDP amplification attempts, and traffic from hosts on known-compromised lists. Sixteen alerts a day is a volume a single analyst can genuinely review, and every one of them is real inbound activity rather than the environment talking to itself.

Two further suppressions were added after reviewing the week:

```xml
  <rule id="100111" level="0">
    <if_sid>86601</if_sid>
    <field name="alert.signature">External IP Lookup Domain</field>
    <description>Suricata: Suppressed own IP-lookup automation traffic</description>
  </rule>

  <rule id="100112" level="0">
    <if_sid>86601</if_sid>
    <field name="alert.signature">^ET INFO Session Traversal Utilities for NAT \(STUN Binding Request On Non-Standard High Port\)</field>
    <description>Suricata: Suppressed STUN Noise (high port)</description>
  </rule>
```

Rule 100111 has a pleasing origin: the `HOME_NET` automation checks the current WAN address by querying an external IP-lookup service, and the IDS was dutifully alerting on it several hundred times a week. **The monitoring system had become a source of its own alerts.** Worth noting the pattern was written *without* a leading anchor after the first attempt missed a variant — the same signature family appears as both `ET INFO External IP Lookup Domain (...)` and `ET INFO Observed External IP Lookup Domain (...) in TLS SNI`, and an anchored regex silently caught only one of them.

Together the two rules remove roughly 5,900 events per week of self-generated traffic from the dashboard.

## Verification checklist

- [x] Suricata `eve.json` ingested and decoded by Wazuh (JSON decoder, post-fix, zero drop errors)
- [x] Reputation-list / inbound-scan noise demoted to level 3 — confirmed via `wazuh-logtest` replay of a real event
- [x] STUN noise suppressed entirely (level 0)
- [x] Severity 1 → level 10, severity 2 → level 7 promotions intact for everything not explicitly demoted
- [x] Level 7+ alerts deliver formatted Discord embeds within seconds
- [x] Baseline documented; every severity-1 soak event individually explained
- [x] **Production validation:** 778 demotion-rule hits confirmed in archived alerts over a ~59h window — the ruleset works outside the test harness
- [x] Own gaming traffic (Steam, severity 1) demoted via rule 100110 — verified with `wazuh-logtest`
- [x] Competing IOC ruleset identified, understood, and relocated out of the upgrade-overwritten directory
- [x] Detection health monitoring live: hourly volume floor check, alerting to Discord, verified end-to-end
- [x] Decoder fix held over 72h — zero dropped events

## Lessons learned

- **Baseline first, tune second.** Suppressing what you *assume* is noise risks suppressing signal; ~36 hours of measured data made every demotion defensible with a number.
- **Understand the engine, not just the syntax.** The file-order assumption was plausible, produced no errors, and silently failed. The `if_sid` parent/child pattern is Wazuh's actual precedence mechanism — and `wazuh-logtest` is the difference between believing a rule works and knowing it does.
- **Pipelines fail silently; count everything.** A million events a day were vanishing with no dashboard symptom at all — only an error log and a `grep -c` exposed it. Any stage that can drop data needs a way to see that it's dropping data.
- **Direction is the cheapest triage signal.** The same blocklisted IP means "background radiation" inbound and "possible compromise" outbound; encoding that distinction into the ruleset keeps the alert channel quiet without going blind.
- **Alert on absence, not just presence.** Every detection failure in this project — dropped decoder events, a stale `HOME_NET` — manifested as *less* output, never as an error. A monitoring system that only reacts to incoming alerts is blind to its own blindness. Knowing the expected volume and alerting when reality falls below it is the single highest-value control built here.
- **Verify in production, not just in the test harness.** `wazuh-logtest` said the rules worked; it took auditing archived alerts to prove they were firing at scale, and to discover a competing ruleset that had been quietly winning certain events all along. A test harness evaluates your assumptions; production evaluates reality.
- **Suppress your own heartbeat.** The all-clear message from a health check is deliberately routed to level 0. Monitoring that pages on success trains its reader to ignore it, which defeats the purpose more thoroughly than having no monitoring at all.

## Next steps

- Tune the health-check floor once a full week of overnight baselines is available
- Add Wazuh agents on lab hosts to correlate network alerts with host telemetry (also addresses the pre-NAT attribution gap from doc 02)
- Trim `eve.json` at the source if decoder pressure returns; consider restricting logged event types to what the SIEM consumes
- Grafana/ELK dashboards over the level-3 archive for trend analysis of background noise
