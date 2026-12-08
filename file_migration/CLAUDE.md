# File-Share Migration — Project Context

> Project context for Claude Code. This file records the tools, platforms, and
> constraints that already exist for file-share migration work, so future
> sessions don't re-discover them or propose building what we already have.
>
> **Scope:** migration of enterprise Windows file-share data onto Pure
> FlashBlade (and Resilio-mediated targets). Applies to this directory and
> the related tooling folders listed under "Tool inventory".
>
> **Decisions and blockers live in the ADR, not here:**
> [`adr/0003-file-share-migration-to-flashblade.md`](../adr/0003-file-share-migration-to-flashblade.md)
> — findings, blockers, workarounds, and open questions.
> [`adr/0002-flashblade-smb-ntlmv1-legacy-ou.md`](../adr/0002-flashblade-smb-ntlmv1-legacy-ou.md)
> — the FlashBlade SMB authentication root cause.
> [`Robocopy/IDEAS.md`](../Robocopy/IDEAS.md) — running idea/issue board.

---

## Migration goal

Move file-share data off Windows file servers onto Pure FlashBlade SMB shares,
with a validated, auditable, repeatable process. Two workload classes so far:

1. **Business/team shares** — e.g. `E:\Data2\USIRKS` → `TABusTechShare`.
2. **Home directories** — e.g. `D:\Homedirs\<user>\…` (tracked as `SCTASK2162148`).

Current destination: `\\wdc-pure-fb-01-data-vif01.ssnc-corp.cloud\TABusTechShare`
(10.221.96.198).

---

## The migration workflow is multi-team, and permissions come BEFORE data

This is the single most important process fact. The Windows team does not own
the whole migration — there are three external handoff gates, and **destination
permissions are rebuilt and business-validated before any bulk data copy runs.**

| # | Stage | Owner | Notes |
|---|---|---|---|
| 1 | Migration request received for a file server | Requester | The trigger for everything below. |
| 2 | Discovery — shares, folders, sizes, usage | **Windows team** | |
| 3 | **Permission collection** — `CollectNTFSPerms` → SQLite | **Windows team** | Uploaded to CLAWS for review. |
| 4 | **Destination share creation** | **Storage team** | ⛔ **Hard dependency** — the folder structure cannot be created until the share exists. |
| 5 | Folder-structure creation on destination | **Windows team** | **Only for folders carrying EXPLICIT (non-inherited) permissions** — see below. |
| 6 | **Permission review + standardised group creation + ACL application** | **UAM team** | Reviews the collected NTFS permissions **via the CLAWS portal**, creates **new standardised groups**, and applies permissions to the pre-staged folders. |
| 7 | **Permission validation on the new share** | **Business team** | ⛔ **Gate** — data copy does not start until this passes. |
| 8 | Data copy / seed (Robocopy or Resilio) | **Windows team** | Staged only *after* successful business validation. |
| 9 | Validation, cutover, final sync | **Windows team** | |

### Why only explicitly-permissioned folders are pre-created

Folders whose ACLs are purely **inherited** need no permission decision — they
will be created naturally by the data copy and will inherit correctly from their
parent. Only folders with **explicit (non-inherited) ACEs** represent a real
access decision that UAM must review and re-implement.

This is precisely what `CollectNTFSPerms --ExplicitOnly` exists to produce, and
it keeps the pre-stage tree small: a deep tree of hundreds of thousands of
folders typically has explicit ACEs on only a small fraction.

### Consequence: ACLs are deliberately NOT migrated

**This resolves ADR 0003 CHAL-1.** The current `/COPY:DAT` (no `S`, `O`, `U`) is
**correct by design**, not an oversight:

- Source ACLs are **evidence for UAM's review**, not something to replay onto
  the destination.
- Destination permissions are **rebuilt from new standardised groups**, so
  copying source security descriptors would actively fight the target model and
  reintroduce the legacy group sprawl the rebuild is meant to eliminate.
- Ownership/audit entries (`O`/`U`) are likewise re-established on the
  destination, not carried over.

Do **not** "fix" the Robocopy flags to `/COPY:DATSOU`. Copying ACLs would
overwrite what UAM built and what the business signed off.

---

## Target environment

- ~50,000 Windows Server VMs globally; 180+ AD domains across multiple forests.
- Source file servers span **Windows Server 2008 R2 → 2022**. 2008 R2 has no
  `Get-SmbShare` and (natively) no PowerShell that can read alternate data
  streams — this constrains every tool choice below.
