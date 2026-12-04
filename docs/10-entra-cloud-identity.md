# 10 — Cloud Identity with Microsoft Entra ID (work in progress)

> **Status: work in progress, last updated 4 December 2026.** This document is updated at the end of each lab session. Everything above *Not done yet* has been done and checked; that section and the unticked boxes under *Verification* describe the plan, not results.

## Overview

[Doc 09](./09-windows-ad-lab.md) built an on-premises Active Directory domain and stopped at the cloud: hybrid identity and Conditional Access need a Microsoft Entra ID P1 or P2 licence, and every trial route checked at the time required payment details.

This project picks up there. It connects the lab to a Microsoft Entra ID tenant, and the goal is the identity work that Microsoft-stack employers ask for: hybrid identity from the lab domain, Conditional Access rolled out safely, and sign-in logs queried with KQL in Microsoft Sentinel.

## Environment

| Component | Details |
|---|---|
| Cloud subscription | Azure free account: 30 days of credit, spending limit left on |
| Identity licence | Microsoft Entra ID P2 trial: 100 licences, 30 days |
| On-premises source | `dc01`, the `lab.internal` domain controller from doc 09 |
| Admin identity | A tenant-native Global Administrator account, separate from the personal Microsoft account used to sign up |

## Cost controls before anything else

A cloud lab that runs on a time-limited credit needs its limits set before the first resource exists, not after the first surprise.

- **Budget alert on the subscription**, with actual and forecasted cost alerts. A budget only sends notifications; it never stops a resource.
- **Spending limit left on.** On the free account, the spending limit is what actually stops charges. Removing it is what "upgrade to pay-as-you-go" means, so the portal's repeated upgrade prompt is deliberately ignored. When the credit expires, the subscription stops instead of billing the card.
- **A hard end date.** All billable work (Log Analytics and Sentinel) has to finish before the credit expires.

## Tenant administration

### A tenant-native admin account

The tenant was created by signing up with a personal Microsoft account. That account works, but it is an outside identity attached to the tenant rather than a user that belongs to it. A dedicated Global Administrator account was created inside the tenant for the lab work, so administrative actions are logged against a proper tenant identity.

### MFA under security defaults

The first sign-in of the new admin stopped at *Action Required*: **security defaults**, Microsoft's baseline protection for new tenants, require every account to register multifactor authentication.

The second factor is a TOTP code stored in the password manager alongside the account's password. That is a deliberate trade-off: anyone who gets into the vault holds both factors. It is acceptable for a lab administrator. A hardware security key (FIDO2 passkey) is the planned stronger method, and it is the kind Conditional Access can require for administrators.

Security defaults and Conditional Access cannot be enabled at the same time. Switching security defaults off is therefore the *last* step of the Conditional Access rollout, after replacement policies exist, so the tenant is never left without MFA.

### Break-glass account

A second Global Administrator, `breakglass`, exists only for recovery. Conditional Access can lock every administrator out of a tenant if a policy is wrong, and the break-glass account is the one that every policy will exclude, so there is always a way back in.

- Generated long random password, stored separately from the main admin's credentials
- Its own MFA registration, enforced by security defaults on first sign-in
- Usage location and a P2 licence set at creation, so it is protected the same way as the main admin
- Tested once: signed in from a separate browser session, MFA registered, Global Administrator role confirmed, then signed out
- Not used for daily work

Known limitation: in a lab run by one person, both admin accounts' credentials sit with the same person and the same password manager. Separating them across devices is the improvement, and the reason it matters is written down here rather than assumed.

## Two permission systems, and just-in-time access

The tenant admin, a Global Administrator, could not see the Azure subscription at all: "No available items". That is by design. Microsoft cloud permissions are two separate systems:

| System | Controls | Example roles |
|---|---|---|
| Microsoft Entra roles | The directory: users, groups, licences, policies | Global Administrator |
| Azure role-based access control (RBAC) | Azure resources: subscriptions, workspaces, VMs | Owner, Contributor |

The personal account that created the subscription is its Owner. The tenant admin needed its own Azure role, so it was given **Contributor** on the subscription: enough to create and delete resources, but not to grant access to anyone else, which only Owner can. Least privilege, applied.

