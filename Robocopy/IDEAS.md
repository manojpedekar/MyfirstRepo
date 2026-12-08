# Data Migration Automation — Idea Board

A shared, version-controlled space for the team to propose ideas, document the
migration workflow, and record challenges and issues encountered while
automating file-share data migrations (Robocopy → Pure FlashBlade).

> **Scope:** Automating enterprise file-share migrations — pre-staging folder
> structure, mirroring data with Robocopy, validating results, and reporting.
> Current target destination: `\\wdc-pure-fb-01-data-vif01.ssnc-corp.cloud\TABusTechShare`.

---

## How to Contribute

This board lives in the repo, so all contributions are version-controlled and
reviewable.

1. **Edit this file** on a branch (e.g. `ideas/<your-topic>`) and open a Pull
   Request — or edit directly if your team allows it.
2. **Add a new entry** to the relevant section using the templates below. Do not
   overwrite existing entries.
3. **Fill in every field** in the entry ID line: give it the next sequential ID,
   your name, and the date (`yyyy-MM-dd`).
4. **To comment** on an existing entry, add a nested bullet under it prefixed
   with `> 💬 <Your Name> (yyyy-MM-dd):`.
5. **Keep it concise.** Link to scripts, logs, tickets, or ADRs rather than
   pasting large blocks.
6. **Status values:** `Proposed` · `Under Discussion` · `Accepted` · `In Progress`
   · `Done` · `Rejected` · `Deferred`.

Related design records live in the [`adr/`](../adr) directory. Promote any
accepted idea that involves a non-trivial design decision into an ADR.

The consolidated record for this migration — findings, blockers, workarounds, and
decisions — is
[`adr/0003-file-share-migration-to-flashblade.md`](../adr/0003-file-share-migration-to-flashblade.md).
Keep this board for proposals and running issue logs; promote settled decisions
into that ADR.

---

## 1. Ideas

*Proposals to improve, extend, or automate the migration process. Newest at the top.*

<!-- TEMPLATE — copy the block below for a new idea
### IDEA-000 — <Short title>

- **Submitted by:** <Name>
- **Date:** yyyy-MM-dd
- **Category:** Automation | Validation | Performance | Reporting | Tooling | Process | Other
- **Status:** Proposed
- **Description:** What is the idea and why is it valuable?
- **Expected benefit:** Time saved, risk reduced, reliability gained, etc.
- **Effort / risk:** Rough sizing and any risks.

  > 💬 <Name> (yyyy-MM-dd): comment here
-->

### IDEA-001 — Wrap the migration in a single parameterized PowerShell tool

- **Submitted by:** _(example — replace or remove)_
- **Date:** 2026-08-26
- **Category:** Automation
- **Status:** Proposed
- **Description:** Consolidate the folder-structure pre-stage (`.bat`) and the
  Robocopy mirror (`.ps1`) into one parameterized, logged PowerShell tool with
  a `-WhatIf` dry-run mode, so a migration is driven by a config file rather
  than hand-edited scripts.
- **Expected benefit:** Fewer manual edits, consistent logging, safer reruns.
- **Effort / risk:** Medium. Must preserve current Robocopy flag behavior.

  > 💬 _(Add comments as nested bullets like this.)_

---

## 2. Current Process / Workflow

*The migration process as it works today. Update this as the process evolves so
it stays the single source of truth. Note gaps or manual steps that are
candidates for automation.*

### Workflow Overview

| Step | Action | Tool / Script | Owner | Automated? |
|------|--------|---------------|-------|------------|
| 1 | Collect source folder list into a text file | `FolderList.txt` / `folderlist.txt` | — | Manual |
| 2 | Pre-create top-level folder structure on destination | `Copy_Only_Listed_Folders_2k8_comp.bat` | — | Partial |
| 3 | Mirror data (source → destination) | `Data_Copy_Listed_folders_2k8_comp_Mirror_without_ACL.ps1` | — | Yes |
| 4 | Review per-folder Robocopy logs | `C:\temp\manoj\Robocopy_logs\` | — | Manual |
| 5 | Validate counts / integrity | — | — | ❌ Not yet |
| 6 | Cutover / final sync | — | — | ❌ Not yet |
| 7 | Report results to stakeholders | — | — | ❌ Not yet |

### Notes & Assumptions

- Destination share: `\\wdc-pure-fb-01-data-vif01.ssnc-corp.cloud\TABusTechShare`.
- Current Robocopy flags: `/MIR /COPY:DAT /DCOPY:T /ZB /MT:16 /R:1 /W:1 /NDL /NFL /NP`.
  - **ACLs are NOT copied** (`/COPY:DAT`, not `DATSOU`) — by design in the
    current script. Flag if security descriptors need to migrate.
- Batch pre-stage tool is Windows Server 2008 R2 compatible.

*(Add clarifications, corrections, or "as-is vs. to-be" notes below.)*

---

## 3. Challenges

*Broader obstacles — technical, process, or organizational — that make the
migration harder. Use this for things to solve or design around, versus
concrete bugs (which go in Section 4).*

<!-- TEMPLATE — copy the block below for a new challenge
### CHAL-000 — <Short title>

- **Raised by:** <Name>
- **Date:** yyyy-MM-dd
- **Area:** Performance | Permissions/ACL | Network | Data integrity | Scale | Scheduling | Other
- **Description:** What is the challenge?
- **Impact:** Who/what it affects and how badly.
- **Possible approaches:** Ideas for addressing it (optional).
- **Status:** Under Discussion

  > 💬 <Name> (yyyy-MM-dd): comment here
-->

### CHAL-001 — ACL / permissions handling during migration

- **Raised by:** _(example — replace or remove)_
- **Date:** 2026-08-26
- **Area:** Permissions/ACL
- **Description:** The current mirror script intentionally excludes ACLs
  (`/COPY:DAT`). Decide whether NTFS permissions and ownership must be
  preserved, and how to reconcile them with the destination's permission model.
- **Impact:** Access breakage or over-permissioning post-cutover if not planned.
- **Possible approaches:** Migrate ACLs with `/COPY:DATSOU`; or re-apply
  permissions from a defined model post-copy; or document as out-of-scope.
- **Status:** Under Discussion

---

## 4. Issues Faced

*Concrete problems encountered during runs — errors, failures, surprises — and
how they were resolved. Keep this as a running log so recurring issues are easy
to spot.*

<!-- TEMPLATE — copy the block below for a new issue
### ISS-000 — <Short title>

- **Reported by:** <Name>
- **Date:** yyyy-MM-dd
- **Severity:** Low | Medium | High | Blocker
- **Environment:** Source / destination / OS / share
- **What happened:** Symptoms and error messages (link logs where possible).
- **Root cause:** If known.
- **Resolution / workaround:** What fixed or mitigated it.
- **Status:** Open | Resolved

  > 💬 <Name> (yyyy-MM-dd): comment here
-->

_(No issues logged yet. Add the first entry above using the template.)_

---

## Change Log

*One line per meaningful update to this board (not per comment).*

| Date | Author | Change |
|------|--------|--------|
| 2026-09-02 | Manoj Pedekar | Linked the board to `adr/0003-file-share-migration-to-flashblade.md`, which now holds the consolidated findings, blockers, and decisions. |
| 2026-08-26 | Manoj Pedekar | Created idea board with Ideas, Workflow, Challenges, and Issues sections. |
