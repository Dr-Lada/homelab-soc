# 06 — Endpoint Monitoring & Configuration Assessment (Wazuh Agents)

## Overview

Everything documented so far watches the **network**: a passive IDS on a WAN-side tap, feeding a SIEM ([doc 02](./02-ids-suricata.md), [doc 03](./03-siem-wazuh-discord.md)). That covers one half of what a SOC actually triages. The other half — who logged in, what ran, which files changed, whether a host is configured sanely — was invisible.

This project closes that gap by deploying Wazuh agents to the lab's hosts, turning the existing manager from a network-alert processor into a genuine endpoint monitoring platform. It also produces something the network side could never give: a **measured configuration baseline** for each host, scored against CIS benchmarks.

It additionally addresses a limitation stated plainly in doc 02: because the network tap sits *before* NAT, the sensor cannot attribute any outbound flow to a specific internal device. Host-level telemetry is the answer to that, not a better sensor.

## What the agents provide out of the box

No custom configuration was required for any of this — it activates on enrolment:

| Module | What it gives |
|---|---|
| **Log collection** | Authentication events, `sudo` usage, PAM sessions, service logs |
| **Syscheck (FIM)** | File integrity monitoring on system directories |
| **SCA** | Automated CIS benchmark assessment, re-run on a schedule |
| **Syscollector** | Software inventory, listening ports, running processes |
| **Rootcheck** | Rootkit and anomaly detection |
| **Vulnerability detection** | CVE matching against the collected package inventory |

Within minutes of the first enrolment, real host events were arriving — `PAM: Login session opened`, `First time user executed sudo` — telemetry that simply did not exist in this environment before.

**One structural detail that caused a significant misreading later.** Not all of this arrives the same way. Log collection, FIM and rootcheck produce *events*, which flow into `alerts.json` and the alert pipeline. Syscollector inventory, SCA results and vulnerability findings are maintained as *state* in the indexer, and since Wazuh 4.8 they do not appear in `alerts.json` at all.

Two different data stores, two different query paths, and no error if you look in the wrong one. See *The agents were never silent* below.

## Deployment

| Host | Role | OS | Result |
|---|---|---|---|
| Manager | SIEM | Debian | Local agent (id 000) — but see the caveat below |
| IDS sensor | Suricata | Debian 13 | Enrolled |
| Hypervisor | Proxmox VE | Debian 13 | Enrolled |
| Desktop | Daily driver / backup target | Fedora | Enrolled |
| DNS replica | Pi-hole | Debian 13 | Enrolled |
| DNS primary (physical) | Pi-hole | Raspberry Pi Zero 2 W | **Deliberately skipped** |

Enrolment used the manager's authd service on port 1515, with the manager address supplied at install time so the agent self-registers rather than requiring manual key exchange:

```bash
# Debian-family
WAZUH_MANAGER="<manager-ip>" apt-get install wazuh-agent -y

# Fedora / RHEL-family
sudo WAZUH_MANAGER="<manager-ip>" dnf install wazuh-agent -y
```

### Four deployment details worth recording

**A minimal host had no GPG.** The Pi-hole VM is a bare Debian install without `gnupg`, so the repository key import failed silently at the first step — and everything downstream failed with it. Notably, `apt` then refused to use the unsigned repository rather than proceeding anyway:

```text
Error: The repository '...' is not signed.
Notice: Updating from such a repository can't be done securely, and is therefore disabled by default.
```

That is package signature verification working exactly as designed, and it is worth appreciating rather than working around. The fix was installing `gnupg` first — **not** disabling signature checks, which is the tempting one-flag shortcut in every guide and the wrong instinct.

**The desktop briefly enrolled as `Pending`.** New agents register before completing their first keepalive handshake; the status resolves to `Active` on its own within a minute. Worth knowing so it isn't mistaken for a firewall or SELinux problem — both were plausible suspects on that host, and neither was the cause.

**Agent traffic is outbound.** The desktop's firewall had recently been hardened by removing a large inbound port range ([doc 05](./05-backups-proxmox-nfs.md)). Agents connect *out* to the manager on 1514/1515, and firewalld permits established outbound connections by default, so no rule changes were needed — but this was verified rather than assumed.

