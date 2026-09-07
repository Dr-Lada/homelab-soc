# 03 — Centralized SIEM & Alert Triage (Wazuh + Discord)

## Overview

This project turns raw IDS telemetry into an operable alert pipeline. A **Wazuh manager** VM ingests Suricata's `eve.json` ([doc 02](./02-ids-suricata.md)), applies custom severity mapping and noise suppression, and delivers only genuinely actionable alerts to a Discord SOC channel via a custom Python integration.

The pipeline was not tuned by guesswork: it ran in **soak mode for ~36 hours** to collect a measured baseline of background noise, and every tuning decision below traces back to those numbers. Along the way, several non-obvious platform behaviours were root-caused and fixed: Wazuh's actual rule-precedence model, a silent event-loss bug in its JSON decoder, four suppression rules that never matched anything, and a detection-health control that reported healthy while the sensor was blind.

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

`custom-discord.py` formats alerts as rich embeds (rule ID, level, signature, source/destination, timestamp) and colour-codes by level.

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

This same behaviour resurfaced later from a different direction. A separate custom ruleset on this manager (`0999-malicious-ioc-rules.xml`, matching Suricata events against CDB lists of known-bad IPs and domains) contains rules at **level 9**. Being a sibling at level 9, it outranks the level-7 severity promotion — so any Suricata event from a listed IP fires the IOC rule and never reaches the demotion children at all. That is not a bug: an IP-reputation match arguably *should* outrank generic severity mapping, and empirically it produces roughly one alert every few days. But it explains a confusing observation — behaviour in production not matching `wazuh-logtest` — and it is worth stating plainly:

> `wazuh-logtest` evaluates an event against the **whole** loaded ruleset, but only reveals the winner. If an unexpected rule ID appears in production, another ruleset is competing for the same events. Check what else is loaded before assuming your own rules are broken.

### Postscript: the remediation created a second problem

That file was originally found in `/var/ossec/ruleset/rules/`, which Wazuh overwrites on upgrade, so it was copied to `/var/ossec/etc/rules/` where custom content belongs. Correct reasoning at the time.

A later Wazuh release began shipping that same IOC ruleset natively — and the copy in `/var/ossec/etc/rules/` was still there. Both loaded. Every start of `wazuh-analysisd` produced twenty warnings:

```
wazuh-analysisd: WARNING: (7612): Rule ID '99901' is duplicated. Only the first occurrence will be considered.
```

Twenty rule IDs defined twice, with only the first definition honoured. Confirming which files were competing took one command:

```bash
sudo grep -rln "99901" /var/ossec/ruleset/rules/ /var/ossec/etc/rules/
```

Both paths came back. A `diff` showed the files identical, so retiring the local copy lost nothing. Wazuh only loads `*.xml` from the rules directory, so renaming with any other suffix is enough to disable a file while keeping it in place — which is also why the dated `.bak` files accumulating in that directory had never caused collisions of their own.

The lesson is narrower than "don't copy files": **a remediation is a change, and changes need re-checking when the platform moves underneath them.** The original reasoning was sound and stayed correct for months. What changed was the vendor, not the config.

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

Verified by confirming the error counter froze after the restart (residual errors timestamped during shutdown were the old process draining its backlog). Impact assessment: baseline numbers were unaffected because all analysis was performed against `eve.json` directly on the sensor (ground truth) rather than Wazuh's lossy view — a useful accidental lesson about **validating at the source when a pipeline stage is suspect**. If drops ever recur even at the 1024 maximum, the escalation path is trimming `eve.json` output at the source rather than fighting decoder limits.

## Finding 3 — four suppression rules that had never fired

A later round of tuning added four rules to suppress specific Suricata signature IDs at level 0. Months later, none had ever matched a single event.

```xml
<rule id="100203" level="0">
  <field name="data.alert.signature_id">2403420|2403419|2403428|...</field>
  <description>Suppress CINS Poor Reputation IP groups</description>
</rule>
```

