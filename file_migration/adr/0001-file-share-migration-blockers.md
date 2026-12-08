# 0001 — File share migration blockers: registry and automation requirements

**Status:** Accepted (living document — append new blockers as they are found)
**Date opened:** 2026-09-02
**Scope:** Migration of Windows SMB file shares to Pure Storage FlashBlade
**Purpose:** Single consolidated record of every condition that blocks or degrades
a file share migration, with the detection logic and remediation for each, so
pre-migration automation can test for all of them up front instead of
discovering them one outage at a time.

---

## Context

File share migrations to FlashBlade keep failing for reasons that are
**invisible until the cutover is attempted**, and each failure has so far been
diagnosed from scratch as if it were a novel incident. Two independent classes
have now been confirmed in production:

1. **Client cannot authenticate to the destination at all** (SMB/NTLM level) —
   the share never mounts.
2. **Files copy but individual items fail** (filesystem-feature level) — e.g.
   NTFS Alternate Data Streams that FlashBlade cannot create.

Both were found reactively. Both are cheaply detectable in advance. This record
exists so that every blocker is captured once, with its signature and its test,
and folded into a **pre-migration readiness check** that runs before a migration
window rather than during it.

**Design intent:** every blocker below should end up as an automated,
non-destructive check that returns a PowerShell object per (source server,
target, blocker) with a pass/fail/warn verdict — feeding a go/no-go decision
before any data is moved.

---

## Blocker registry

### BLK-001 — Legacy-OU GPO pins client to NTLMv1; FlashBlade requires NTLMv2

**Status:** Confirmed empirically (2026-08-31)
**Severity:** Blocking — share cannot be mounted at all
**Class:** Authentication
**Cross-reference:** full investigation in root [`adr/0002-flashblade-smb-ntlmv1-legacy-ou.md`](../../adr/0002-flashblade-smb-ntlmv1-legacy-ou.md)

**Symptom (misleading):**

    net use \\wdc-pure-fb-01-data-vif01.ssnc-corp.cloud\<share>
    System error 53 has occurred.
    The network path was not found.

while `Test-NetConnection -Port 445` reports `TcpTestSucceeded: True`.

