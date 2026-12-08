# 0003 — File-share migration from Windows file servers to Pure FlashBlade

**Status:** Accepted (migration in progress; ACL scope and validation/cutover steps outstanding)
**Date:** 2026-09-02
**Period covered:** 2026-05-15 → 2026-09-02
**Sources:** Windows file servers (e.g. `E:\Data2\USIRKS`, `D:\Homedirs`)
**Target:** `\\wdc-pure-fb-01-data-vif01.ssnc-corp.cloud\TABusTechShare` (10.221.96.198) — Pure FlashBlade SMB
**Related records:** [0002 — FlashBlade SMB / NTLMv1 legacy OU](./0002-flashblade-smb-ntlmv1-legacy-ou.md)
**Related material:** [`Robocopy/IDEAS.md`](../Robocopy/IDEAS.md) (idea board),
[`Caching/GFC-Replacement-Decision-Brief.md`](../Caching/GFC-Replacement-Decision-Brief.md) (adjacent caching decision)

---

## Context

Enterprise file-share data is being migrated off Windows file servers onto Pure
FlashBlade SMB shares. Two workload classes are in scope so far:

1. **Business/team shares** — e.g. `E:\Data2\USIRKS` → `TABusTechShare`,
   driven from a hand-maintained folder list.
2. **Home directories** — e.g. `D:\Homedirs\<user>\…`, tracked under
   `SCTASK2162148`.

The migration mechanism is Robocopy mirror, per-folder, with per-folder logs.
The work is deliberately incremental: pre-stage the top-level folder structure,
mirror data, review logs, then validate and cut over.

FlashBlade is an **object-backed SMB target**, not NTFS. That single fact is the
origin of most problems encountered — it does not behave like a Windows file
server on the wire (authentication) or on disk (named streams).

---

## Current process (as-is)