Two independent faults in four lines.

**They had no `if_sid`.** With no parent, they sat outside the rule tree entirely rather than as children of the Suricata classifier rules. Two independent rules matching the same event is not a tie broken by intent — it is broken by tree traversal order, which is the exact failure mode of Finding 1 repeated in a new place.

**The field match was unanchored.** `<field>` defaults to OS_Regex, which matches substrings. `2035465` would also match a hypothetical `12035465`. The correct form pins it:

```xml
<field name="data.alert.signature_id" type="pcre2">^(2035465|2060503)$</field>
```

**And the XML was invalid.** The descriptions contained a bare `&`, which must be `&amp;`. The parser tolerated it, and would not necessarily keep tolerating it across an upgrade.

**The evidence was already in the alert stream.** Rule 100203 exists to hold CINS reputation hits at level 0. Those same events were visibly arriving at level 3 from rule 100105. If the suppression had ever matched, the level-3 alerts could not exist. Two contradictory outcomes for one event class, sitting in the same log, for months.

All four were removed rather than repaired. Working demotions already covered the same signature families, so fixing the syntax would have produced four redundant rules competing with rules that already worked.

One was deliberately not replaced. `100201` suppressed `SURICATA STREAM Packet with invalid timestamp` — alerts suspected to be a symptom of a packet-duplication problem on the mirror path. Those alerts are the *evidence* that the underlying issue is resolved. Suppressing a symptom you are still using as a diagnostic signal is how you lose the ability to confirm your own repair.

> A rule that produces no output is indistinguishable from a rule that is working perfectly. Every suppression rule needs a positive test — either a `wazuh-logtest` replay, or an audit that the events it targets have actually stopped appearing at their old level.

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

  <rule id="100112" level="0">
    <if_sid>86601</if_sid>
    <field name="alert.signature">^ET INFO Session Traversal Utilities for NAT \(STUN Binding Request On Non-Standard High Port\)</field>
    <description>Suricata: Suppressed STUN Noise (high port)</description>
  </rule>

  <rule id="100111" level="0">
    <if_sid>86601</if_sid>
    <field name="alert.signature">External IP Lookup Domain</field>
    <description>Suricata: Suppressed own IP-lookup automation traffic</description>
  </rule>

  <rule id="100103" level="3">
    <if_sid>86601</if_sid>
    <field name="alert.signature">^ET INFO</field>
    <description>Suricata Info: $(alert.signature)</description>
  </rule>

</group>
```

Rule 100111 has a pleasing origin: the `HOME_NET` automation checks the current WAN address by querying an external IP-lookup service, and the IDS was dutifully alerting on it several hundred times a week. **The monitoring system had become a source of its own alerts.** The pattern is deliberately written *without* a leading anchor after a first attempt missed a variant — the same signature family appears as both `ET INFO External IP Lookup Domain (...)` and `ET INFO Observed External IP Lookup Domain (...) in TLS SNI`, and an anchored regex silently caught only one.

Together 100111 and 100112 remove roughly 5,900 events per week of self-generated traffic from the dashboard.

## Configuration assessment findings are not events

Wazuh's Security Configuration Assessment module scores hosts against CIS benchmarks. Every failed check arrives as rule `19007` at level 7, and the per-scan summary as `19004`, also level 7 — which means every scan pages the Discord channel once per failed control.

After a manager upgrade shipped an updated CIS Debian policy, a single scan produced 99 alerts in minutes.

A failed benchmark check is **posture data, not an event**. Nothing happened. The host was in that state before the scan and remains in it after. Paging on posture confuses "this configuration differs from a generic baseline" with "something is occurring", and a channel that does that gets muted.

```xml
<group name="sca,">

  <rule id="100204" level="3">
    <if_sid>19007</if_sid>
    <description>SCA check failure - demoted, posture finding not an alert</description>
  </rule>

  <rule id="100205" level="3">
    <if_sid>19004</if_sid>
    <description>SCA summary - demoted, posture metric not an alert</description>
  </rule>

