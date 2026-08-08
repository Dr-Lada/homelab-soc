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

Within minutes of the first enrolment, real host events were arriving — `PAM: Login session opened`, `First time user executed sudo` — telemetry that simply did not exist in this environment before.

## Deployment

| Host | Role | OS | Result |
|---|---|---|---|
| Manager | SIEM | Debian | Local agent (id 000) |
| IDS sensor | Suricata | Debian 13 | Enrolled (pre-existing) |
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

### Three deployment details worth recording

**A minimal host had no GPG.** The Pi-hole VM is a bare Debian install without `gnupg`, so the repository key import failed silently at the first step — and everything downstream failed with it. Notably, `apt` then refused to use the unsigned repository rather than proceeding anyway:

```text
Error: The repository '...' is not signed.
Notice: Updating from such a repository can't be done securely, and is therefore disabled by default.
```

That is package signature verification working exactly as designed, and it is worth appreciating rather than working around. The fix was installing `gnupg` first — **not** disabling signature checks, which is the tempting one-flag shortcut in every guide and the wrong instinct.

**The desktop briefly enrolled as `Pending`.** New agents register before completing their first keepalive handshake; the status resolves to `Active` on its own within a minute. Worth knowing so it isn't mistaken for a firewall or SELinux problem — both were plausible suspects on that host, and neither was the cause.

**Agent traffic is outbound.** The desktop's firewall had recently been hardened by removing a large inbound port range ([doc 05](./05-backups-proxmox-nfs.md)). Agents connect *out* to the manager on 1514/1515, and firewalld permits established outbound connections by default, so no rule changes were needed — but this was verified rather than assumed.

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

## Verification

- [x] Agents enrolled and `Active` on four hosts plus the manager's local agent
- [x] Real host telemetry confirmed arriving (PAM sessions, sudo execution, agent connection events)
- [x] SCA baselines captured for the hypervisor and the desktop
- [x] Failures triaged into fix / build / inapplicable / already-covered
- [x] Resource-constrained host assessed with measurements and consciously excluded
- [ ] Remediate the low-risk bucket across all hosts
- [ ] Implement `auditd` rules and confirm audit events reach the manager
- [ ] Decide which host-level events warrant Discord escalation versus dashboard-only
- [ ] Re-run SCA after remediation and record the delta

## Lessons learned

- **Monitoring has a cost, and the cost is sometimes the deciding factor.** A 237 MB agent on a 416 MB device serving network DNS is not a trade worth making. Measuring first, then declining, is a better outcome than either installing blindly or refusing without evidence.
- **A compliance score means nothing without knowing what the machine is for.** The same 43% could indicate a badly neglected server or a correctly configured appliance being graded against the wrong rubric. Reading the individual findings is the entire job.
- **"Not applicable" deserves to be written down.** Documenting *why* a check was deliberately not remediated — with the architectural reason — is more valuable than a clean scorecard, and it is the artefact that survives someone else asking "why is rpcbind still running?" six months later.
- **A blocked install is sometimes the system protecting you.** The unsigned-repository refusal had an obvious bypass flag. Fixing the actual cause took one extra command.
- **Free telemetry is still telemetry.** Everything in this document beyond the agent installation itself was produced by default modules with zero custom configuration. The gap between "no host visibility" and "CIS-scored hosts with FIM, log collection, and inventory" was one package install per machine.

## Next steps

- Work through the remediation buckets above, starting with the low-risk group
- Build the `auditd` ruleset and verify audit events flow through to the SIEM
- Tune host-event severity: decide what reaches the alert channel, applying the same "log everything, alert selectively" principle used for network alerts in [doc 03](./03-siem-wazuh-discord.md)
- Consider a trimmed agent profile for resource-constrained devices if visibility there becomes necessary