- Destination is **object-backed SMB (FlashBlade)**, not NTFS. It does not
  behave like a Windows file server on the wire (authentication) or on disk
  (no NTFS named streams). Most migration problems trace back to this.
- Related infrastructure: DFS namespaces, Resilio Sync/Connect on file servers,
  Salt for orchestration, NetApp Global File Cache (EOL Dec 2026 — being
  replaced; see [`Caching/GFC-Replacement-Decision-Brief.md`](../Caching/GFC-Replacement-Decision-Brief.md)).

---

## Data movement engines

Two engines are in use. They are **not interchangeable**. Both carry real
migration data — the choice is driven by distance, network constraint, and
whether the cutover date is known.

### Engine selection criteria

| Use **Resilio** when | Use **Robocopy** when |
|---|---|
| Transferring to a **remote location / cross-region** | Copying **within a region** |
| The link is **WAN / bandwidth-constrained** | There is **no network constraint** |
| Also serving **Prod/DR replication** for the data | One-shot migration only |
| **Bulk** data transfer over distance | **Smaller** file shares |
| Cutover date is known and near | **Cutover ETA is unknown** — avoids holding a Resilio license open indefinitely |

Resilio is the widely-used engine for Prod/DR replication and bulk WAN transfer,
and does the better job moving data to a remote site for migration. Robocopy is
the pragmatic choice for smaller, in-region shares and for migrations whose
cutover date is undecided, because it consumes no license while it waits.

**Design consequence:** engine choice must be recorded per share, and pre-flight
must run the checks that matter for *that* engine (ADS for Robocopy→FlashBlade,
pre-1970 timestamps for Resilio).

### Robocopy

- **Role:** one-shot / repeatable mirror for bulk migration. The default engine.
- **Current flags:** `/MIR /COPY:DAT /DCOPY:T /ZB /MT:16 /R:1 /W:1 /NDL /NFL /NP`
- **ACLs are NOT copied** (`/COPY:DAT`, not `DATSOU`). Unratified — see ADR 0003
  CHAL-1.
- **Known constraints:**
  - Copies alternate data streams by default, with **no switch to suppress it**.
    This is what breaks FlashBlade copies (`ERROR 123`). Streams must be removed
    at the source or in staging.
  - `/MIR` **deletes at the destination** to match the source. There is no
    `-WhatIf` in the current wrapper script.
  - `/NDL /NFL` means successful files are not logged — logs support failure
    triage, not completeness proof.

### Resilio (Connect / Sync)

- **Role:** agent-based sync engine. **Primary engine for cross-region / WAN
  migration and for Prod/DR replication.** See the selection table above.
- **Management:** Resilio Management Console REST API (`/api/v2/...`),
  token-authenticated.
- **Licensing is a real constraint:** a job holds a license while it exists, so
  Resilio is avoided for migrations with an unknown cutover ETA.
- **Known constraints:**
  - **Rejects files with `LastWriteTime` before 1970-01-01.** Repair helper
    exists (`Powershell/Functions/Repair-InvalidFileTime.ps1`). Robocopy does
    not care about this.
  - Evaluated as a **NetApp GFC (global file caching) replacement** and rejected
    on performance for *that* use case (stub creation 60–90 s, save 30–50 s;
    scales poorly with file count). That verdict is about global file caching
    only — it does **not** apply to Resilio's use as a migration/replication
    engine, where it is the preferred WAN tool. Do not conflate the two.
  - Agent services (`connectsvc*`) need a watchdog; one exists as a scheduled
    task (`Validate-ResilioServices.ps1`).

---

## Tool inventory

Everything below already exists. Check here before proposing to build.

### Discovery — what shares and folders exist

| Tool | Location | Notes |
|---|---|---|
| `Get-ShareFolderInventory_v1.ps1` | `file_migration/` | Shares + first-level folders per server. WMI `Win32_Share`, PS 2.0-safe. Multi-server: `ServerName` column, no server name in file name. |
| `Export-SMBShares.ps1` | `NTFS Permission/` | Share inventory via `Get-SmbShare`. Server 2012+. |
| `Export-SMBShareSizes.ps1` | `NTFS Permission/` | Share sizes. |
| `Windows_2k3_ShareReport.vbs` | `NTFS Permission/` | VBScript share report for Server 2003. |
| `Manage-Shares_v2.ps1` | `file_migration/` | Share inventory and management (permissions, sizes, activity, enable/disable). |