**The vendor repository was left enabled after installation**, which caused a problem that took two months to surface. An unrelated `apt-get install` later pulled a newer agent build, and three of four agents ended up running *ahead* of their manager — the unsupported direction. Nothing warned, because nothing was watching version skew. All agent packages are now held, and the repository is disabled on the Fedora host. Detail in [doc 07](./07-patch-management.md).

## The host that did not get an agent

The physical Pi-hole runs on a Raspberry Pi Zero 2 W. Measured before installing anything:

```text
               total        used        free      shared  buff/cache   available
Mem:           416Mi       140Mi       141Mi       5.7Mi       193Mi       275Mi
Swap:          511Mi        28Mi       483Mi
```

The agent's measured footprint on comparable hosts was **~237 MB**. Against 275 MB available — on a board already touching swap — installing it would have pushed the device into sustained swap thrash. That device serves DNS for the entire network.

**The monitoring would have degraded the thing being monitored.** The agent was not installed. The replica Pi-hole runs identical software and provides the same class of visibility, so the marginal telemetry gained was not worth risking network-wide name resolution. (This contributed to a separate decision to promote the VM to primary DNS — see [doc 04](./04-dns-pihole-nebula.md).)

Two alternatives were considered and rejected for now: a trimmed agent with `syscollector`, `sca`, and `rootcheck` disabled, or accepting the swap pressure. The first remains viable if host visibility on that device ever becomes necessary.

## The agents were never silent

A note in the working log read *"three of four agents produce nothing — this gates the coverage matrix being meaningful."* It was wrong, and the way it was wrong is the useful part.

The conclusion came from counting `agent.name` occurrences in `alerts.json`. That measurement can only ever see event-type telemetry. Querying the indexer directly told a completely different story — all four agents shipping full inventory:

```bash
curl -k -u admin "https://127.0.0.1:9200/_cat/indices/wazuh-states-*?v"
```

```text
wazuh-states-inventory-packages     4,299 docs
wazuh-states-inventory-processes    1,213 docs
wazuh-states-inventory-services       608 docs
wazuh-states-inventory-ports          158 docs
wazuh-states-inventory-users          134 docs
wazuh-states-vulnerabilities        4,708 docs
```

Nothing was broken. The instrument was pointed at the wrong data store, and it reported an absence rather than an error.

Had a coverage matrix been built on that measurement, it would have contained three empty columns that were never empty — a matrix confidently documenting a gap that did not exist, while the real gaps sat elsewhere entirely.

The narrower gap that *does* exist: the agents have few `<localfile>` entries beyond the defaults, so idle Linux hosts generate very little rule-matching log telemetry. That is a configuration gap worth closing with journald collection, and it is a much smaller claim than "the agents produce nothing."

## Vulnerability detection, and two hosts it cannot see

Vulnerability detection runs on the package inventory the agents already collect, so it required no additional deployment. Measuring what it covers produced the most useful finding in this document.

**The Fedora workstation reported 2,801 packages and matched zero CVEs.**

A desktop with a browser, a games library and several thousand packages does not have zero known vulnerabilities. The agent was healthy and its inventory was complete — what never arrived was a single CVE match. Wazuh ships vulnerability feeds per distribution, and Red Hat advisories do not map onto Fedora package versions. With no matching feed the result is not an error. It is silence.

**The Wazuh server itself never appears in its own inventory.** It is enrolled as agent `000` and `agent_control -l` lists it, but `wazuh-states-inventory-system` holds exactly four documents for four agents. The host running the SIEM has no vulnerability coverage of its own — and it was found to be significantly unpatched, by hand, with nothing having flagged it.

Two blind spots, two unrelated causes, one identical symptom.

> **A zero in a vulnerability dashboard means either "no findings" or "no visibility", and the dashboard cannot tell you which.**

The only defence is knowing what a host *should* produce and noticing when it produces less — the same principle behind the alert-volume floor and capture check in [doc 03](./03-siem-wazuh-discord.md), arriving here from a third direction.