</group>
```

Level 3 rather than 0 deliberately: the findings remain in `alerts.json` and in the SCA dashboard where they belong, and stop arriving in a channel meant for things that are happening. Triage of the findings themselves is covered in [doc 06](./06-endpoint-monitoring.md).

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

Note that `wazuh-logtest` is a log-matching tool, not a syntax checker. Run with no input it simply waits on stdin. The config test is a different command entirely, and belongs before every restart:

```bash
sudo /var/ossec/bin/wazuh-analysisd -t
```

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
EVE=/var/log/suricata/eve.json
FLOOR=150
HOUR=$(date -d '1 hour ago' +%Y-%m-%dT%H)

COUNT=$(tail -n 150000 "$EVE" | grep "\"timestamp\":\"$HOUR" | grep -c '"event_type":"alert"')

if [ "$COUNT" -lt "$FLOOR" ]; then
    logger -t detection-health "LOW ALERT VOLUME: $COUNT alerts in hour $HOUR (floor $FLOOR) - sensor may be blind"
else
    logger -t detection-health "OK: $COUNT alerts in hour $HOUR"
fi
```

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

  <rule id="100124" level="10">
    <program_name>detection-health</program_name>
    <match>NO CAPTURE</match>
    <description>Detection health: Suricata capture counter static - sensor is blind</description>
  </rule>

  <rule id="100125" level="10">
    <program_name>detection-health</program_name>
    <match>CAPTURE CHECK FAILED</match>
    <description>Detection health: capture check could not read Suricata stats</description>
  </rule>

</group>
```

Rule 100123 exists specifically to *suppress* the all-clear: the heartbeat stays in the journal for troubleshooting but never reaches Discord. Health monitoring that pages on success gets muted, and a muted channel is worse than no channel. With a five-minute check now running alongside the hourly one, that suppression is load-bearing — without it the channel would receive 288 healthy messages a day.

## Finding 4 — the health check reported healthy while the sensor was blind

The control above exists precisely so a blind sensor cannot go unnoticed. When the sensor went blind again — for an entirely different reason, documented in [doc 02](./02-ids-suricata.md) — it ran on schedule and logged OK every hour throughout.

```text
11:05  OK: 328 alerts in hour 10
12:05  OK: 191 alerts in hour 11     <- sensor went blind at 11:21
13:05  OK: 254 alerts in hour 12     <- capture restored at 12:29
```

The script was not broken. It measures the right signal, counted correctly, from the right file.

**The failure is temporal resolution.** The check buckets by clock hour, and the outage ran 68 minutes across two buckets. Hour 11 kept its first twenty working minutes; hour 12 kept its last thirty. With a baseline of 240–290 alerts/hour and a floor of 50 — about 18% of baseline — neither partial hour came anywhere near triggering.

An hourly bucket cannot detect a sub-hour outage. And because the check runs at :05 looking backwards, worst-case detection latency approaches two hours even for an outage it *can* see.

The floor was also far too permissive. It was originally chosen to sit above the observed blind state (1–22/hour) and below the healthy baseline, which was sound reasoning for the failure mode it was designed against — a total, sustained blindness lasting many hours. It is the wrong shape for a short one.

### The second control

Alert volume answers "is the sensor producing useful output?" It cannot usefully answer "are packets arriving at all?" — and that was the actual failure. The interface was down, then a bridge was dropping unicast, and Suricata reported healthy throughout while `eve.json` grew with stats events.

A second check runs every five minutes against Suricata's own capture counter:

```bash
#!/bin/bash
# Alert if Suricata's capture counter stops advancing.
# Catches interface down, dead mirror port, bridge dropping unicast - failures
# that produce silence rather than errors, and that the hourly alert-volume
# check cannot see because a sub-hour outage stays above the floor.

EVE=/var/log/suricata/eve.json
STATE=/var/lib/detection-health/last_kernel_packets