### Usage evidence — what is actually being used

| Tool | Location | Notes |
|---|---|---|
| `Manage-ShareUsage_v2/v3/v4.ps1` | `file_migration/` | Open-file snapshot collection → Summarize → Analyze. v4 is current. |
| `Manage-ShareAudit_v2.ps1` | `file_migration/` | Security-log auditing. **Authoritative, file-level** access evidence. Enable / Report / Disable. |
| `Manage-ShareLegacy.cmd` | `file_migration/legacy/` | Batch, **no PowerShell required** — Server 2003/2008/2008 R2. Uses only `openfiles.exe`, `wmic`, `dir`. Emits the `openfiles` schema, which `Manage-ShareUsage_v2 -Action Analyze` detects and consumes. |

### Permissions — the ACL baseline

| Tool | Location | Notes |
|---|---|---|
| **`CollectNTFSPerms.exe`** (v1.8.0, C++) | `CollectNTFSPerms/` | **The authoritative permission collector.** Walks folder trees, captures DACLs/ACEs into a **SQLite database**. Multi-threaded; local or UNC; `--allfixeddisks`; `--ExplicitOnly` to skip inherited ACEs; `--RemoteComputer <name>` to stamp provenance; `--testaccess` for pre-scan ACCESS_DENIED discovery. Also collects disk/volume/partition and SMB share permissions (admin required). Runs on 2008 R2+. Ships with `sqlite3.dll` and `TestNTFSPath.exe`. **Operational practice: run per file server as each migration request arrives** — inventories are request-driven, not a standing fleet-wide dataset. |
| `mutliple_share_CollectNTFSv1.ps1` | `CLAWS/NTFSPermission_Manoj/` | Batch driver — feeds a CSV of paths to `CollectNTFSPerms.exe`, one `.db` per path. |
| `Multiple_Share_Permission_Collection_v2.ps1` | `CLAWS/NTFSPermission_Manoj/` | v2 — auto-discovers shares via WMI (no CSV needed), `-Server` for remote. |
| `Check_NTFS_Recurse_Explicit_with_Inheritance.ps1` | `NTFS Permission/` | Lightweight PowerShell alternative: recursive explicit-ACE export to CSV, excludes built-in identities. Use for spot checks, not fleet scale. |
| `Export-SharePermissions.ps1` | `NTFS Permission/` | **Share-level** ACLs (`Get-SmbShareAccess`) — distinct from NTFS ACLs. Both layers matter for a migration. |

### Remediation — fixing what blocks the copy

| Tool | Location | Notes |
|---|---|---|
| `Repair-AdsForMigration_v1.ps1` | `file_migration/` | Detects/removes NTFS alternate data streams that FlashBlade rejects. Audit-only by default; `-Remediate` strips; `-WhatIf`/`-Confirm`; CSV evidence + run log to `C:\temp`. Parallel on PS7, sequential fallback on 5.1. **The fix for `ERROR 123`.** |
| `Repair-InvalidFileTime.ps1` | `Powershell/Functions/` | Fixes pre-1970 `LastWriteTime` that **Resilio** rejects. |

### Copy execution

| Tool | Location | Notes |
|---|---|---|
| `Copy_Only_Listed_Folders_2k8_comp.bat` | `Robocopy/` | Pre-creates top-level destination folder structure from `folderlist.txt`. Batch for 2008 R2 reach. Hand-edited config block. |
| `Data_Copy_Listed_folders_2k8_comp_Mirror_without_ACL.ps1` | `Robocopy/` | The mirror runner. Per-folder Robocopy with per-folder log. 8 lines, no parameters, no dry run. |
| `Migration_Script.ps1` | `CLAWS/Migration_Script/` | **Generated** (not hand-written) — CLAWS emits it from a permission inventory. Pre-creates the full folder tree and sets owner. Carries provenance header (computer, scan path, inventory ID, timestamp). Proof that generating migration scripts from collected data already works. |

### Platform / API helpers