Honest coverage, which is what belongs in a matrix:

| Host | Event telemetry | Inventory | Vulnerability coverage |
|---|---|---|---|
| Hypervisor | Yes | Yes | Yes |
| IDS sensor | Yes | Yes | Yes |
| DNS replica | Yes | Yes | Yes |
| Wazuh server | Yes | **No** — agent 000 absent from inventory | **None** |
| Fedora desktop | Yes | Yes | **None** — no matching CVE feed |
| DNS primary (Pi Zero) | **None** — deliberately excluded | None | None |

Measurement and remediation of the findings themselves are in [doc 07](./07-patch-management.md).

## Configuration baseline (SCA)

Each agent ran an automatic CIS benchmark assessment. Results:

| Host | Policy applied | Passed | Failed | N/A | Score |
|---|---|---|---|---|---|
| Hypervisor | CIS Debian Linux 13 | 80 | 105 | 22 | 43% |
| Desktop | CIS Distribution Independent Linux v2.0.0 | 98 | 87 | 5 | 52% |

**The two scores are not comparable**, and that matters. Wazuh ships no policy for the desktop's specific distribution release, so it fell back to a generic Linux baseline containing different checks. Comparing a 43% against a 52% produced by different policies is meaningless — a detail that would be easy to miss and embarrassing to put in a report.

### Reading a compliance score honestly

The hypervisor's 43% looks alarming until the failures are actually read. A representative sample:

- *Ensure ufw is installed / enabled / default deny* — the hypervisor manages its own firewall subsystem. Installing and enabling a second, conflicting firewall to satisfy a checklist would be actively harmful.
- *Ensure web server services are not in use* — the hypervisor's management interface **is** a web server. That is the product.
- *Ensure separate partition exists for /var, /home, /tmp…* — would require reinstalling and repartitioning the host.
- *Ensure rpcbind services are not in use* — **required** by this environment's NFS backup architecture ([doc 05](./05-backups-proxmox-nfs.md)).
- *Ensure AIDE is installed* — file integrity monitoring is already provided by the agent's own syscheck module. Adding AIDE would duplicate tooling, not close a gap.

None of those are security gaps. They are a **generic server checklist being applied to a specialized appliance**, plus a couple of checks already satisfied by different means.

That is the central lesson of this exercise: *a compliance score is an input to judgement, not a verdict.* An analyst who remediates every failed check on an appliance without understanding its role is performing checkbox security, and stands a real chance of breaking production while believing they improved it. Equally, dismissing the whole report because some checks are inapplicable throws away the genuine findings buried in it.

### Triage framework

The 105 hypervisor failures were sorted into four buckets:

| Bucket | Approx. count | Disposition |
|---|---|---|
| Genuine, low-risk fixes | ~25 | Password/PAM policy, cron file permissions, account file permissions, login banners, unused client packages |
| Genuine, worth building properly | ~18 | `auditd` rules — sudoers changes, login/logout events, file deletion, kernel module loading, user/group modification |
| Structurally inapplicable | ~30 | Firewall subsystem mismatch, partition layout, "service not in use" checks describing the product itself |
| Already satisfied by other means | ~5 | File integrity (agent syscheck), log forwarding (agent → manager) |

The `auditd` group is the interesting one. Those checks are not asking for a config tweak; they are asking for **host-level audit telemetry** — precisely the visibility this project set out to gain. Implementing them is a build, not a fix, and is tracked as the next phase rather than pretended-away here.

## SCA findings are posture, not events

A later manager upgrade shipped an updated CIS Debian policy, and every previously-passing-or-unknown check was re-evaluated. Within minutes the Discord alert channel received **99 alerts** from a single scan.

The cause is a severity mismatch rather than a bug. Failed SCA checks arrive as rule `19007` and the per-scan summary as `19004`, both at level 7 — the threshold for Discord escalation in this environment. So every failed control pages, on every scan, forever.