A broader shortcut exists: a Global Administrator can switch on *access management for Azure resources* and give itself rights over every subscription in the tenant. It is a legitimate recovery feature and was not used. It is also a step an attacker who takes over a Global Administrator would use, which makes it something to detect in the audit log rather than a convenience.

### The role arrived as eligible, not active

After the assignment, the admin still saw no subscription. The subscription's role assignment list showed why: the state was **Eligible, time-bound**, not Active. With Entra ID P2 in the tenant, the assignment had been made through **Privileged Identity Management (PIM)**. An eligible role grants nothing until it is activated.

Activation is done by the admin in PIM (My roles, Azure resources, Eligible assignments, Activate), with a duration and a written justification, and it can require MFA. The first attempt did not take effect; repeating the activation step by step did, and the role then appeared under Active assignments with an end time.

The eligible assignment was kept rather than replaced with a permanent one. The lab admin now has no standing access to Azure: access is requested when needed, comes with a logged reason, and expires on its own. When the portal shows no subscriptions at the start of a session, the cause is an expired activation, not a fault.

## The P2 trial: reading the payment before clicking

Activating the Entra ID P2 trial required a payment method, with a total of €0.00.

The first attempt used a single-use virtual card, which had worked for the Azure free account sign-up. The card provider declined it with the reason *recurring payments are not supported*. Microsoft had submitted the €0.00 authorisation as a recurring (subscription) payment, not a one-off check.

Because of that, the next question was whether the trial converts to a paid subscription by itself. The trial page in the Entra admin center answers it: 100 licences for 30 days, and "if you wish to upgrade to a paid version, you will need to purchase Microsoft Entra ID P2." No automatic conversion. A dedicated, revocable virtual card was used to activate it, and that card is deleted once the trial is confirmed.

### Licence assignment needs a usage location

Assigning the first P2 licence failed:

```text
License assignment cannot be done for user with invalid usage location.
```

Microsoft licences are tied to a country, and users created in the portal have no usage location by default. Setting it to Croatia on the user and assigning again worked: 1 of 100 licences assigned.

Users synchronised from `dc01` will arrive without a usage location in the same way, so this is a problem to solve during synchronisation rather than one user at a time.

## Test users and group-based licensing

Three cloud-only test users (`alice`, `bob`, `carol`) stand in for ordinary staff: no admin roles, usage location set at creation. Their sign-in names are user principal names in the tenant's `onmicrosoft.com` domain. They look like email addresses, but these users have no mailbox, which is why the directory's Mail field stays empty.

The first sign-in as `alice` required a password change (the admin only ever knew a temporary one) and MFA registration, enforced by security defaults for ordinary users as well as administrators.

Licences are assigned through a security group, `lab-users`, rather than user by user: every member receives Entra ID P2 automatically, and the same group will be the target of Conditional Access. This is also the answer to the usage-location problem at scale, together with setting usage location during synchronisation.

## Sign-in logs into Log Analytics

| Component | Setting |
|---|---|
| Resource group | `rg-lab`, tagged with its project and a delete-by date |
| Workspace | `law-lab`, an EU region, pay-as-you-go per GB |
| Daily cap | Set, so a mistake cannot use the credit overnight |
| Diagnostic setting | `entra-to-law`: AuditLogs, SignInLogs, NonInteractiveUserSignInLogs, ServicePrincipalSignInLogs, RiskyUsers, UserRiskEvents |

The workspace pricing page recommends *pay-as-you-go*. That is the workspace's billing tier (per GB ingested), not the subscription upgrade of the same name; the commitment tiers start at 100 GB a day and make no sense for a lab sending megabytes.

Only events that happen after the diagnostic setting is saved reach the workspace. Earlier sign-ins stay in Entra's own log and are never exported, so test sign-ins were made after saving it.

### First query: proving the pipeline

Saving a diagnostic setting proves nothing about delivery, so the pipeline was tested the only way that counts, by querying the workspace for real events:

```kusto
SigninLogs
| project TimeGenerated, UserPrincipalName, ResultType, ResultDescription, AppDisplayName
| order by TimeGenerated desc
```

Three rows came back, all to the Azure portal:

| Order | Account | ResultType | Meaning |
|---|---|---|---|
| 1 | admin | 0 | Successful sign-in |
| 2 | alice | 50055 | *The password is expired* |
| 3 | alice | 0 | Successful sign-in, a few minutes later |

