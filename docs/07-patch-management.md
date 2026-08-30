# 07 — Patch Management & Vulnerability Measurement

## The problem I didn't know I had

I sat down to plan the next build project. Before adding anything I checked what was already running, and the hypervisor came back with 81 pending packages — openssl, expat, bind9, the util-linux stack, the QEMU packages sitting underneath every VM. Several were security updates that had been available for weeks.

Uptime was 40 days. The running kernel had been built three months earlier, and a newer one was already installed on disk, waiting for a reboot nobody had scheduled. `/var/log/apt/history.log` held exactly one entry: the day I installed the Wazuh agent. The host had never been patched since it was built.

The uncomfortable part is that this host runs the entire monitoring stack.

## The detection worked. The review process didn't.

Wazuh's vulnerability detection module was enabled and correctly configured the whole time. It had been reporting those CVEs for weeks.

Since version 4.8, vulnerability findings don't go to `alerts.json`. They're maintained as state in the indexer and surfaced in the Vulnerability Detection module of the dashboard. I had been reading `alerts.json` and the alert stream, where they structurally cannot appear.

Nothing failed. The data existed, the tooling worked, and nobody looked at it. Detection without a review process isn't detection — it's a log file with better branding.

That framing also corrected a second belief. I had recorded that three of four agents "produce nothing", because I'd counted `agent.name` occurrences in `alerts.json`. Querying the indexer directly showed all four shipping complete system inventory: 4,299 packages, 1,213 processes, 608 services, 158 open ports.

The agents were never silent. My instrument was pointed at the wrong data store — and had I built a coverage matrix from that measurement, it would have contained three empty columns that were never empty.

## Establishing a baseline

Before patching anything I recorded the number, so the result would be measurable rather than assumed:

```bash
curl -k -u admin "https://127.0.0.1:9200/_cat/indices/wazuh-states-*?v"
```

4,708 vulnerability findings across four hosts.

Then per host, which is what tells you where to aim:

```bash
curl -k -u admin "https://127.0.0.1:9200/wazuh-states-vulnerabilities-wazuh/_count?q=agent.name:<host>"
```

| Host | Findings | Role |
|---|---|---|
| Pi-hole VM | 2,502 | Replica DNS |
| Suricata VM | 1,838 | IDS sensor |
| Proxmox host | 368 | Hypervisor |
| Fedora workstation | 0 | Desktop |

Simple URI queries rather than aggregations, deliberately — they don't depend on knowing how the fields are mapped, which matters when you're querying an index whose schema you haven't read yet.

## The zero is the interesting number

A Fedora desktop with a browser, a games library and several thousand packages does not have zero known vulnerabilities.

The agent was healthy. It reported system inventory, hardware, and 2,801 packages. What it never produced was a single CVE match.

Wazuh ships vulnerability feeds per distribution, and Red Hat advisories don't map onto Fedora package versions. With no matching feed the result isn't an error — it's silence, rendered identically to a clean bill of health.

The same shape appeared a second time. The Wazuh server itself is enrolled as agent `000`, and `agent_control -l` lists it. But it never appears in the system inventory index, which holds exactly four documents for four agents. **The host running the SIEM has no vulnerability coverage of its own.** I patched it by hand, and nothing would ever have told me it needed patching.

Two blind spots, two different causes, one identical symptom: a zero.

This is worth sitting with, because a dashboard cannot distinguish them. "No findings" and "no visibility" render the same. The only defence is knowing what a host *should* produce and noticing when it produces less — the same principle that the IDS volume floor and the SIEM capture check exist to enforce in [doc 02](./02-ids-suricata.md) and [doc 03](./03-siem-wazuh-discord.md), arriving here from a third direction.

## Patching, and what patching cannot fix

Patched every Debian host with `apt full-upgrade` rather than `apt upgrade` — plain `upgrade` holds back packages that need new dependencies, which is exactly how a host ends up half-patched — then rebooted onto current kernels.

Findings after:

| Host | Before | After | Resolved |
|---|---|---|---|
| Pi-hole VM | 2,502 | 1,029 | 1,473 |
| Suricata VM | 1,838 | 599 | 1,239 |
| Proxmox host | 368 | 163 | 205 |
| **Total** | **4,708** | **1,791** | **2,917** |

The index's `docs.deleted` counter matched the drop exactly, confirming these were genuine deletions rather than a re-evaluation artifact — worth checking, because a number falling is not by itself evidence that the thing you did caused it.

**Roughly 40% survived on every host.** Three fully patched machines still carry 1,791 findings between them. Those are CVEs the distribution has acknowledged and not yet shipped fixes for.

That ratio is the useful output. "Patch everything" resolves about 60% and then stops, and what remains needs a different conversation entirely — compensating controls, or documented risk acceptance, or knowingly accepting exposure. Treating a non-zero vulnerability count as a failure of patching misreads what the number is.

## Automating it, scoped deliberately

Security updates automatically, everything else by hand.

```bash
sudo apt install unattended-upgrades needrestart
sudo dpkg-reconfigure -plow unattended-upgrades
sudo unattended-upgrades --dry-run --debug
```

The dry run is the part worth reading. It prints the allowed origins and shows every repository it refuses:

```text
Marking not allowed <...packages.wazuh.com...> with -32768 pin
Marking not allowed <...download.proxmox.com...> with -32768 pin
```

Both risky repositories excluded by the stock configuration, with no editing. Debian security updates apply; SIEM components and hypervisor packages do not. Those are version-coupled systems where an unattended upgrade can break a running deployment — the SIEM in particular requires its indexer, server and dashboard to match on the patch level.

