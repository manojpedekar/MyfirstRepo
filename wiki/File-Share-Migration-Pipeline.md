# File-Share Migration Pipeline — Proposal for Comment

**Status:** 💬 Proposed — open for team comment
**Author:** Manoj Pedekar · **Date:** 2026-09-02
**Full detail:** [`adr/0003-file-share-migration-to-flashblade.md`](../adr/0003-file-share-migration-to-flashblade.md) · [`file_migration/CLAUDE.md`](../file_migration/CLAUDE.md) · [`Robocopy/IDEAS.md`](../Robocopy/IDEAS.md)

> **Please add comments inline** using `> 💬 <Your Name> (yyyy-MM-dd): <comment>`
> under any section, or add your own idea to the **Other Ideas** section at the bottom.

---

## The problem in one paragraph

We migrate file shares onto Pure FlashBlade using Robocopy and Resilio. It works, but
every migration is hand-driven: folder lists are typed by hand, blockers are discovered
*after* a copy fails, "migrated" is judged by eyeballing logs, and nobody can answer
"where is share X right now?" without asking three teams. We already own good tools —
they just aren't wired together.

---

## What we already have

| Area | Tool | Note |
|---|---|---|
| Discovery | `Get-ShareFolderInventory_v1.ps1` | Shares + first-level folders, 2008 R2-safe |
| Usage evidence | `Manage-ShareUsage_v4`, `Manage-ShareAudit_v2` | Who actually uses what |
| **Permissions** | **`CollectNTFSPerms.exe`** → SQLite → **CLAWS portal** | Authoritative. `--ExplicitOnly` is key |
| ADS repair | `Repair-AdsForMigration_v1.ps1` | Fixes the FlashBlade `ERROR 123` blocker |
| Timestamp repair | `Repair-InvalidFileTime.ps1` | Fixes the Resilio pre-1970 blocker |
| Copy | Robocopy scripts · Resilio + `Resilio-API.psm1` | Two engines, different jobs |
| Precedent | `CLAWS/Migration_Script/Migration_Script.ps1` | **Already generates** a folder-tree script from a permission inventory |

**Engine choice:** Resilio for cross-region / WAN / bulk / Prod-DR. Robocopy for
in-region, smaller shares, and when cutover ETA is unknown (saves a license).

---

## Proposed pipeline

Permissions are **rebuilt before data moves** — so the copy is the last thing, not the first.

```
Request: file server + shares
 │
 │  ── Windows team ──────────────────────────────────────
 ├─ 1  DISCOVER      shares, folders, sizes, usage
 ├─ 2  BASELINE      CollectNTFSPerms → SQLite → CLAWS
 │                   ├─ explicit-ACE folders → stage 5
 │                   └─ full ACL evidence    → stage 6
 │
 ├─ 3  REQUEST SHARE  destination share creation      ⇄ STORAGE TEAM
 │     ═══ GATE A — nothing can be created until the share exists ═══
 │
 ├─ 4  SELECT ENGINE  Resilio | Robocopy + reason  (re-enterable)
 ├─ 5  PRESTAGE       create folder tree — EXPLICIT-ACE FOLDERS ONLY,
 │                    generated from the baseline DB (not a typed list)
 │
 ├─ 6  PERMISSIONS    review in CLAWS, create standardised
 │                    groups, apply ACLs                  ⇄ UAM TEAM
 │
 ├─ 7  VALIDATION     confirm permissions on new share ⇄ BUSINESS TEAM
 │     ═══ GATE B — no data copies until this passes ═══
 │
 │  ── Windows team ──────────────────────────────────────
 ├─ 8  PREFLIGHT      engine-conditional blocker scan → GO / NO-GO
 │     ═══ GATE C — ADS (Robocopy/FB) · pre-1970 stamps (Resilio) ═══
 ├─ 9  REMEDIATE      strip ADS / fix timestamps / report unreadable
 ├─ 10 SEED           bulk copy (engine-specific)
 ├─ 11 VALIDATE       re-baseline destination, diff vs source
 │     ═══ GATE D — parity proof required before cutover ═══
 ├─ 12 CUTOVER        final delta sync, lock check, share re-point
 └─ 13 REPORT         stakeholder evidence pack
```