The middle row is worth reading closely. Error 50055 looks like a failure, but it is the first-sign-in password change: a user created with a temporary password is treated as having an expired one. Followed minutes later by a success from the same user, it is ordinary onboarding, not an attack. Read without that context, a rule counting failed sign-ins would flag every new starter on their first day. Knowing what a result code means in the life of an account is part of tuning a detection, the same lesson as the Suricata noise baseline in [doc 03](./03-siem-wazuh-discord.md).

## Conditional Access: design before build

The first policy was designed on paper before anything was clicked. A Conditional Access policy answers six questions:

| Question | Decision | Reason |
|---|---|---|
| Name | `CA001-Require-MFA-lab-users` | A numbered pattern keeps a growing policy list readable |
| Include | The `lab-users` group | A narrow first target: a mistake affects three test users, not the tenant |
| Exclude | `breakglass` | The recovery account is excluded from every policy, so a faulty policy can never lock out the last way in |
| Target resources | All resources | Start closed and exclude a specific app if it breaks, rather than listing apps and leaving every new one unprotected |
| Grant | Grant access, require MFA | The control this policy exists to enforce |
| State | Report-only | Every sign-in is evaluated and logged, nothing is enforced, until the effect has been checked |

### Why the main admin is not excluded

The first draft of this design excluded the main admin account instead of the break-glass account, on the reasoning that administrators get stronger protection elsewhere. The goal was right and the method was wrong.

Conditional Access policies stack: when several apply to one sign-in, all of their requirements must be met. The production design for administrators is a second policy, not an exclusion:

| Policy | Who | Requires | Excludes |
|---|---|---|---|
| CA001 | Users (here `lab-users`, in production all users) | Any MFA | `breakglass` |
| CA002 (designed, not built in this lab) | The Global Administrator **role** | Phishing-resistant MFA (a FIDO2 security key or passkey) | `breakglass` |

A hardware key satisfies both policies at once, so nothing conflicts. Keeping the admin inside CA001 is the safety net: if CA002 were ever disabled or misconfigured, the admin would still need MFA. Excluding the admin from CA001 would have left the most powerful account with no MFA requirement the moment CA002 failed. CA002 targets the role rather than a named user, so anyone who becomes a Global Administrator later is covered automatically, and its key must be registered before the policy is enforced.

The break-glass account stays protected in a different way: a long random password, its own MFA, no daily use, and an alert on every sign-in.

### Report-only results: what CA001 would have done

Before checking, two predictions were written down: `alice` (in `lab-users`) would show success, and the admin (not in `lab-users`) would show not applied.

Then `alice` signed in from the usual workstation with her password, and **was not asked for MFA**. Security defaults treat ordinary users differently from administrators: users must register MFA, but are only challenged when Microsoft judges a sign-in risky, while administrators are challenged on every sign-in. A familiar device and network looked safe, so she went straight in.

The sign-in logs took well over 15 minutes to reach the workspace, and for a while the query returned nothing. The first check was whether the sign-in existed at all, by removing every filter, not whether the query was wrong. Once the data arrived:

```kusto
SigninLogs
| where TimeGenerated > ago(1d)
| mv-expand CAP = ConditionalAccessPolicies
| where tostring(CAP.displayName) == "CA001-Require-MFA-lab-users"
| project TimeGenerated, UserPrincipalName, ResultType, PolicyResult = tostring(CAP.result)
| order by TimeGenerated desc
```

| Account | PolicyResult | Meaning |
|---|---|---|
| alice | `reportOnlyInterrupted` | CA001 would have stopped the sign-in and asked for MFA |
| admin | `reportOnlyNotApplied` | Outside CA001's scope, as designed |

`ConditionalAccessPolicies` holds a list with one entry per policy in the tenant, so `mv-expand` turns it into one row per policy before filtering, and `tostring()` makes the comparison reliable on a dynamic value.

Three findings come out of this:

- **CA001 adds protection that security defaults does not give.** On the same sign-in, security defaults let the user in without MFA; CA001 would have required it. That is measured on a real sign-in, before anything was enforced.
- **Report-only policies are evaluated while security defaults is still on.** The expectation before testing was that they might not be evaluated at all. The data showed otherwise, which means a rollout can be measured first and security defaults switched off afterwards.
- **One prediction was wrong, for a useful reason.** `alice` was expected to show success because she had registered MFA. She had registered it, but had not *performed* it on this sign-in. Registered and performed are different things, and only the second satisfies a policy.