**Root cause:** Source server sits in the **legacy-server OU**, where GPO
"SSNC Domain Policy" sets `LmCompatibilityLevel = 1` (send LM/**NTLMv1**).
FlashBlade requires **NTLMv2** and refuses the logon at SMB2 SESSION_SETUP.
Servers in the new OU structure do not receive this GPO (default level 3) and
are unaffected.

**Two conditions must combine** — this is why it is intermittent across hosts:

1. **Kerberos unavailable** for the attempt, because the account is
   cross-domain (e.g. `admgmt\…`) **and/or the connection is made by IP**
   (a by-IP connection never attempts Kerberos — no SPN lookup).
2. **NTLM fallback pinned to NTLMv1** by the legacy-OU GPO → destination rejects.

If Kerberos succeeds, `LmCompatibilityLevel` is never consulted and the
migration works regardless of the GPO.

**Evidence signature (what to look for):**

| Observation | Meaning |
|---|---|
| TCP 445 open **and** `ping -f -l 1472` clean **and** fails by IP *and* by name | not network, not DNS, not MTU |
| `pktmon`: full TCP handshake → SMB2 NEGOTIATE ok → SESSION_SETUP round-trips → short (~77-byte) server response → **client** sends RST; TREE_CONNECT never reached | server *answered* with a logon rejection; application-layer refusal |
| ~1.5 s stall mid-exchange | Kerberos timing out before NTLM fallback |
| SMBClient/Security **Event ID 31003** "Configured LM Compatibility Level: 1 / Default: 3" | the misconfiguration (a warning, not the failure event) |
| `HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\LmCompatibilityLevel = 1` | confirmed value |
| RSOP winning GPO = "SSNC Domain Policy" | GPO-enforced, so local edits revert |

**Detection (automatable, non-destructive):**

```powershell
# configured vs default
(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' `
    -Name LmCompatibilityLevel -ErrorAction SilentlyContinue).LmCompatibilityLevel
# absent  => default 3 (OK)
# 0,1,2   => NTLMv1-capable => BLOCKER RISK if Kerberos unavailable
# GPO source: gpresult /h  -> "Network security: LAN Manager authentication level"
```

Also test, per target: whether a `cifs/<target-fqdn>` SPN exists, and whether
the migration account is same-domain. Both determine whether Kerberos can
succeed and therefore whether the level even matters.

**Remediation (preferred → least preferred):**

1. **Register the `cifs/<flashblade-vif-fqdn>` SPN and connect by hostname with
   a same-domain account.** Kerberos succeeds, NTLM fallback never happens, the
   legacy baseline stays intact. *(Storage/AD team)*
2. Scoped, security-filtered GPO setting level 3 for the specific server.
   *(AD/GPO team)*
3. Move the server to the modern OU — **only after** confirming it has no
   genuine NTLMv1 dependency. *(AD/GPO team)*
4. ❌ Local registry change — **proves the diagnosis but is not a fix**; GPO
   reverts it at the next refresh or reboot.

**Critical trade-off:** `LmCompatibilityLevel` is **machine-wide with no
per-destination override**. It cannot be raised for the FlashBlade alone, so if
the source server has any real LM/NTLMv1 dependency, only option 1 is safe.

**Migration impact:** likely a **class** issue, not a single host. If no `cifs`
SPN exists for a FlashBlade data VIP, **every** legacy-OU server migrating to it
falls back to NTLM and fails identically. Screen the whole source estate for
`LmCompatibilityLevel < 3` before scheduling waves.

---

### BLK-002 — NTFS Alternate Data Streams fail to copy to FlashBlade

**Status:** Confirmed; tooling already built
**Severity:** Partial — share mounts, individual files fail to copy
**Class:** Filesystem feature parity
**Existing tool:** [`Repair-AdsForMigration_v1.ps1`](../Repair-AdsForMigration_v1.ps1)

**Symptom:**

    Robocopy: Win32 ERROR 123 (0x7B) ERROR_INVALID_NAME
    Explorer: "The file name you specified is not valid or too long"

on files whose name, path, and content are all perfectly valid.

**Root cause:** Robocopy and Explorer copy a file's **named alternate data
streams** along with its primary `::$DATA` stream. FlashBlade (object-backed
SMB) cannot create named streams, so the copy fails — misreported as a *name*
error rather than a stream error.

**Common stream sources:** `Zone.Identifier` (Mark-of-the-Web on downloaded
files), antivirus scan-cache streams (e.g. Kaspersky
`<random>{4c8cc155-6c1e-11d1-…}`), `AFP_AfpInfo` / `com.apple.*` Mac/AFP
interop metadata. None are part of user content; removal is a metadata
operation on the primary file, and AV caches regenerate on next access.

**Detection:** run `Repair-AdsForMigration_v1.ps1` in its default **audit**
mode across the source tree (or feed it a Robocopy failure list via
`-InputFile`). It reports which streams exist and changes nothing.

**Remediation:** `-Remediate` to strip matching streams (honours `-WhatIf` /
`-Confirm`; the primary `::$DATA` stream is never touched).

**Migration impact:** does not block cutover, but silently produces an
**incomplete copy** if the Robocopy failure list is not reconciled. Must be
audited *before* the window and re-checked after, so ERROR 123 files are not
mistaken for a successful migration.

---

## Related pre-migration tooling already in this folder

| Tool | Role in migration readiness |
|---|---|
| [`Get-ShareFolderInventory_v1.ps1`](../Get-ShareFolderInventory_v1.ps1) | Discovery — shares + first-level folders per server (WS2008 R2-safe, WMI-based). Establishes migration scope. |
| [`Manage-ShareUsage_v4.ps1`](../Manage-ShareUsage_v4.ps1) | Identifies real owners/active users of a share (Collect → Summarize → Analyze) so cutover windows and sign-off targets are evidence-based. |
| [`Manage-ShareAudit_v2.ps1`](../Manage-ShareAudit_v2.ps1) | Share/permission audit. |
| [`Repair-AdsForMigration_v1.ps1`](../Repair-AdsForMigration_v1.ps1) | BLK-002 detection and remediation. |
| [`legacy/Manage-ShareLegacy.cmd`](../legacy/Manage-ShareLegacy.cmd) | Dependency-free collector for legacy hosts. |

**Gap:** nothing yet tests **destination reachability and authentication**
(BLK-001) before a wave. That is the highest-value automation to add next.

---

## Options considered (for turning this into automation)

1. **Ad-hoc diagnosis per failure (status quo).**
   Pro: no build cost. Con: every failure costs hours; findings are lost between
   incidents; two wrong turns were taken on BLK-001 alone (a firewall theory and
   a GPO-scope misread) because prior knowledge was not written down.
2. **Add checks piecemeal into each existing script.**
   Pro: incremental. Con: readiness verdict is scattered across tools with no
   single go/no-go; duplicated logic; hard to run as one gate.
3. **One pre-migration readiness collector that tests every registry blocker
   against (source server → target) and emits a per-blocker verdict.** ←
   recommended
   Pro: single gate before a wave; blockers become data, not tribal knowledge;
   new blockers are added in one place; naturally reports the *class* problem
   (e.g. "37 of 54 source servers are at `LmCompatibilityLevel` 1").
   Con: needs a defined blocker schema and ongoing curation of this registry.

## Decision

Adopt **option 3**. This document is the authoritative blocker registry; each
entry must carry a **signature**, an **automatable non-destructive detection**,
and a **remediation with its owning team**.

Build `Test-ShareMigrationReadiness_v1.ps1` in this folder, consuming this
registry and emitting one object per (SourceServer, Target, BlockerId) with
`Verdict` (Pass/Fail/Warn/Unknown), the observed value, the expected value, and
the remediation owner — CSV + appending log to `C:\temp\` per repository
standards, and a WS2008 R2-compatible variant since legacy hosts are exactly
the population most affected by BLK-001.

Initial checks to implement, in priority order:

1. **BLK-001** — `LmCompatibilityLevel` (configured vs default) + GPO source;
   `cifs/<target>` SPN presence; whether the migration account is same-domain;
   a real SMB session attempt by **hostname** (not IP) with NTSTATUS captured.
2. **BLK-002** — ADS audit across the source tree (reuse
   `Repair-AdsForMigration_v1.ps1` in audit mode).
3. Destination baseline — TCP 445, DNS→VIP resolution, and DF-MTU probe,
   recorded as **context rather than verdict** (see the caveat below).

**Explicit rule learned from BLK-001:** `Test-NetConnection` success MUST NOT be
treated as "destination reachable for SMB". It validates only the TCP handshake
and cannot distinguish a network block from an authentication rejection. Any
readiness check must attempt a **real SMB session** and record the resulting
status, not just probe the port.

---

## Open Questions & Assumptions

**Assumptions:**

- FlashBlade requires NTLMv2 and refuses NTLMv1. Inferred from the confirmed
  fix at level 3, not read from array-side configuration.
- FlashBlade cannot create NTFS named streams (BLK-002) is a platform property,
  not a per-array setting.
- Stripping `Zone.Identifier`, AV-cache, and AFP streams is safe and loses no
  user-visible content.
- The legacy-OU GPO applies uniformly to that OU; verified on one host only.

**Open questions:**

- **How many source servers are at `LmCompatibilityLevel < 3`?** Unknown, and
  it sizes the BLK-001 remediation effort across the whole migration programme.
- Do `cifs` SPNs exist for the FlashBlade data VIPs? If not, BLK-001 will hit
  every legacy-OU source server, and fixing the SPN once may clear the class.
- Do the affected legacy servers have a **genuine** LM/NTLMv1 dependency? This
  gates whether level 3 can be made permanent or whether the SPN route is
  mandatory.
- What other FlashBlade feature gaps will surface as blockers — long paths
  (>260 chars), unsupported characters, case-sensitivity collisions, sparse
  files, hard links, junctions/reparse points, NTFS compression/encryption
  (EFS), quotas, or ACL/SID-translation differences? **None are yet tested;
  each is a plausible BLK-003+.**
- Is SMB signing/encryption enforced on either side in a way that will reject
  legacy clients independently of NTLM level?

**Risks:**

- **Blockers found during a window cost far more than blockers found before
  one.** The registry is only useful if it is populated as issues are found —
  it decays into a stale document otherwise.
- BLK-001's temporary local fix **reverts at the next `gpupdate`**; a server
  that passed a readiness check after a manual registry edit will fail later.
  Readiness checks must report the **GPO-effective** value, not just the current
  registry value.
- BLK-002 produces a *silent* partial copy; without reconciling Robocopy
  failure lists, an incomplete migration can be signed off as complete.
- Level 1 permits LM/NTLMv1 and is materially weaker than the default; the
  exposure exists on every host under that GPO independent of migration.