> 💬 _(comments on the pipeline shape here)_

---

## The five ideas

**A. Unified pre-flight gate** — one tool runs every known blocker check *before* a byte
moves: ADS, pre-1970 timestamps, paths >260 chars, unreadable folders
(`--testaccess`), and a real FlashBlade auth check. Today these are separate scripts run
*reactively after* a failure.

**B. Use the SQLite permission DB as the validation oracle** — `CollectNTFSPerms` already
produces a queryable database. Run it against source *and* destination, diff the two.
That's real parity proof with no new comparison engine to build.

**C. Generate the pre-stage from the DB, not a typed list** — follows the existing
`Migration_Script.ps1` precedent. Kills folder-list drift and the `/MIR`-wrong-destination
risk. Only explicitly-permissioned folders get pre-created; the rest are created by the
copy and inherit correctly.

**D. Engine-aware routing** — record the Robocopy/Resilio choice and its reason per share,
and run the pre-flight checks that matter for *that* engine. Support switching engines
mid-migration when a cutover date firms up.

**E. Track the handoff state** — record which team owns a request *right now* and since
when. Gates A/B are where the wall-clock time actually goes.

> 💬 _(comments on individual ideas — please reference the letter)_

---

## Decisions already settled (for information)

- **ACLs are deliberately NOT migrated.** `/COPY:DAT` is correct by design — UAM rebuilds
  permissions from new standardised groups. Copying source ACLs would overwrite what UAM
  built and the business signed off. Please don't "fix" this to `/COPY:DATSOU`.
- **`ERROR 123` = Alternate Data Streams**, not filenames or path length. Robocopy has no
  switch to suppress stream copying; streams must be removed first.
- **`System error 53` to FlashBlade = NTLMv1**, not network. `Test-NetConnection -Port 445`
  proves nothing about SMB — it only tests the TCP handshake.

---

## Questions we need the team to answer

| # | Question | Why it matters |
|---|---|---|
| Q1 | Is **Gate A** truly blocking, or does Storage sometimes create the share earlier so it's ready? | Changes whether stage 3 is a wait state or a parallel task |
| Q2 | Should the **pre-flight scan move earlier** (before UAM's review) so blockers surface sooner? The scan is read-only; only remediation changes data | Avoids UAM investing review effort in a share that can't copy |
| Q3 | What is our **definition of "migrated"**? Until Gate D exists, it's a judgement call | Gates when we can decommission a source |
| Q4 | Is a **`cifs` SPN registered** for the FlashBlade data VIP? | If not, *all* clients fall back to NTLM and every legacy-OU server hits the error-53 failure |
| Q5 | How do we handle **users active during the copy** (open files, locks) on home directories? | No final-sync procedure exists yet |
| Q6 | Have data owners confirmed **no alternate stream carries business meaning**? | ADS stripping on production source data has no restore path short of backup |

> 💬 _(answers and further questions here)_

---

## Known risks

- The `LmCompatibilityLevel = 3` workaround **will silently revert** at the next `gpupdate`
  or reboot — re-breaking a source server mid-migration.
- `/MIR` **deletes at the destination** to match the source, and the current mirror script
  has **no `-WhatIf`**. Pointed at the wrong folder, it destroys target data.
- `/NDL /NFL` means successful files aren't logged — the logs support failure triage, not
  completeness proof.
- ⚠️ `Resilio-API.psm1` contains a **hardcoded API token and console IP** in git. Should be
  rotated and parameterised regardless of this proposal.

---

## Other Ideas

*Add yours below — no template, just name, date, and the idea.*

> 💬 _(your idea here)_

---

## Next step

Comment by **<date TBD>**. If the shape is agreed, the pipeline gets a written design spec
and then an implementation plan — built incrementally, reusing the existing tools rather
than replacing them.