### Gap analysis before switching off security defaults

Turning security defaults off removes everything it did, not only what CA001 replaces. Security defaults gave three protections:

| Security defaults protection | Replaced by |
|---|---|
| MFA registration and challenges for users | CA001 (`lab-users` here, all users in production) |
| MFA on every administrator sign-in | **CA002-Require-MFA-admins**: targets the Global Administrator *role*, not a named user |
| Blocking legacy authentication, which cannot perform MFA at all | **CA003-Block-legacy-auth**: all users, client apps limited to Exchange ActiveSync and other clients, block access |

CA001 alone would have left the main admin able to sign in with a password only, the moment security defaults went off. CA003 is the first policy aimed at *all users*; the client-app condition is what stops "block all users, all resources" from blocking everyone.

All three policies exclude only `breakglass`. The break-glass account still meets MFA at Microsoft's admin portals, which Microsoft now requires for every account regardless of tenant policy, and is covered by its own sign-in alert.

### What If before enforcement

The What If tool evaluates policies against a simulated sign-in instantly, without waiting for logs. Predictions were made first, then checked:

| Test | User | Client app | Policies that apply |
|---|---|---|---|
| 1 | alice | Browser | CA001 |
| 2 | alice | Other clients (legacy) | CA001 and CA003; the block wins |
| 3 | admin | Browser | CA002 |
| 4 | breakglass | Browser | None |
| 5 | breakglass | Other clients | None |

Tests 4 and 5 are the ones that matter most before enforcement: whatever goes wrong with the policies, the recovery account is never affected. When several policies apply, every requirement has to be met and a block always wins, which is why test 2 ends in a block even though CA001 alone would grant access after MFA.

### Enforcement

The switch was done in one sitting, in an order that keeps the gap as short as possible:

1. Break-glass credentials ready, but not used. The existing admin session kept open as the first way back.
2. Security defaults disabled, with the reason *my organization is using Conditional Access*.
3. CA001, CA002 and CA003 switched from report-only to **On** straight away. The portal warned that CA002 applies to the signed-in administrator; that was expected, because the admin had MFA registered.
4. Tested from a separate browser session: the admin was asked for MFA (CA002), and `alice` was asked for MFA (CA001).

The `alice` result is the before-and-after in one line. The day before, under security defaults, she signed in from the same workstation without being asked for MFA. With CA001 enforced, she is asked every time.

## Microsoft Sentinel

### Which portal: a refusal, then an automatic connection

Microsoft Sentinel is moving from the Azure portal to the Microsoft Defender portal; the Azure portal experience is supported until March 2027. The plan was to work in the Defender portal, where the job market is heading.

Connecting a workspace to the Defender portal needs a Security Administrator in Entra ID **and** Owner on the subscription (or User Access Administrator plus Microsoft Sentinel Contributor). The lab admin holds only a PIM-eligible Contributor role, and Owner was deliberately not given to it, even temporarily: its job is administering the tenant, not owning the subscription.

The subscription's existing Owner is the personal Microsoft account used to sign up, so that account was the natural choice for a one-time Owner-level step. The Defender portal refused it twice:

- Without a tenant hint, the sign-in was routed to Microsoft's consumer side, where the account does not exist in the right tenant.
- With the tenant ID added to the portal address, the sign-in failed with `AADSTS500200`: personal Microsoft accounts are not supported for this application unless invited into an organisation.

The decision was to run Sentinel in the **Azure portal** for this lab, with the admin's normal Contributor activation and no new permission for anyone. That turned out not to matter: after Sentinel was enabled, every Sentinel page in the Azure portal forwarded to the Defender portal, and the Defender settings showed `law-lab` as the **connected primary workspace**. Microsoft connects new customers' workspaces to the Defender portal automatically. The manual onboarding was refused; the automatic one needed neither the personal account nor Owner for the admin.

The refusal still makes a point: a tenant should never be run from a personal account. It is an outside identity, and some administrative portals will not accept it at all.