| Step | Action | Tool / Script | Automated? |
|---|---|---|---|
| 0 | Discover shares and first-level folders per server | `file_migration/Get-ShareFolderInventory_v1.ps1` | Yes |
| 0b | Establish which shares/folders are actually in use | `file_migration/Manage-ShareUsage_v*.ps1`, `Manage-ShareAudit_v2.ps1`, `legacy/Manage-ShareLegacy.cmd` | Yes |
| 1 | Collect source folder list into a text file | `FolderList.txt` / `folderlist.txt` | **Manual** |
| 2 | Pre-create top-level folder structure on destination | `Robocopy/Copy_Only_Listed_Folders_2k8_comp.bat` | Partial |
| 3 | Mirror data (source → destination) | `Robocopy/Data_Copy_Listed_folders_2k8_comp_Mirror_without_ACL.ps1` | Yes |
| 3b | Pre-flight / repair ADS blockers | `file_migration/Repair-AdsForMigration_v1.ps1` | Yes |
| 4 | Review per-folder Robocopy logs | `C:\temp\manoj\Robocopy_logs\` | **Manual** |
| 5 | Validate counts / integrity | — | **Not built** |
| 6 | Cutover / final sync | — | **Not built** |
| 7 | Report results to stakeholders | — | **Not built** |

Current Robocopy flags:

```
/MIR /COPY:DAT /DCOPY:T /ZB /MT:16 /R:1 /W:1 /NDL /NFL /NP /LOG:<per-folder log>
```

**ACLs are not copied** (`/COPY:DAT`, not `/COPY:DATSOU`) — by design in the
current script, but not yet a ratified decision. See CHAL-1 below.

The pre-stage tool is written in batch specifically for Windows Server 2008 R2
compatibility (no PowerShell dependency). Discovery tooling is likewise written
to WMI / PowerShell 2.0 constraints rather than `Get-SmbShare`, because source
servers include 2008 R2.

---

## Findings

### F-1 — ERROR 123 on copy is Alternate Data Streams, not filenames or paths

**Confirmed (2026-08-13, home-directory migration, `SCTASK2162148`).**

Symptom: Robocopy reported `Win32 ERROR 123 (0x7B) ERROR_INVALID_NAME`; Explorer
reported *"The file name you specified is not valid or too long."* Failures were
**not** limited to one file type — `.tif`, `.jpg`, `.gif`, `.bmp`, `.htm`, `.cmd`
all failed, while other files of the same types copied fine.

The test matrix eliminated every filename/path explanation:

| Test | Result | Eliminates |
|---|---|---|
| Rename the file | still fails | the name |
| Change `.tif` → `.txt` | still fails | the extension |
| Copy source → `C:\` | **works** | primary file data; NTFS is fine |
| Copy renamed file `C:\` → Pure | fails | the path — something travels *with the file* |
| Different folder on same Pure target | still fails | destination path |
| Map Pure share to a shorter drive letter | still fails | path length |
| Other files of the same type | work | the file type |

What survives rename, survives an extension change, survives a copy to NTFS, and
is rejected *only* by the FlashBlade is an **NTFS Alternate Data Stream**.
Robocopy copies alternate streams by default and has no switch to suppress them;
Explorer does the same. The FlashBlade SMB target does not implement NTFS named
streams, so the `filename:streamname:$DATA` write is what is "invalid" — not the
file's own name.

Corroborating evidence: the failing population was concentrated in
`\home\kr\Personal\` — internet-sourced images and downloads, exactly the files
Windows stamps with a `Zone.Identifier` (Mark-of-the-Web) stream.

Known stream sources seen or expected:

- `Zone.Identifier` — Mark-of-the-Web on downloaded files (most common).
- `<random> + {4c8cc155-6c1e-11d1-…}` — antivirus scan cache (e.g. Kaspersky);
  regenerates automatically on next access.
- `AFP_AfpInfo` / `com.apple.*` — Mac/AFP interop metadata.

None are part of user file content, so removal is a metadata operation on the
primary file.

### F-2 — "System error 53" mounting the FlashBlade is NTLMv1, not network

**Confirmed empirically (2026-08-31 packet capture).** Fully documented in
[ADR 0002](./0002-flashblade-smb-ntlmv1-legacy-ou.md); summarized here because it
directly blocks migration from source servers in the legacy-server OU.

A legacy-OU GPO pins `LmCompatibilityLevel = 1` (NTLMv1). The FlashBlade requires
NTLMv2 and refuses the logon at SMB2 `SESSION_SETUP`. Two conditions had to
combine: Kerberos was unavailable (cross-domain account, and **connections by IP
never attempt Kerberos**), so the connection fell back to NTLM — which was pinned
to v1.

Migration-relevant consequence: **any source file server sitting in the legacy OU
will fail to reach the FlashBlade**, and the failure presents as a network error.
This is a class of issue, not a one-host problem.

### F-3 — `Test-NetConnection` cannot validate an SMB target

Port 445 open with the share unreachable sent the 0002 investigation down a
firewall path for a full cycle. `Test-NetConnection` validates the TCP handshake
only; it says nothing about SMB NEGOTIATE, SESSION_SETUP, or authorization.

### F-4 — `net view` failure is not diagnostic against FlashBlade

`net view` relies on legacy share enumeration that modern SMB targets often do not
answer. It can fail while file access works. It was a red herring in 0002.

### F-5 — Discovery must precede copy, and must tolerate 2008 R2

Source estate includes Windows Server 2008 R2, which has no `Get-SmbShare` and
(natively) no PowerShell able to read alternate streams. Discovery
(`Get-ShareFolderInventory_v1.ps1`) therefore uses WMI `Win32_Share` and
`New-Object PSObject`, and the legacy usage collector
(`legacy/Manage-ShareLegacy.cmd`) is batch using only `openfiles.exe`, `wmic`,
and `dir` — the one form guaranteed to run on every target.

### F-6 — Usage data exists to scope the migration

Three collectors produce share-usage evidence (open-file snapshots, and
Security-log auditing for authoritative file-level access). This is the input for
deciding what actually needs to move, versus what can be archived or left behind.
It is not yet formally wired into the migration plan.

---

## Blockers encountered, and the workarounds applied

| # | Blocker | Symptom | Status | Workaround / fix |
|---|---|---|---|---|
| B-1 | **Alternate Data Streams rejected by FlashBlade** | `ERROR 123` per file; Explorer "name not valid or too long" | **Resolved (tooling built)** | Strip non-`:$DATA` streams before copy. `Repair-AdsForMigration_v1.ps1` audits by default, `-Remediate` strips, `-WhatIf`/`-Confirm` honored, CSV evidence to `C:\temp`. Preferred pattern: Robocopy source → NTFS staging, remediate the **staging copy**, then Robocopy staging → Pure, leaving production source pristine until sign-off. |
| B-2 | **NTLMv1 GPO blocks SMB to FlashBlade** | `System error 53 — network path was not found` | **Root cause confirmed; permanent fix outstanding** | Temporary: set `LmCompatibilityLevel = 3` on the source server (proved the diagnosis; **GPO will revert it**). Permanent: register the `cifs/wdc-pure-fb-01-data-vif01.ssnc-corp.cloud` SPN and connect **by hostname with a same-domain account** so Kerberos succeeds and the level-1 setting never applies. See 0002 for options 2/3 fallbacks. |
| B-3 | **Manual folder list** | `FolderList.txt` hand-maintained; drift between pre-stage and copy | **Open** | `Get-ShareFolderInventory_v1.ps1` now generates the inventory; the list is still hand-cut from it. IDEA-001 proposes a config-driven single tool. |
| B-4 | **No validation step** | Copy "completed" is judged by reading logs by eye | **Open** | None yet. Post-copy count/size reconciliation is unbuilt (workflow step 5). |
| B-5 | **No cutover / final-sync procedure** | — | **Open** | None yet (workflow step 6). |
| B-6 | **ACLs not migrating** | `/COPY:DAT` omits security descriptors and ownership | **Open decision** | Deliberate in the current script. Not yet ratified — see CHAL-1. |
| B-7 | **Batch pre-stage is fragile** | 32-bit `SET /A`, manual string-length arithmetic to strip the source prefix, locale-sensitive `dir` parsing in the legacy collector | **Accepted for now** | Retained for 2008 R2 reach. File/folder **counts** are exact; byte totals may not strip thousands separators outside en-US. |
| B-8 | **Long paths (>260 chars)** | Provider calls fail on deep home-directory trees | **Partially handled** | `Repair-AdsForMigration_v1.ps1` reports them as errors rather than skipping silently. Requires `LongPathsEnabled` (Server 2016+) or PowerShell 7 to actually process. |
| B-9 | **Directory-level alternate streams** | Not inspected | **Known gap** | Only *file* streams are handled today. Not yet observed as a failure. |

### CHAL-1 — ACL / permissions handling (open challenge)

The mirror intentionally excludes ACLs. A decision is required on whether NTFS
permissions and ownership must be preserved, and how they reconcile with the
FlashBlade's permission model.

- **Impact:** access breakage or over-permissioning after cutover.
- **Options:** migrate with `/COPY:DATSOU`; or re-apply permissions post-copy from
  a defined model; or declare ACL migration out of scope and rebuild access.
- **Status:** Under discussion. Note the repo already holds
  `CollectNTFSPerms/` and `NTFS Permission/` tooling that could supply the
  pre-migration permission baseline.

---

## Options considered

### Where to strip Alternate Data Streams

| # | Option | Pros | Cons |
|---|---|---|---|
| 1 | **Strip on an NTFS staging copy**, then copy staging → Pure | Production source untouched until sign-off; fully reversible; auditable | Needs staging capacity and a second copy pass (time, IO) |
| 2 | Strip in place on the source, then copy | One pass; no staging storage | Modifies production data before sign-off. Safe in content terms (streams are non-content metadata) but requires a change window and data-owner agreement |
| 3 | Blind recursive `Unblock-File` across the tree | Trivial to run | **No audit trail**; only removes `Zone.Identifier`, missing AV/AFP streams; does not scale defensibly |
| 4 | Do nothing; accept per-file failures | No work | Silent data loss at scale — unacceptable |

**Chosen: option 1 as the default pattern, option 2 permitted where the change
window and data owner allow.** Option 3 explicitly rejected for lack of evidence.

### How to fix FlashBlade authentication

Carried from [0002](./0002-flashblade-smb-ntlmv1-legacy-ou.md): register the
`cifs` SPN and use hostname + same-domain account (preferred); scoped GPO setting
level 3 (fallback); move the server to the modern OU (only after ruling out an
NTLMv1 dependency); local registry change (**not a fix** — GPO reverts it).

### How to drive the migration

| # | Option | Pros | Cons |
|---|---|---|---|
| 1 | Keep the current two-script pattern (`.bat` pre-stage + `.ps1` mirror) | Works today; 2008 R2 compatible | Hand-edited per migration; no dry run; no validation; drift between the two scripts' notion of "the folder list" |
| 2 | **Single parameterized PowerShell tool driven by a config file, with `-WhatIf`** (IDEA-001) | Fewer manual edits; consistent logging; safer reruns; one source of truth for the folder list | Medium effort; must preserve current Robocopy flag behavior exactly |

**Chosen: option 2 as the target state**, option 1 remains in use until it exists.

---

## Decision

1. **Treat ADS stripping as a mandatory pre-flight stage** of every FlashBlade
   migration, not an incident response. Audit first (evidence CSV), remediate
   explicitly, prefer the staging-copy pattern.
2. **Treat FlashBlade authentication as a per-source-server prerequisite.**
   Before scheduling a source server, confirm it can mount the target *by
   hostname with a same-domain account*. Do not accept `Test-NetConnection` as
   proof. Legacy-OU servers must be remediated per 0002 first.
3. **Keep ACL exclusion (`/COPY:DAT`) as the current behavior but flag it as an
   unratified decision.** No further shares migrate to production cutover until
   CHAL-1 is closed.
4. **Retain 2008 R2-compatible variants** for discovery and pre-stage while the
   source estate includes 2008 R2.
5. **Build the missing validation, cutover, and reporting stages** (workflow steps
   5–7) before declaring any share migrated. Log review by eye is not validation.
6. **Consolidate to a single config-driven migration tool** (IDEA-001) rather
   than continuing to hand-edit the pre-stage batch file and mirror script.

Ownership: storage/AD team for the SPN and trust work (B-2); Windows engineering
for the migration tooling, ADS pre-flight, and validation stages.

---

## Reported issues and problems encountered

- **Wrong turn — filename/path theory for ERROR 123.** The error text
  ("file name is not valid or too long") points directly at the name, and a full
  cycle of tests was spent on rename, extension change, destination folder, and
  drive-letter shortening. All were dead ends. *Lesson:* when a copy fails per
  *file* rather than per *path*, and the same file copies fine to NTFS, suspect
  what travels with the file (streams), not what the file is called.
- **Wrong turn — firewall/SYN-proxy theory for error 53.** Port open + share
  unreachable read as a stateful firewall dropping SMB payload. The packet
  capture disproved it: NEGOTIATE and SESSION_SETUP completed both directions.
- **Wrong turn — assuming a GPO named "SSNC Domain Policy" was domain-wide.**
  The conclusion was briefly retracted on that reasoning; the GPO is scoped to the
  legacy-server OU. *Lesson:* a GPO's display name does not indicate its scope.
- **`net view` error 53 was a red herring** (legacy share enumeration,
  unsupported by the target).
- **`pktmon start --capture -c <ip>` is invalid** — `-c` selects components;
  address/port filtering requires `pktmon filter add <name> -i <ip> -p <port>`
  *before* `pktmon start`.
- **Event 31003 is a configuration warning, not the logon-failure event**, and the
  entries retrieved predated the test. Corroborating, not proof.
- Robocopy has **no switch to suppress alternate-stream copying** — the streams
  must be removed at the source (or staging), not worked around at the copy.
- Per-folder Robocopy logs use `/NDL /NFL`, so successful files are not listed.
  Good for log size, but it means the logs support failure triage, not
  file-level completeness proof — reinforcing the need for a real validation step.

---

## Open Questions & Assumptions

**Assumptions (material to the decisions):**

- FlashBlade does not implement NTFS named streams. Inferred from the ERROR 123
  signature and the test matrix; not read from array-side documentation or config.
- Alternate streams in this data carry no business meaning, so removal is safe.
  Believed true for `Zone.Identifier`, AV scan caches, and AFP metadata.
  **Not confirmed with data owners.** Some DMS/scanner products do store real
  metadata in ADS.
- FlashBlade requires NTLMv2. Inferred from the SESSION_SETUP rejection plus the
  confirmed fix at `LmCompatibilityLevel = 3`.
- `/COPY:DAT` (no ACLs) is acceptable for the shares migrated so far. This is an
  assumption of convenience, not a ratified requirement.

**Open questions:**

- **Must ACLs and ownership migrate?** (CHAL-1.) The single largest open item —
  it changes the Robocopy flags, the validation criteria, and the cutover plan.
- **Is a `cifs` SPN registered for the FlashBlade data VIP?** If not, *all*
  clients fall back to NTLM against it, and every legacy-OU source server will
  fail identically.
- How many source servers are in the legacy OU, and do any have a genuine
  NTLMv1 dependency that blocks raising `LmCompatibilityLevel`?
- What is the authoritative definition of "migrated"? Until validation exists,
  completion is a judgement call on log review.
- Are there directory-level alternate streams in the source estate, and do they
  fail the same way? Untested.
- What is the total data volume and file count in scope? Relevant both to
  scheduling and to the FlashBlade/Peer GFS storage-tier question raised in the
  [GFC replacement brief](../Caching/GFC-Replacement-Decision-Brief.md)
  (quote assumes 51–100 TB).
- How do home-directory migrations handle users who are active during the copy
  (open files, locks)? No final-sync procedure exists yet.

**Risks:**

- **The `LmCompatibilityLevel = 3` workaround will silently revert** at the next
  `gpupdate` or reboot, re-breaking a source server mid-migration. Highest-
  probability follow-on incident.
- **Stripping ADS on production source data before sign-off** is irreversible in
  practice. If any stream turns out to be meaningful, there is no restore path
  short of backup.
- **No validation stage** means a partially-failed mirror can be signed off as
  complete. `/MIR` plus a later rerun will re-copy, but nothing currently proves
  parity before decommissioning a source.
- **`/MIR` deletes at the destination** to match the source. Pointed at the wrong
  destination folder — easy with a hand-edited folder list — it destroys data on
  the target share. There is no `-WhatIf` in the current mirror script.
- Legacy-OU authentication failure is a **class** of issue; discovering it
  server-by-server during scheduled windows will cause repeated slippage.
- 2008 R2 source servers constrain tooling choices and cannot use parallel
  remediation (`-ThrottleLimit > 1` needs PowerShell 7); large trees on those
  hosts will be slow.
