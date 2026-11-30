# 08 — Access & Credential Management (SSH Agent: 1Password, then Proton Pass)

> **Update, November 2026.** Interactive SSH has since moved from the 1Password SSH agent to the **Proton Pass SSH agent**. The sections below record the original migration and access review as they happened; [the last section](#update-november-2026-moving-to-proton-pass) covers the move to Proton Pass and what was checked.

## Overview

Every host in this lab is reached by SSH, and until recently that meant a private key sitting unencrypted on a workstation. Anyone with read access to one home directory had root on the hypervisor.

This project moves interactive SSH onto the **1Password SSH agent**, so no private key exists on disk and every use requires explicit authorization. The migration also turned into an access review, which found a stale root credential nobody had thought about since July.

It is the smallest project in this repository and the one most directly transferable — key hygiene and access review are ordinary work in any security role.

## What was wrong with the previous setup

A single Ed25519 key pair in `~/.ssh/`, installed on several hosts, used for everything.

Nothing about that is unusual, and nothing about it is good:

- The private key was a file. File permissions were the only thing protecting it.
- It was used without any per-use confirmation. Nothing distinguished an intended connection from one initiated by something else running as the same user.
- It had been installed on hosts at different times for different reasons, and no record existed of which hosts trusted it.
- It had a comment naming a tool that was no longer in regular use — which turned out to matter.

## How the agent changes the model

The 1Password SSH agent holds keys inside the application. SSH clients authenticate *through* the agent and never receive the private key; it never leaves the app. Only clients that have been explicitly authorized can use a key, and that authorization lasts until 1Password locks.

Three consequences worth being precise about:

- **No key material on disk.** Backing up the workstation, or reading its filesystem, yields nothing usable.
- **Authorization is per *client*, not per connection.** Approving `ssh` once means `ssh` stays approved until the vault locks. Convenient, and it means SSH security is now bound to the 1Password lock timeout — which is a setting worth checking deliberately rather than inheriting.
- **A human has to be present.** That is the point for interactive access and disqualifies the agent entirely for automation, covered below.

## Setup

**The install method matters.** The agent does not work with Flatpak or Snap installations of 1Password. Verify before doing anything else:

```bash
rpm -q 1password
flatpak list | grep -i 1password
```

Enable under Settings → Developer → *Use the SSH agent*, then confirm the socket exists:

```bash
ls -la ~/.1password/agent.sock
SSH_AUTH_SOCK=~/.1password/agent.sock ssh-add -l
```

Keys must be created as the **SSH Key** item type (Ed25519 or RSA), active, and in a vault the agent is configured to use. Two were created: one for the lab hosts, one for GitHub.

**Why two rather than one per host.** Finer-grained keys give finer-grained revocation, but SSH servers cut a client off after a limited number of key attempts, so past roughly six keys in an agent you start needing per-host `IdentityFile` matching to avoid spurious authentication failures. For six machines under one person's control, the added complexity buys very little. One key per *trust domain* — the lab, and a third-party service — is the useful split.

### SSH client configuration

The application offers to edit `~/.ssh/config` automatically. It was done by hand instead, because that file already contained working host aliases and because ordering matters:

```text
Host github.com
    HostName github.com
    User git

Host pve
    HostName 192.168.0.20
    User root

Host wazuh
    HostName 192.168.0.40
    User homelab

# ... remaining hosts ...

Host *
    IdentityAgent ~/.1password/agent.sock
```

**`Host *` goes last.** SSH takes the first value it finds for most options, so a wildcard block placed above specific host entries shadows them.

Most clients read `IdentityAgent` from the config file; `SSH_AUTH_SOCK` is the alternative, and where both are supported `IdentityAgent` generally wins. On systems where a desktop keyring starts its own SSH agent, that agent's socket can take precedence — worth checking `echo $SSH_AUTH_SOCK` if keys mysteriously aren't offered.

### Installing public keys, and a tooling trap

`ssh-copy-id` is the obvious way to distribute the public key, and it silently does the wrong thing here. It defaults to `~/.ssh/id_ed25519.pub` — a *file* — and cannot read a key that exists only inside the agent. Run against a host that already trusted the old key, it reported success:

```text
WARNING: All keys were skipped because they already exist on the remote system.
```

The old key was already there. The new one was never installed, and nothing said so.

The workaround is to export the public key to a temporary file and be explicit:

```bash
ssh-copy-id -f -i /tmp/homelab.pub <host>
rm /tmp/homelab.pub
```

`-f` skips the already-installed check that produced the misleading result; `-i` with a `.pub` file installs exactly that key.

A public key is safe to write to a temp file and safe to paste anywhere — it is public by construction, which is why it lives in `authorized_keys` and in service settings. The private key is the only thing that matters.

## The exception: machine-to-machine access

The backup automation ([doc 05](./05-backups-proxmox-nfs.md)) uses an SSH key from the hypervisor to the storage host, wrapped in a forced command, to trigger an idle-checked shutdown after the weekly job. It runs at 07:00 on a Sunday with nobody present.

**That key cannot move to the agent**, because the agent requires a human to approve. It stays a file on disk, and that is correct rather than a compromise: it is scoped by a forced command so it cannot open a shell, it is restricted to one destination, and its purpose is documented.

The distinction is worth stating plainly, because "no keys on disk" is the kind of rule that gets applied absolutely and then breaks something:

| Access type | Mechanism | Why |
|---|---|---|
| Interactive, human | 1Password agent | Per-use authorization, no key at rest |
| Automated, unattended | File-based key, forced command | No human present to approve |

Automation needs credentials that work without a person. The answer is not to force it through an interactive mechanism; it is to scope the credential tightly and write down what it is for.

## The access review

Migrating meant enumerating which hosts trusted which keys — which is an access review whether or not it is called one.

Counting the authorized keys on each host produced an immediate question:

```bash
ssh pve "grep -c . /root/.ssh/authorized_keys"     # 3
ssh suricata "grep -c . ~/.ssh/authorized_keys"    # 2
ssh pihole "grep -c . ~/.ssh/authorized_keys"      # 1
```

Three root-level keys on the hypervisor. Listing them with fingerprints and comments — safe output, since fingerprints are hashes of public keys and reveal nothing — identified all three:

| Key | Type | Verdict |
|---|---|---|
| `root@pve` | RSA-4096 | **Keep.** Proxmox generates this at install for inter-node SSH. Present on every PVE host, clustered or not |
| `proxmox-backup-shutdown` | Ed25519 | **Keep.** The forced-command automation key above |
| A tooling key from July | Ed25519 | **Revoke.** Provisioned for a tool no longer in regular use |

Two of those looked equally deletable at first glance. The RSA key in particular was almost removed on the assumption that it was leftover from manual setup — its timestamp matching the Proxmox install date, and the presence of the matching private key in `/root/.ssh/`, is what identified it. (Also worth knowing: `/root/.ssh/authorized_keys` on Proxmox is a symlink into `/etc/pve/priv/`, the cluster filesystem.)

**The third was the finding.** A key granting root on the hypervisor and shell on the IDS sensor, provisioned in July for a specific purpose, still fully valid weeks after that purpose ended. Nothing had gone wrong. Nothing was monitoring it. It would have remained valid indefinitely, because credentials do not expire on their own and nobody had reason to look.

That is the ordinary shape of the problem in real environments: access granted for a reason that ended, never revoked, because revocation is nobody's job unless it is somebody's job.

### Revoking it safely

Removing your own remaining access to a host is a genuinely easy mistake, so each step was ordered to keep a way back:

1. Confirm the replacement credential works on the host **first**.
2. Back up `authorized_keys` before editing.
3. Remove one line. Save.
4. **Verify access still works before touching the next host.**
5. Only after every host is confirmed, delete the local private key.

```bash
cp /root/.ssh/authorized_keys /root/.ssh/authorized_keys.bak-<date>
# edit, remove the line
ssh <host> "hostname"     # must succeed before proceeding
```

The final state was verified the only way that proves anything: with the old private key deleted from the workstation, every host was reconnected to. Anything still working could only be going through the agent.

## Emergency access

Removing the on-disk key removed the fallback along with it. That is a real trade and it needs an answer.

The answer here is the **Proxmox web console**, which requires no SSH key, no agent, and no guest to be running. It reaches every VM and container directly. Arguably a better emergency path than a spare key, because it also works when SSH itself is broken — which had already been demonstrated during an unrelated power cut, when the capture interface configuration failed and a guest would not start.

It was tested rather than assumed.

The deeper fallback is a monitor and keyboard on the hypervisor, for the case where it will not boot far enough to serve a web page.

## Side effect: GitHub over SSH

With the agent running, the repository remote was switched from HTTPS to SSH:

```bash
git remote set-url origin git@github.com:<user>/<repo>.git
```

Personal access tokens are long-lived bearer credentials that live in a config file or a credential helper. Replacing them with an agent-held key that requires authorization removes a stored secret rather than relocating one. The same key can also sign commits.

## Verification

- [x] Install method confirmed compatible (not Flatpak or Snap)
- [x] Agent socket present, both keys listed
- [x] `~/.ssh/config` edited by hand with `Host *` last, verified free of non-ASCII whitespace
- [x] GitHub authenticated through the agent; repository remote switched from HTTPS to SSH
- [x] Public key installed on all four lab hosts
- [x] Authorized keys enumerated on every host and each one identified before any deletion
- [x] Stale credential revoked from both hosts that trusted it, with backups taken and access verified between each step
- [x] Local private key pair deleted — **no SSH private keys at rest on the workstation**
- [x] All hosts reconnected to with the local key gone, proving the agent path
- [x] Emergency console access confirmed reachable
- [ ] Decide whether the remaining hosts (physical Pi-hole, the two LXCs) need the lab key or are reached via the hypervisor
- [ ] Review the 1Password lock timeout, since SSH access is now bound to it

## Lessons learned

- **Migrating a credential forces an inventory, and the inventory is where the findings are.** The stale root key was not discovered by looking for stale keys. It surfaced because moving to a new mechanism required enumerating the old one, and enumeration is most of an access review.
- **Access outlives its purpose by default.** Credentials do not expire on their own, and nothing in a normal setup reminds you they exist. "Provisioned for a task that ended" is one of the most common real findings in access reviews, and it looks exactly like this: a key with a descriptive comment naming something you stopped doing.
- **Identify before deleting.** Two of the three keys on the hypervisor looked equally removable, and one was generated by the platform itself. Removing it would have been harmless here and could break inter-node SSH in a clustered environment. A key you cannot account for is a question, not automatically a problem.
- **Order revocation so you always have a way back.** Verify the replacement, back up, remove, verify again, then move on. The failure mode is locking yourself out of the machine you are securing, and it is entirely avoidable with sequencing.
- **"No credentials on disk" cannot be an absolute rule.** Unattended automation needs a credential that works without a human. The right response is to scope it tightly — a forced command, a single destination — and document it, not to pretend it can be eliminated.
- **A convenience feature is also a security control.** Per-use authorization only means something if the lock timeout is short enough to matter. Enabling the agent moved the trust boundary rather than removing it, and the new boundary is a setting.
- **Fingerprints are safe to share; private keys never are.** Knowing which of the three is which is basic, and it is the difference between being able to ask for help and being unable to.

## Update, November 2026: moving to Proton Pass

The rest of the workstation's accounts moved to Proton, so SSH followed: the keys now live in **Proton Pass** and are served by its SSH agent, which is switched on in the desktop app (Settings → General → *Use Proton Pass as SSH agent*, which generates the shell setup command). The security model is the same as before: the private key stays inside the vault, clients authenticate through the agent, and unlocking the vault is what unlocks signing.

The design decisions above carry over unchanged: one key per trust domain, `Host *` last in `~/.ssh/config`, the forced-command backup key staying file-based, and the Proxmox console as the emergency path.

### A second migration is a second access review

Swapping one agent for another leaves the old agent's public keys in every `authorized_keys` file unless someone removes them, so this move repeats the review from the first migration. A public key whose private half sits in an app you no longer use is the same finding as the July tooling key: access that outlived its purpose.

The check compares fingerprints, which are safe to print, on both ends: what the agent offers on the workstation (`ssh-add -l`) against what each host trusts (`ssh-keygen -lf` on its `authorized_keys`). Every host key must be either a current Proton Pass key or one of the documented exceptions (`root@pve`, the backup shutdown key).

### A false negative on the first check

The first `ssh-add -l` on the workstation answered `The agent has no identities`. That looked like a broken migration and was not one. `ssh` takes its agent from `IdentityAgent` in `~/.ssh/config`, which points at the Proton Pass socket; `ssh-add` ignores the config file and asks whichever agent `SSH_AUTH_SOCK` names, which was a different one. Pointing it at the right socket for that one command gave the real answer:

```bash
SSH_AUTH_SOCK=$HOME/.ssh/proton-pass-ssh-agent.sock ssh-add -l
```

Two ED25519 keys: the lab key and the GitHub key. It is the same lesson as an empty `grep`: before reading "nothing" as an answer, check that the tool was asking the right place.

### Where the backup key actually lives

The first access review counted the backup shutdown key on the hypervisor; this review did not find it in pve's `authorized_keys`, and that is correct. The hypervisor *starts* that connection, so what it needs is the private key file (`/root/.ssh/backup_shutdown`), which is still present. The side that must trust the key is the backup target, and its `/root/.ssh/authorized_keys` holds exactly that one forced-command entry, as [doc 05](./05-backups-proxmox-nfs.md) describes. The desktop user account has no `authorized_keys` at all, because nothing logs in to it.

### Result

| Host | Trusted keys | Verdict |
|---|---|---|
| pve | `root@pve` (RSA), lab key (ED25519) | Platform key plus the Proton Pass lab key |
| suricata, wazuh, pihole | Lab key (ED25519) | Proton Pass lab key only |
| Backup target (root) | `proxmox-backup-shutdown` (ED25519, forced command) | The documented automation exception |

Every lab key matched the fingerprint of the lab key held in Proton Pass. No 1Password-era key remained.

**The lock timeout is the real control.** Because unlocking the vault unlocks signing, SSH access to every lab host is only as tight as the Proton Pass auto-lock. It is 10 minutes, the default, and was kept after review: short enough that an unattended workstation soon stops offering the key, long enough that a working session is not interrupted by constant re-unlocking. The 1Password version of this question was left open; this time it has an answer.

### Verification

- [x] Proton Pass agent active: `ssh-add -l` against its socket lists two keys, the lab key and the GitHub key
- [x] `~/.ssh/config` points `IdentityAgent` at the Proton Pass socket; no 1Password reference left
- [x] Fingerprints on pve, suricata, wazuh and pihole match the Proton Pass lab key or a documented exception; no 1Password-era key left
- [x] Backup automation key: private half still on pve, public half trusted only by root on the backup target
- [x] GitHub key held in the Proton Pass agent and used for pushes from the workstation
- [x] Proton Pass auto-lock reviewed: 10 minutes (the default), kept deliberately