| Tool | Location | Notes |
|---|---|---|
| `Resilio-API.psm1` | `Powershell/Modules/Resilio-API/` | Management Console API wrappers: `Get-Job`, `Get-Agent`, `Get-AgentProfile`, `Get-FileLocks`, `Get-FileErrors`, `Get-License`, `Get-Info`. **Work in progress.** ⚠️ Contains a **hardcoded API token and hardcoded console IP** — must be parameterized before any further use. |
| `Get-AgentErrors.ps1` | `Powershell/Modules/Resilio-API/` | Agent error retrieval. |
| `Validate-ResilioServices.ps1` | `Powershell/Scripts/Resilio/` | Watchdog: ensures `connectsvc*` services run; self-registers an hourly scheduled task; logs to a `ServiceMonitor` event log. |

### Adjacent / supporting

| Tool | Location | Notes |
|---|---|---|
| **CLAWS** | `CLAWS/` | C# ASP.NET Core ingest + analysis platform for CollectNTFSPerms and AD inventory data. MSSQL schema in `CLAWS/database/MSSQL/`. **This is the portal the UAM team uses to review collected permissions and design the new standardised groups** — so permission data must land here, not just in a local `.db`. |
| MFT tooling | `MFT/` | Direct MFT parsing — fast full-volume file enumeration. Relevant to file-count/size validation at scale. |
| `Get-ServerPatchStatus_v1` | `Windows_Server_Troubleshooting/` | Unrelated to migration; noted so it isn't confused with migration tooling. |

---

## Standards that apply to migration tooling

Beyond the repo-wide `CLAUDE.md`:

- **Versioning:** never edit a released script — add `_vN+1`. Current live
  versions: `Manage-ShareUsage_v4`, `Manage-ShareAudit_v2`, `Manage-Shares_v2`,
  `Get-ShareFolderInventory_v1`, `Repair-AdsForMigration_v1`.
- **2008 R2 reach:** provide a compatible variant where reasonably possible.
  This is why the pre-stage is batch and discovery uses WMI.
- **Output:** `C:\temp\` default; timestamped; `yyyy-MM-dd HH:mm:ss`.
- **Server-name attribution:** single-server scope → name in the *file name*;
  multi-server scope → `ServerName` *column*. Never both.
- **Logging:** one persistent appending log per tool (not one per run).
- **Destructive operations** (`/MIR`, ADS removal, ACL writes) must support
  `-WhatIf` and produce evidence before acting.

---

## Hard-won facts (do not re-derive)

1. **`ERROR 123` on copy to FlashBlade = alternate data streams**, not
   filenames or path length. Rename, extension change, and shorter destination
   paths all fail to help; the same file copies fine to NTFS. Robocopy cannot
   be told to skip streams. See ADR 0003 F-1.
2. **`System error 53` mounting FlashBlade = NTLMv1**, not network. A
   legacy-OU GPO pins `LmCompatibilityLevel = 1`; FlashBlade requires NTLMv2.
   Connections **by IP never attempt Kerberos**, so they always fall back to
   NTLM. See ADR 0002.
3. **`Test-NetConnection -Port 445` proves nothing about SMB.** It validates the
   TCP handshake only — it cannot distinguish a network block from an auth
   rejection.
4. **`net view` failing against FlashBlade is not diagnostic** (legacy share
   enumeration, unsupported by the target).
5. **Resilio rejects pre-1970 timestamps.** Robocopy does not care.
6. **Two permission layers exist** — share-level ACLs and NTFS ACLs. A
   migration must account for both; they are collected by different tools.

---

## Known gaps (as of 2026-09-02)

Recorded so they aren't rediscovered as surprises. Detail in ADR 0003.

- **No validation stage** — no source/destination parity proof.
- **No cutover / final-sync procedure** — including open files and locks.
- **Folder lists are hand-maintained**, and the pre-stage and mirror scripts do
  not share one. The pre-stage also does not yet filter to explicitly-
  permissioned folders, which is what the multi-team workflow requires.
- **No dry run** on the mirror, which uses `/MIR`.
- **No tracking of the multi-team handoff state** — nothing records whether a
  share is waiting on Storage (share creation), UAM (permissions), or Business
  (validation). This is where elapsed time actually goes.
- `Resilio-API.psm1` has a hardcoded token/IP and is incomplete.

**Closed:** ACL migration (ADR 0003 CHAL-1) — resolved by the multi-team
workflow above. Permissions are rebuilt on the destination by UAM from new
standardised groups; `/COPY:DAT` is correct.