Worth being precise about what the default actually allows, because I initially described it wrongly: it permits the main stable archive *alongside* the security archive, and excludes `stable-updates`. For Debian stable that main archive only moves at point releases, so it's a mild inclusion — but it isn't security-only, and it's better to know that than to assume it.

`Automatic-Reboot` stays off everywhere. On a hypervisor an unattended reboot takes every guest with it.

### Package pinning, and why it was needed

A separate problem surfaced while auditing versions: three of four agents were running a *newer* build than their manager. Wazuh supports agents at the same version as the manager or older, never newer.

The cause was visible in `apt update` output. The vendor repository had been left enabled after installation, so an unrelated `apt-get install` months later pulled whatever was current at that moment. Nothing warned, because nothing was watching version skew.

```bash
sudo apt-mark hold wazuh-agent
```

On the Fedora host the equivalent is disabling the repository, since `apt-mark` doesn't exist there — a reminder that "run this on every host" is rarely true in a mixed-distribution environment.

The upgrade order that follows from this is: manager first, confirm healthy, then unhold and move the agents. Never the reverse.

A held package is skipped by every future upgrade *silently*, which is the point and also the sharp edge. `apt-mark showhold` is how you find out what you've quietly frozen, and it belongs in any pre-upgrade check.

## The reboot problem, which automation makes worse

The 40-day uptime taught this the slow way: a patch on disk and a patch in memory are different things. `openssl` gets updated while every running process keeps the old library mapped, and a new kernel sits in `/boot` doing nothing.

Automation makes that failure quieter, not rarer. Without a prompt at the end of a manual upgrade, nothing tells you a restart is owed.

`needrestart` covers the services — it detects processes still holding deleted libraries and reports what wants restarting. The kernel needs a real reboot, so those stay a scheduled monthly task rather than an automated one.

## What was deliberately left manual

The workstation is patched daily, by hand, by someone sitting in front of it. That is better than automation for that machine: changes are seen as they happen and somebody is present when something breaks.

The four servers were automated precisely because nobody was watching them. The distinction is about supervision, not about which host matters more — and it produces the mildly awkward result that the best-maintained machine in the lab is also the one the SIEM cannot measure.

## Closing the loop

Automation you don't monitor is automation you'll discover has been broken for six months.

The vulnerability count is the instrument. It should fall as patches land and then stay roughly flat. A count that climbs week over week means the automation stopped — a cheaper signal than auditing four hosts by hand, and one that costs a single query.

## What this leaves in the coverage matrix

Honest entries beat green ones:

| Host | Vulnerability coverage | Patching |
|---|---|---|
| Proxmox host | Wazuh agent | Automated, security only |
| Suricata VM | Wazuh agent | Automated, security only |
| Pi-hole VM | Wazuh agent | Automated, security only |
| Wazuh server | **None** — agent 000 absent from inventory | Automated, security only |
| Fedora workstation | **None** — no matching CVE feed | Manual, daily, by hand |

Two of five hosts have no vulnerability visibility. That belongs written down, because a matrix showing full coverage while two hosts are unmeasured is worse than no matrix at all — it converts an unknown into a false assurance.

## Verification

- [x] Baseline recorded before any patching, per host as well as in total
- [x] All four Debian hosts patched with `full-upgrade` and rebooted onto current kernels
- [x] Result measured against the baseline, with `docs.deleted` confirming genuine removal rather than re-evaluation
- [x] `unattended-upgrades` and `needrestart` deployed on all four servers
- [x] Repository exclusions confirmed in `--dry-run --debug` output rather than assumed from the config
- [x] Timers confirmed active and `20auto-upgrades` values confirmed set to `1` — a config file that says `0` looks identical to one that says `1` at a glance
- [x] Agent version skew corrected and packages pinned on every host
- [ ] Vulnerability coverage for the Wazuh server itself
- [ ] Vulnerability coverage for Fedora, or a documented decision that it stays outside this pipeline
- [ ] Weekly count check established as a habit rather than an intention

## Lessons learned

- **Data you don't review isn't detection.** The finding existed for weeks in a module built exactly for it. The gap was in the process, not the tooling, and that is the harder kind to notice.
- **Check which data store answers your question.** Concluding that agents were silent from `alerts.json` was reasonable and wrong; inventory and vulnerability state live in the indexer and structurally cannot appear there. A measurement is only as good as knowing what it can see.
- **A zero means "no findings" or "no visibility" and a dashboard cannot tell you which.** Both appeared here, from different causes, on the same day.
- **"Fully patched" is not "no vulnerabilities."** Around 40% of findings survived complete patching on every host. That residual is what compensating controls and risk acceptance are for, and treating it as a failure of patching misreads the number.
- **Measure before and after, or you have a chore rather than a control.** The same work is either "I ran some updates" or "2,917 findings resolved, 1,791 remaining with no fix available" depending entirely on whether a baseline was recorded first.
- **Scope automation to what's safe to automate unattended.** Security updates rarely break systems. Version-coupled application stacks do. Both were in the same `apt update` output and only one belongs in an unattended job.
- **Version skew accumulates silently.** A vendor repository left enabled after installation will keep upgrading its package on any unrelated `apt` invocation, in whichever direction the repository happens to be moving.
- **Installed and running are different states.** A patched library that no process has reloaded, and a kernel sitting unbooted in `/boot`, both count as patched to every tool that checks versions.