Enabling Sentinel on the workspace starts a 31-day trial in which the first 10 GB a day of analytics ingestion is free. The Entra logs from a handful of users are a tiny fraction of that.

Entra logs already reach the workspace through the diagnostic setting `entra-to-law`. The Microsoft Entra ID data connector can create its own diagnostic setting, and a second setting pointing at the same workspace would store every sign-in twice: double the ingestion, and duplicate alerts. The existing setting is the only one.

### Detection 1: any break-glass sign-in

The break-glass account is excluded from every Conditional Access policy, so its protection is detection: any use of it should reach a human. The rule design was decided before it was written:

| Setting | Decision | Reason |
|---|---|---|
| Results | **Successes and failures** | A failed attempt on an account that is never used means someone is guessing its password or touching it without reason |
| Run every | 10 minutes | Frequency follows severity, not company size; the query looks at one account, so it is cheap |
| Look back | 1 hour | Only limits how much data each run searches |
| Which events count | **Logs that arrived in the last 10 minutes** (`ingestion_time()`) | See below |
| Severity | High | Unexpected use of an emergency Global Administrator |

```kusto
SigninLogs
| where ingestion_time() > ago(10m)
| where UserPrincipalName startswith "breakglass"
| project TimeGenerated, UserPrincipalName, ResultType, ResultDescription, IPAddress, AppDisplayName
```

**Why `ingestion_time()` and not `TimeGenerated`.** In this tenant, sign-in logs reached the workspace 15 to 30 minutes after the sign-in, sometimes longer. A rule that runs every 10 minutes and looks at the last 10 minutes of *sign-in time* would miss every late log. Widening the window to a day was the first idea, but a rule that runs every 10 minutes over the last day would find the same sign-in 144 times. Filtering on when the log *arrived* finds each sign-in exactly once, however late it is.

`startswith` keeps the lab query short. In production the exact address would be matched with `==` or `=~`, so that a similarly named account could not be caught by accident.

The rule was saved as a scheduled query rule, *Break-glass account sign-in (any result)*, that creates an incident. It is mapped to MITRE ATT&CK **T1078.004, Valid Accounts: Cloud Accounts**: the activity it watches for is the use of a real, valid cloud account, not an exploit. The rule editor's Initial Access list also offered T1664, which belongs to the mobile matrix and was left out, because a wrong mapping shows false coverage.

### Testing it: late logs, eight incidents, one rule

The 30 November break-glass sign-in happened before `entra-to-law` existed, so it was never exported, and the first query correctly returned nothing.

A new test sign-in, with one wrong password first, then did not appear anywhere that day: not in the workspace, not in Entra's own sign-in log, and the account's sign-in count stayed at zero. A query that grouped the day's sign-ins by account showed the other accounts but not the break-glass one, which ruled out the filter. The first explanation was the browser (private windows share one session) and the test was repeated in a single fresh private window. That explanation was wrong: both sign-ins were real and were logged, just very late, as the incidents below show.

The rule was created before either sign-in reached the workspace. Because it filters on arrival time, it caught both when their logs landed, with no manual step. The next morning the incident table held **eight** incidents for the two sign-ins:

```kusto
SecurityIncident
| where TimeGenerated > ago(2d)
| summarize arg_max(TimeGenerated, *) by IncidentNumber
| project IncidentNumber, Title, Severity, Status, CreatedTime
```

`SecurityIncident` writes a new row each time an incident changes, so `arg_max` keeps only the latest row per incident. The eight distinct incidents were created in three waves (3, 4 and 1 incident), each wave within two seconds. A sign-in with a wrong password, an MFA step and a success is several log rows; the rows arrived in batches; and the rule was set to *trigger an alert for each event*, so every row in every batch became its own alert and its own incident.

The detection worked end to end. The output did not: eight incidents for one test is the alert fatigue that teaches analysts to ignore a rule.

**Closing them.** All eight were resolved as **Benign Positive, Security testing**, with a comment. *Benign positive* means the rule fired correctly on real activity that was not harmful. *False positive* would have recorded the rule as wrong, and the rule's statistics would later have said so.

### Tuning: one event, one incident

Two settings, each fixing a different layer:

| Setting | Changed to | Fixes |
|---|---|---|
| Event grouping (rule logic) | Group all events into a single alert | One rule run produces one alert, however many log rows it finds |
| Incident correlation (Defender) | Enabled | Related alerts close together join one incident |

