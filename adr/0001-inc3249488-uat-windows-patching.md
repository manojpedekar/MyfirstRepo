# 0001 — INC3249488: UAT Windows servers not patching in scheduled window

**Status:** Proposed (investigation in progress — evidence incomplete)
**Date:** 2026-09-02
**Incident:** INC3249488 (P4, state=New, assignment group `Windows`)
**Reporter:** Shrinivasn Pailwar (Technical Manager)
**Scope:** 54 Windows Server 2022 cloud instances in `fundrunner.local`

---

## Context

INC3249488 reports that 54 Windows servers "didn't patch on their patching
schedule last month or earlier." The reporter supplied a list of IPs, later
restated as `fundrunner.local` FQDNs, plus the WSUS policy from one host.

The same reporter opened **INC3249449** (Linux, 2 hosts) 15 minutes earlier,
indicating both lists came from one cross-platform compliance report rather
than an observed outage. The report is the trigger; it is not itself evidence
of a patching engine failure.

---

## Findings

### 1. Inventory is consistent and healthy

All 54 IPs resolved in cloud inventory and vCenter:

- 100% Windows Server 2022, 100% `power_state = poweredOn`, 100% `state = available`.
- Sites: Cambridge 34, Barrie 19, Winchester/KC 1.
- Projects: Regulatory and Analytics Shared 21, Core 12, Sightline 12,
  AEOIS 5, BlueSky Portal 3, FundHUb 1.
- DNS healthy: both `fundrunner.local` and `ssnc-corp.cloud` forms resolve.

Nothing is powered off, orphaned, or unreachable. Inventory-level causes are ruled out.

### 2. WSUS policy points every host at the Cambridge WSUS

Reporter-supplied policy (`HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate`):

    WUServer        http://cam-wsus.ssnc-corp.cloud:8530
    WUStatusServer  http://cam-wsus.ssnc-corp.cloud:8530
    AU\UseWUServer  0x1

Verified: `cam-wsus.ssnc-corp.cloud` is a valid CNAME → `10-156-51-212` →
10.156.51.212 (`cam-eswsus-prod-app-01`, project "Microsoft WSUS (4650)").
TCP 8530 answers. **The WSUS pointer is valid, not broken.**

Per-site WSUS servers exist and resolve:

| CNAME | Target IP | Instance |
|---|---|---|
| cam-wsus | 10.156.51.212 | cam-eswsus-prod-app-01 (WS2025) |
| bar-wsus | 10.213.48.17  | bar-eswsus-prod-app-01 (WS2022) |
| kc-wsus  | 10.222.84.101 | kc-eswsus-prod-app-02 (WS2022) |

If the quoted policy is uniform across the list — **which is assumed, not
verified** (it was captured from one host) — then 20 of 54 servers are
pointed at an out-of-region WSUS:

- 19 Barrie hosts (10.213.x) → should be `bar-wsus`
- 1 Winchester host (10.222.208.228) → should be `kc-wsus`
- 34 Cambridge hosts (10.156.x) → correctly on `cam-wsus`

This is a real configuration finding worth correcting, but note that a
cross-region WSUS is usually a *performance/latency* problem, not a hard
failure. It does not by itself explain a Cambridge host missing its window,
and 34 of the 54 are Cambridge hosts.

### 3. Prior incidents establish the two dominant root causes

| Incident | Date | Finding |
|---|---|---|
| **INC3072072** | 2026-06-08 | Same reporter, same group, same symptom (Windows, Barrie). Resolved by **restarting the Salt service and re-running `state.apply`**. Closure explicitly warned it could recur. |
| **INC3197300** | 2026-08-09 | Scheduled patching did not trigger across multiple DCs. Closed with "**a hotfix has been applied**", verified via Salt highstate. |
| **INC3232596** | 2026-08-24 | Servers *were* patched but had **not rebooted into the new kernel**, so they appeared unpatched. Also: **Salt highstate had not run in time to apply a changed patch schedule**. |
| **INC3230683** | 2026-08-23 | Patch schedule is managed as a **Salt-side "Server Patch Schedule Group"** metadata file. |

INC3072072 is the closest precedent: same reporter, same team, same symptom,
and its closure note effectively predicted this ticket.

### 4. The patching schedule itself could NOT be retrieved

The Foreman/Salt MCP endpoint returns **401 Unauthorized** ("Unable to
authenticate user mpedekar") on every call. The patch schedule for these
servers lives in Salt as a patch-schedule group grain — so the specific
question "what is the patching schedule for these 54 servers" is
**unanswered**. Windows-side WSUS policy contains no schedule
(no `AU\ScheduledInstallDay`/`ScheduledInstallTime`), which is consistent
with scheduling being owned by Salt, not GPO.

---

## Options considered

1. **Report the WSUS regional mismatch as root cause.**
   Pro: concrete, actionable. Con: unproven as *the* cause; does not explain
   the 34 Cambridge hosts; assumes uniform policy from a one-host sample.
2. **Assume recurrence of INC3072072 (Salt minion/highstate).**
   Pro: strongest precedent; matches "no schedule on Windows side".
   Con: circumstantial until Salt is queried.
3. **Collect per-server evidence before concluding.** ← recommended
   Run the existing `WSUS\Get-ServerPatchStatus_v2.ps1` across all 54 to get
   UBR, last OS quality update, pending-reboot, last WU scan/install, WSUS
   target group, and salt-minion state. This distinguishes all four failure
   modes, including the INC3232596 "patched but not rebooted" false positive.

## Decision

Adopt **option 3**, and report options 1 and 2 as findings rather than
conclusions. Root cause is **not** established yet. Two blockers must clear:

- Renew the Foreman PAT to read the Salt patch-schedule groups.
- Run the v2 collector against all 54 hosts for ground truth.

The existing `Get-ServerPatchStatus_v2.ps1` is fit for purpose and requires
no new script.

---

## Open Questions & Assumptions

**Assumptions (each unverified, each material):**

- The quoted WSUS policy is uniform across all 54 servers. It came from a
  single unidentified host. If it is per-region in reality, finding #2 collapses.
- "Didn't patch" means the compliance report found no recent update. Given
  INC3232596, some hosts may be patched-but-not-rebooted — i.e. false positives.
- Patch scheduling is Salt-owned, inferred from absent WSUS schedule keys
  and from INC3230683/INC3232596. Not directly confirmed.

**Open questions:**

- What patch-schedule group is each of the 54 in, and did that group's window
  actually fire last cycle? (Blocked on Foreman 401.)
- Which specific cycle was missed? "Last month or earlier" is imprecise.
- Were the schedules changed inside the 24-hour pre-window freeze noted in
  INC3232596?
- Is the WSUS approval/target-group correct for these hosts, independent of
  which WSUS they point at?
- What was the "hotfix" in INC3197300, and does it cover these 54?

**Risks:**

- Correcting `WUServer` per region is low-risk but may fix nothing if the real
  fault is Salt scheduling — risk of a cosmetic fix closing a live problem.
- P4 severity understates a 54-server patch-compliance gap; consider re-rating.