mkdir -p /var/lib/detection-health

NEW=$(tail -n 50000 "$EVE" | grep -a '"event_type":"stats"' | tail -1 | jq -r '.stats.capture.kernel_packets')

[[ "$NEW" =~ ^[0-9]+$ ]] || { logger -t detection-health "CAPTURE CHECK FAILED: no readable stats event in $EVE"; exit 1; }

if [ ! -f "$STATE" ]; then
    echo "$NEW" > "$STATE"
    logger -t detection-health "OK: capture baseline set at $NEW packets"
    exit 0
fi

OLD=$(cat "$STATE")
echo "$NEW" > "$STATE"

if [ "$NEW" -lt "$OLD" ]; then
    logger -t detection-health "OK: capture counter reset, Suricata restarted, new baseline $NEW"
    exit 0
fi

DELTA=$((NEW - OLD))

if [ "$DELTA" -eq 0 ]; then
    logger -t detection-health "NO CAPTURE: kernel_packets static at $NEW - sensor is blind"
else
    logger -t detection-health "OK: capture advancing, $DELTA packets since last check"
fi
```

The counter-reset branch matters: Suricata zeroes its counters on restart, so a naive comparison would read a legitimate restart as an outage and cry wolf every time the service is reloaded.

The timer uses `OnBootSec=5min` alongside `OnUnitActiveSec=5min`, so the check runs shortly after a reboot rather than waiting a full cycle — which is precisely when capture is most likely to be broken, as [doc 02](./02-ids-suricata.md) demonstrates.

Coverage after both controls:

| Failure | Caught by | Latency |
|---|---|---|
| No packets arriving (interface, mirror, bridge) | capture check | ~5–10 min |
| Sensor producing nothing useful (ruleset, stale `HOME_NET`) | volume floor | up to ~2 h |
| `HOME_NET` update failed | rule 100121 | ~1 h |
| `HOME_NET` changed | rule 100122 | ~1 h |

The volume floor was raised from 50 to 150, roughly 55% of baseline — sensitive enough to be meaningful, tolerant enough to survive a quiet night.

### Testing it against the failure, which found a second problem

The original health check had been "verified end-to-end" by injecting a synthetic low-volume message on the sensor and confirming rule 100120 fired with a Discord embed delivered. That test was real, and it passed, and it proved the *alerting path* worked. It could not prove the *detection logic* would recognise a genuine outage, because no genuine outage was ever created.

The new check was tested the other way — by causing the failure:

```bash
sudo ip link set ens19 down
```

```text
17:09:58  OK: capture advancing, 259453 packets since last check
17:15:28  NO CAPTURE: kernel_packets static at 13316014 - sensor is blind
```

Nine minutes, against never.

**And the test found a second, unrelated fault.** The alert reached `alerts.json` at level 10 and never reached Discord. Detection worked; delivery didn't. The integration block in `ossec.conf` contained a malformed `hook_url` element — a stray empty tag pair left by an earlier edit. `wazuh-integratord` logs `Enabling integration for: 'custom-discord'` from the block *existing*, not from the URL being valid, so nothing anywhere reported a problem.

Without the deliberate break, this would have shipped as a control that detects blindness silently. That is worse than no control, because it carries the belief that the gap is covered.

> A control you have not tested against the failure is a hypothesis. Testing the alerting path with a synthetic message is not the same as testing the control, and the difference is invisible until the real failure arrives.

## Finding 5 — an unplanned power cut, two days later

The controls above were built and tested deliberately. Two days later a mains power cut tested them for real, and produced a cleaner result than the synthetic test did.

The hypervisor stayed up on a UPS. The network switch did not, so the mirror feed died while the sensor kept running — a failure mode nobody had designed a test for.

```text
12:34:18  NO CAPTURE: kernel_packets static at 24927618 - sensor is blind
12:39:48  NO CAPTURE: kernel_packets static at 24927618 - sensor is blind
12:44:58  NO CAPTURE: kernel_packets static at 24927618 - sensor is blind
```

Detected in roughly five minutes, against never for the hourly check during the previous outage. First real firing of the control.

After power returned and the host rebooted, the hourly check caught it too:

```text
13:42:19  LOW ALERT VOLUME: 94 alerts in hour 12 (floor 150) - sensor may be blind
```

**At the old floor of 50 that would have stayed silent.** Raising it to 150 two days earlier was the difference between a signal and nothing. The counter-reset branch also behaved correctly, reading the subsequent Suricata restart as a restart rather than a second outage.

Three separate changes validated by one event nobody arranged.

### But two new gaps surfaced

**The alert channel depends on the WAN.** The optical terminal lost power along with everything else, so the internet was down for the entire outage. All three `NO CAPTURE` alerts reached `alerts.json` — the detection pipeline worked perfectly — and every webhook post had nowhere to go.

Nothing was lost; the alerts are all still in the archive. But nobody was notified, at the exact moment notification mattered. There is no clean fix in a home lab: a second delivery path means cellular, which is disproportionate here. It is recorded as a known limitation rather than solved, and it generalises usefully — **an alerting channel that shares infrastructure with the thing it monitors will be unavailable in precisely the incidents you built it for.**

**The boot window swallows early events.** That `LOW ALERT VOLUME` message never became a Wazuh alert at all. The sensor logged it at 13:42, ten minutes after the host booted. The Wazuh VM starts third in the boot order behind a settle delay, so nothing was listening yet — and journald collection does not replay history on reconnect. The message went into a journal nobody was reading.

Rule 100120 itself was fine, confirmed afterwards by injecting a test message and watching it produce an alert and a Discord embed. The gap is timing, not logic.

That window is currently a minute or two, and it is exactly when things are most likely to be wrong: a sensor that comes back broken reports it into the void. Two mitigations are available — start the SIEM before the sensor in the boot order, or rely on the capture check's `OnBootSec=5min` second run, which does land after the manager is up. Neither is free, and the choice is recorded as open.

> The most useful test of a monitoring system is an outage you did not schedule. The synthetic test proved the control worked. The real one proved which parts of the system around it did not.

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

## Operational note: the manager's start timeout

On one restart, `systemd` reported a failed start while several daemons were in fact running. The default start timeout expired mid-sequence and `wazuh-control start` was killed partway through, leaving `wazuh-remoted` down — which meant **no agent could connect**, while `systemctl` reported a clean failure and `alerts.json` kept receiving events from the manager's own host.

A half-started SIEM is a worse state than a stopped one, because the surviving parts make it look alive.

```bash
sudo /var/ossec/bin/wazuh-control status
```

That is the authoritative view; `systemctl status` describes systemd's opinion, not the daemons. Recovery is to start via `wazuh-control` directly, which has no timeout. The permanent fix is a drop-in, which survives package upgrades:

```ini
# /etc/systemd/system/wazuh-manager.service.d/timeout.conf
[Service]
TimeoutStartSec=300
```

## Verification checklist

- [x] Suricata `eve.json` ingested and decoded by Wazuh (JSON decoder, post-fix, zero drop errors)
- [x] Reputation-list / inbound-scan noise demoted to level 3 — confirmed via `wazuh-logtest` replay of a real event
- [x] STUN noise suppressed entirely (level 0)
- [x] Severity 1 → level 10, severity 2 → level 7 promotions intact for everything not explicitly demoted
- [x] Level 7+ alerts deliver formatted Discord embeds within seconds
- [x] Baseline documented; every severity-1 soak event individually explained
- [x] **Production validation:** 778 demotion-rule hits confirmed in archived alerts over a ~59h window
- [x] Own gaming traffic (Steam, severity 1) demoted via rule 100110 — verified with `wazuh-logtest`
- [x] Competing IOC ruleset identified and understood; duplicate copy retired once the platform began shipping it natively — `wazuh-analysisd -t` now starts with zero warnings
- [x] Four non-functional suppression rules identified and removed; the `data.` field-prefix error documented
- [x] SCA findings demoted to level 3 — posture data no longer pages the alert channel
- [x] Hourly volume floor check live, floor raised to ~55% of baseline
- [x] **Five-minute capture check live and verified by taking the capture interface down** — `NO CAPTURE` alert delivered end to end
- [x] Malformed integration configuration found and fixed as a direct result of that test
- [x] **Both health controls validated by an unplanned power cut**, including the raised floor firing where the old value would not have
- [x] Rule 100120 confirmed functional by direct message injection after the boot-window loss
- [x] Decoder fix held over 72h — zero dropped events
- [ ] Close or accept the boot-window gap between sensor start and manager readiness

## Lessons learned

- **Baseline first, tune second.** Suppressing what you *assume* is noise risks suppressing signal; ~36 hours of measured data made every demotion defensible with a number.
- **Understand the engine, not just the syntax.** The file-order assumption was plausible, produced no errors, and silently failed. The `if_sid` parent/child pattern is Wazuh's actual precedence mechanism.
- **A rule outside the tree is a rule you are not controlling.** Four suppression rules were written without `if_sid`, making them top-level siblings of the classifiers they were meant to override. Nothing errors; the outcome just depends on traversal order rather than on your intent. `if_sid` is not a stylistic preference in Wazuh, it is the mechanism.
- **Pipelines fail silently; count everything.** A million events a day were vanishing with no dashboard symptom at all — only an error log and a `grep -c` exposed it.
- **Direction is the cheapest triage signal.** The same blocklisted IP means "background radiation" inbound and "possible compromise" outbound.
- **Alert on absence, not just presence.** Every detection failure in this project manifested as *less* output, never as an error.
- **But absence needs the right time window.** The volume floor was correct in signal and wrong in resolution — an hourly bucket cannot see a sub-hour outage, and a floor at 18% of baseline requires losing nearly the whole hour. Choosing what to measure is only half of designing a control; choosing *how often* and *against what threshold* is the other half, and it is the half that failed here.
- **A control you have not tested against the failure is a hypothesis.** The original health check was verified with a synthetic log message, which proved the alerting path and nothing about the detection logic. Breaking the system deliberately is the only test that counts — and it immediately exposed a broken delivery path that had been invisible in every log.
- **An unscheduled outage is the best test there is.** The power cut validated three separate changes at once and then found two gaps the deliberate test could not have: the alert channel sharing infrastructure with the monitored system, and a blind window during startup. Neither is a bug in anything; both are consequences of how the pieces are arranged.
- **Verify in production, not just in the test harness.** `wazuh-logtest` said the rules worked; auditing archived alerts proved they were firing at scale, and revealed a competing ruleset winning certain events all along.
- **Suppress your own heartbeat.** The all-clear from a health check is deliberately routed to level 0. Monitoring that pages on success trains its reader to ignore it.
- **Re-check remediations when the platform moves.** Relocating the IOC ruleset out of an upgrade-overwritten directory was correct when it was done and became a duplicate-definition bug months later when the vendor began shipping the same file. Configuration decisions have expiry dates.

## Next steps

- Verify rule 100108's parent in production — the deployed configuration drifted to a severity-1 parent, which would prevent it firing against severity-2 ET SCAN events
- Decide on the boot-window gap: reorder guest startup so the SIEM precedes the sensor, or accept it and rely on the capture check's post-boot run
- Add Wazuh agents' journald log collection so host telemetry produces rule-matchable events, not only inventory state
- Tune the volume floor once a full week of overnight baselines under the new value is available
- Trim `eve.json` at the source if decoder pressure returns
- Populate `<mitre>` blocks on technique-specific detections once Windows endpoint telemetry exists — the current ruleset is severity mapping and noise suppression, which have no honest ATT&CK mapping
- Grafana/ELK dashboards over the level-3 archive for trend analysis of background noise