In the Defender portal, incident creation for analytics rules is handled by Defender's correlation engine, not by the rule's own alert-grouping settings from the Azure portal.

### The missing piece: entity mapping

The first test after tuning, two separate break-glass sign-ins (one clean, one with a wrong password first), produced **four** incidents instead of eight: event grouping was working, correlation was not.

Defender correlates alerts that share **entities**: the same account, IP address or device. The rule returned `UserPrincipalName` and `IPAddress` columns but never declared what they were, so to Defender the four alerts were anonymous and had nothing in common. Entity mapping had been left at its defaults when the rule was created.

| Entity | Identifier | Column |
|---|---|---|
| Account | FullName | `UserPrincipalName` |
| IP | Address | `IPAddress` |

The next test produced **one incident** containing all the alerts.

| Change | Incidents from one test |
|---|---|
| Original rule (an alert for each event) | 8 |
| Event grouping: one alert per rule run | 4 |
| Entity mapping: account and IP declared | **1** |

Entity mapping matters beyond grouping: the incident now shows the break-glass account as a user entity with its other activity, and the IP as an entity that can be looked up, which is where triage starts.

### Permissions: Contributor was not enough to manage rules

Editing the rule in the Defender portal failed: the *Analytics* page opened the workspace settings instead, and *Enable correlation* was greyed out with *you don't have permission to edit the selected rule*. The admin had an active Contributor role on the subscription, and a fresh sign-in after activation did not change it.

Two causes were possible: the activation not reaching the portal, or the portal expecting a Sentinel-specific role. The first was ruled out, and the second was tested by giving the admin **Microsoft Sentinel Contributor** on `rg-lab` only, as a PIM-eligible role activated when needed. Rule editing and correlation then worked. The role is scoped to the resource group that holds Sentinel and covers Sentinel content and nothing outside it.

One habit came out of this: after activating a role in PIM, sign out of the portal and back in. A tab opened before the activation does not know about it.

### Detection 2: a successful sign-in after repeated password failures

Several wrong passwords followed by a success can be a user who forgot and remembered, or an attacker who guessed right. The two look the same in the log; context separates them (the usual IP and country, a reset request, whether MFA followed). The rule's job is to surface the pattern so a person checks.

**Design decisions**

| Question | Decision | Reason |
|---|---|---|
| What counts as a failure | Only `50126`, wrong password | Counting every non-success row also counts the normal *MFA required* step, so an ordinary user signing in three times would look like a guessing attack |
| How many, how fast | 3 in a 5-minute block | Sensitive on purpose for a lab; around 5 in 10 minutes is a common production choice, below Entra's lockout at 10 attempts |
| Failures without a success | Not this rule | The password held, so the account is not taken over; that is a lower-severity pattern for its own rule |
| Severity | Medium | Most hits are users who forgot a password, but each one needs checking for a breach |
| MITRE ATT&CK | T1110.001, Password Guessing | Many passwords against one account. Password spraying (T1110.003) is one password against many accounts, and this rule cannot see it |

**Testing it with a positive and a negative case**

| User | Pattern created | Expected |
|---|---|---|
| alice | wrong passwords, then the right one | alert |
| bob | wrong passwords, then the right one | alert |
| carol | six wrong passwords, then gave up | no alert |

Counting failures alone showed all three users, as predicted: the first half of a detection cannot tell a takeover from a user who gave up. Joining the failures with later successes removed Carol, but also removed Alice.

Alice's raw timeline explained it. Her success came *between* her wrong passwords: three failures, a success, then more failures in the same 5-minute block. The first version only accepted a success after the *last* failure, so it missed her. An attacker's tool can produce exactly that shape (it guesses right on the third try and keeps sending attempts for a few seconds), so the rule was changed to accept a success at any point after the *first* failure in the block. The next run returned Alice and Bob, and not Carol.