**A failed benchmark check is posture data, not an event.** Nothing happened. The host was in that state before the scan and remains in it afterwards. Paging on posture confuses *"this configuration differs from a generic baseline"* with *"something is occurring"*, and it is exactly how an alert channel becomes noise that gets muted — which is a worse outcome than never having built the channel.

Both were demoted to level 3, keeping the findings in `alerts.json` and the SCA dashboard where they belong, and out of a channel meant for things that are happening. Rule detail in [doc 03](./03-siem-wazuh-discord.md).

There is a certain irony in the triage framework above arguing that the score should be read rather than chased, and then the alerting configuration treating each individual failure as urgent. The rules now match the reasoning.

## Verification

- [x] Agents enrolled and `Active` on four hosts plus the manager's local agent
- [x] Real host telemetry confirmed arriving (PAM sessions, sudo execution, agent connection events)
- [x] SCA baselines captured for the hypervisor and the desktop
- [x] Failures triaged into fix / build / inapplicable / already-covered
- [x] Resource-constrained host assessed with measurements and consciously excluded
- [x] **Inventory confirmed arriving from all four agents** — verified against the indexer directly, correcting an earlier conclusion drawn from the wrong data store
- [x] SCA findings demoted out of the alert channel and into the dashboard
- [x] Agent version skew corrected and agent packages pinned on every host
- [ ] Vulnerability coverage for the Wazuh server itself (agent 000 absent from inventory)
- [ ] Vulnerability coverage for Fedora, or a documented decision that it stays outside this pipeline
- [ ] Add journald `<localfile>` collection so idle Linux hosts produce rule-matchable events
- [ ] Remediate the low-risk SCA bucket across all hosts
- [ ] Implement `auditd` rules and confirm audit events reach the manager
- [ ] Re-run SCA after remediation and record the delta

## Lessons learned

- **Monitoring has a cost, and the cost is sometimes the deciding factor.** A 237 MB agent on a 416 MB device serving network DNS is not a trade worth making. Measuring first, then declining, is a better outcome than either installing blindly or refusing without evidence.
- **A compliance score means nothing without knowing what the machine is for.** The same 43% could indicate a badly neglected server or a correctly configured appliance being graded against the wrong rubric. Reading the individual findings is the entire job.
- **"Not applicable" deserves to be written down.** Documenting *why* a check was deliberately not remediated — with the architectural reason — is more valuable than a clean scorecard, and it is the artefact that survives someone else asking "why is rpcbind still running?" six months later.
- **A blocked install is sometimes the system protecting you.** The unsigned-repository refusal had an obvious bypass flag. Fixing the actual cause took one extra command.
- **Free telemetry is still telemetry.** Everything in this document beyond the agent installation itself was produced by default modules with zero custom configuration.
- **Know which data store answers your question.** Concluding that three agents were silent from `alerts.json` was reasonable and completely wrong — inventory and vulnerability state live in the indexer and structurally cannot appear there. A measurement is only as trustworthy as your understanding of what it can see, and an absence is the easiest result to misread.
- **A zero can mean "nothing found" or "nothing looked".** Both appeared here, from different causes, on the same day. Neither produced an error.
- **Severity is part of the design, not an afterthought.** The SCA integration worked perfectly and was unusable, because posture findings arrived at event severity. Deciding what deserves to interrupt someone is as much of a design decision as deciding what to collect.

## Next steps

- Add journald log collection to the agents so host events reach the rule engine, not just the inventory indices
- Resolve the two vulnerability-coverage blind spots, or document them as accepted gaps in the coverage matrix
- Work through the SCA remediation buckets, starting with the low-risk group
- Build the `auditd` ruleset and verify audit events flow through to the SIEM
- Tune host-event severity: decide what reaches the alert channel, applying the same "log everything, alert selectively" principle used for network alerts in [doc 03](./03-siem-wazuh-discord.md)
- Consider a trimmed agent profile for resource-constrained hosts should visibility on the Pi Zero become necessary
- Windows endpoint telemetry via Sysmon — `wazuh-states-inventory-hotfixes` is Windows-only and currently empty, so it populating will be the first proof the agent is genuinely working