```kusto
let failures = SigninLogs
| where tostring(ResultType) == "50126"
| summarize Failures = count(), FirstFailure = min(TimeGenerated), LastFailure = max(TimeGenerated) by UserPrincipalName, bin(TimeGenerated, 5m)
| where Failures >= 3;
let successes = SigninLogs
| where tostring(ResultType) == "0"
| project UserPrincipalName, SuccessTime = TimeGenerated, SuccessIP = IPAddress;
failures
| join kind=inner successes on UserPrincipalName
| where SuccessTime between (FirstFailure .. LastFailure + 15m)
| summarize Failures = max(Failures), FirstFailure = min(FirstFailure), FirstSuccessAfter = min(SuccessTime), SuccessIP = take_any(SuccessIP) by UserPrincipalName
```

`let` names two result sets, and `join kind=inner` keeps only users in both, which is what drops a user with failures and no success. The `between` line makes the success belong to the failures: no earlier than the first failure, no later than 15 minutes after the last.

Two details from the raw data: one wrong-password attempt was sometimes logged as two rows in the same second, which inflates counts slightly; and `bin()` cuts the clock into fixed 5-minute slices, so attempts that cross a boundary are split between two blocks.

**As a scheduled rule**

| Setting | Value | Reason |
|---|---|---|
| Run every / look back | 1 hour / 2 hours | The pattern spans up to about 20 minutes and logs arrive up to an hour late, so each run must see both the failures and the success |
| Event grouping | One alert per run | Learned from detection 1 |
| Entity mapping | Account = `UserPrincipalName`; IP = the IP of the *successful* sign-in | Correlation needs entities, and the success IP is the analyst's first question |
| Incident correlation | Enabled | Overlapping runs can find the same event twice; correlation puts both in one incident |

The overlap and the hourly schedule mean an alert can arrive up to about two hours after the event. That is acceptable for a Medium rule; a faster version would need the arrival-time filtering used in detection 1, which is harder to combine with a join.

## Not done yet

- **Hybrid identity:** Microsoft Entra Cloud Sync from `dc01`, including usage location for synchronised users
- **More KQL detections:** password spraying (many accounts, few failures each, from one IP), sign-ins from two countries minutes apart, new app consent, and an absence alert when sign-in logs stop arriving
- **Clean-up:** billable resources removed before the credit expires

## Verification

- [x] Budget alert created before any resource
- [x] Spending limit left on; no upgrade to pay-as-you-go
- [x] Tenant-native Global Administrator created, MFA registered under security defaults
- [x] Entra ID P2 trial active (P1 and P2 entitlements of 100 each), confirmed not to auto-convert
- [x] P2 licence assigned to the admin account after setting its usage location
- [x] Break-glass account created, MFA registered, role confirmed and sign-in tested
- [x] Tenant admin given Contributor on the subscription as a PIM-eligible role; activation tested
- [ ] Cloud Sync from `dc01` working
- [x] CA001 designed and created in report-only mode, break-glass excluded
- [x] CA001 report-only results checked in the sign-in logs (`alice` interrupted, admin not applied)
- [x] Gap analysis done: CA002 (admins) and CA003 (legacy auth) created in report-only
- [x] What If: all five scenarios matched predictions; break-glass unaffected by every policy
- [x] Security defaults switched off; CA001–CA003 enforced; admin and `alice` both challenged for MFA
- [x] Three test users created; first sign-in enforced password change and MFA
- [x] Licences assigned through the `lab-users` group
- [x] Workspace `law-lab` with daily cap; diagnostic setting `entra-to-law` saved
- [x] Sign-in events confirmed arriving in `law-lab` with a KQL query
- [x] Sentinel enabled; workspace connected to the Defender portal automatically after the manual onboarding was refused
- [x] Detection 1 designed and saved as a scheduled rule: any break-glass sign-in, filtered on arrival time
- [x] Detection 1 raised incidents from two real test sign-ins, end to end, with no manual step
- [x] Eight test incidents resolved as Benign Positive, Security testing
- [x] Rule tuned: single alert per run, incident correlation on, mapped to T1078.004
- [x] Admin given PIM-eligible Microsoft Sentinel Contributor on `rg-lab` for rule management
- [x] Tuning confirmed: with entity mapping, a test produces one incident (8, then 4, then 1)
- [x] Detection 2 (success after repeated failures) designed, tested with positive and negative cases, fixed after a missed case, saved as a scheduled rule with entities, MITRE T1110.001 and correlation
- [ ] Detection 2 raises one Medium incident from a fresh test, and none for the negative case
- [ ] Further KQL detections written and tested
- [ ] Billable resources deleted before the credit end date
