# Global File Cache (GFC) Replacement — Business Decision Brief

**Prepared:** 2026-08-31
**Audience:** Business / Infrastructure decision-makers
**Decision required by:** Before **Sept 2026** (vendor goodwill support expiry — see Timeline)
**Source:** Consolidated from the GFC evaluation and cost analysis (`Final Data.docx`, prepared 2026-08-26)

---

## 1. Executive Summary

Our current global file-caching platform, **NetApp Global File Cache (GFC)**, is **reaching End of Life (EOL) in December 2026**. Its license already expired on 21 July 2026 and is running only on **vendor goodwill support until September 2026**. We must select and begin deploying a replacement now to avoid running unsupported infrastructure that ~185–200 daily cross-region users depend on.

Three alternatives were evaluated against the current NetApp GFC and against unassisted **Direct Access**:

| Option | Verdict | Reason |
|---|---|---|
| **Peer GFS** | ✅ **Recommended** | Best cached-access performance, lightest hardware, file locking works. Highest run cost. |
| Resilio | ❌ Not recommended | Materially slower on every operation; scales poorly; mid-tier cost. |
| Direct Access (no cache) | ❌ Not viable for remote users | 35–40 s open/save cross-region; no stubbing. This is the problem GFC solves. |
| NetApp GFC (stay) | ⛔ Not an option | EOL Dec 2026; only goodwill support remains. |

**Recommendation:** Proceed with **Peer GFS** as the NetApp GFC replacement, subject to budget approval for a higher annual run cost (~$52K vs. $12K today) and confirmation of the data-volume storage tier.

---

## 2. Why We Must Act Now (The Driver)

- **NetApp GFC EOL:** December 2026 — no further product support or fixes after that date.
- **License status:** Expired **21 July 2026**. Vendor has extended support **on goodwill only, through Sept 2026**.
- **Exposure:** As of today (2026-08-31), we have roughly **one month** of any support remaining. After that, a business-critical, cross-region file service runs fully unsupported.

> **Action:** A replacement decision and deployment plan must be approved before the goodwill window closes. If the selected replacement cannot be fully in production by Sept 2026, we must **negotiate a paid bridge extension** with NetApp as a stop-gap.

---

## 3. Current Environment (Baseline)

- **Servers:** 4 × GFC **Edge** (1 US, 3 UK) + 2 × GFC **Core** (1 US, 1 UK).
- **Annual cost:** **US $12,000** ($3,000 per Edge license).
- **Access pattern:**
  - UK/India users reach **US shares** (`O:`, `J:`, `F:`) via the 3 UK GFC Edge servers.
  - US users reach **UK shares** (`I:`, `M:`) via the 1 US GFC Edge server.
  - Local users also access their regional shares **directly**.
- **User base:**
  - **2,750+** users have access to the shares.
  - **185–200** users actually use GFC in real time (the population that depends on caching).

*(See the "Current Global File Cache Setup" architecture diagram in the source document.)*

**Observation:** Only ~7% of users with share access actually rely on GFC. This is relevant to scoping and cost justification (Section 7).

---

## 4. Options Compared

All timings are **lower = better**. Two representative workloads were used:
- **Workload A** = a single **41 MB** Excel file.
- **Workload B** = **11 files, 15 MB** total.

| Category | Metric | NetApp GFC (current) | Resilio | **Peer GFS** | Direct Access |
|---|---|---|---|---|---|
| **Sizing** | Hardware footprint | 8 vCPU / 32 GB | Scales with file count (higher CPU + memory) | **4 vCPU / 8 GB** | N/A |
| **Stub creation — A** | Time to create stub | 10 s | 60–90 s | 15 s | N/A |
| **Stub creation — B** | Time to create stub | 8 s | 50 s | 15 s | N/A |
| **Client access** | Cached file open | 22 s | 25 s | **14 s** | 35 s |
| **Save — A** | Time to save | 6 s | 50 s | 20 s | 40 s |
| **Save — B** | Time to save | 6 s | 30 s | 20 s | 26 s |
| **File Lock** | File locking | Working | Working | **Working** | N/A |
| **Cost** | Annual | **$12,000** (4 Edge) | ~$26,850 (2 Edge + 8 File Servers, incl. file lock) | ~$52,000 (2 Edge + 8 File Servers, incl. file lock, 51–100 TB storage, installation support) | — |

---

## 5. Analysis

### Direct Access (no caching) — eliminated for remote users
- Slowest interactive experience: **35 s** to open, **26–40 s** to save cross-region.
- No stub creation (no caching model at all).
- This is precisely the WAN latency problem GFC was deployed to solve. Acceptable only for **local** users already hitting their own regional share directly.

### Resilio — not recommended
- **Slowest on every timed operation:** stub creation **60–90 s** (vs. 10 s NetApp / 15 s Peer); save **30–50 s** (vs. 6 s NetApp / 20 s Peer).
- **Scales poorly:** CPU and memory grow with the number of cached files — an operational risk as data volume increases.
- Costs **~$26,850/yr**, more than double the current NetApp spend, for materially worse performance. Poor value.

### Peer GFS — recommended
- **Best cached-file open time (14 s)** — beats even the current NetApp GFC (22 s).
- **Lightest hardware footprint (4 vCPU / 8 GB)** vs. NetApp's 8 vCPU / 32 GB — lower infrastructure overhead per node.
- **File locking works** — a hard requirement for shared Office documents.
- **Trade-offs vs. NetApp:** stub creation slightly slower (15 s vs. 8–10 s) and save slower (20 s vs. 6 s) — but both are **far better than Resilio and Direct Access**, and NetApp is no longer a go-forward option regardless.
- **Highest cost (~$52K/yr)** and the quote assumes a **51–100 TB storage tier + installation support** — these must be confirmed against actual data volume.

### Summary judgment
Peer GFS is the only evaluated product that **matches or beats the current experience** while remaining supportable. Resilio's performance regression rules it out; Direct Access is not a caching solution.

---

## 6. Cost Perspective

| | NetApp GFC (current) | Resilio | **Peer GFS** |
|---|---|---|---|
| Annual cost | $12,000 | ~$26,850 | ~$52,000 |
| vs. current | — | +124% | +333% |
| Go-forward viable? | No (EOL) | Yes (but weak) | Yes |

**Important framing:** The current $12K is **not a valid go-forward baseline** — NetApp GFC is EOL. The meaningful comparison is **Peer (~$52K) vs. Resilio (~$27K)**. Peer costs roughly **2× Resilio** but delivers dramatically better performance (e.g., save **20 s vs. 30–50 s**; stub **15 s vs. 50–90 s**) and lighter hardware. On a performance-per-dollar and operational-risk basis, Peer is the stronger investment.

---

## 7. Open Questions for the Business

These materially affect the final cost and scope and should be confirmed before contract:

1. **Budget approval** — Is a step-up to ~$52K/yr (from $12K) approved for the replacement? If cost is the binding constraint, Resilio is the only cheaper *functional* option, at a real performance cost.
2. **Storage tier** — Peer's quote assumes **51–100 TB**. Confirm actual current and projected data volume; a lower tier may reduce cost.
3. **Scope of caching** — Only **185–200 of 2,750+** users use GFC. Should we:
   - Replace like-for-like for all cross-region users, or
   - Move a subset to **Direct Access** and cache only the heaviest users, reducing node count and license spend?
4. **Timeline / bridge** — Can Peer GFS be fully in production before **Sept 2026**? If not, do we authorize a **paid NetApp bridge extension** to avoid an unsupported gap?
5. **File-lock validation** — File locking is reported "Working" for Peer; confirm this has been validated against our actual shared-workbook (`.xlsx`) workflows at production scale.

---

## 8. Recommendation & Next Steps

**Recommendation:** Adopt **Peer GFS** as the NetApp GFC replacement. Eliminate Resilio (performance) and Direct-Access-for-remote-users (latency) from consideration.

**Proposed next steps:**
1. **Approve** replacement direction (Peer GFS) and confirm budget (Section 7, items 1–2).
2. **Confirm storage tier** with the vendor to finalize the ~$52K figure.
3. **Secure a support bridge** — negotiate a paid NetApp extension if production cutover cannot complete by Sept 2026.
4. **Run a scoped production pilot** for the 185–200 GFC users, validating file lock, cross-region open/save, and failover before full cutover.
5. **Plan phased migration** by region/share (`O:/J:/F:` US, `I:/M:` UK), decommissioning NetApp GFC Edge/Core nodes as each region cuts over.

---

## TL;DR

- **NetApp GFC is EOL (Dec 2026); support ends on goodwill in ~1 month (Sept 2026).** We must decide now.
- **Peer GFS is the recommended replacement** — fastest cached access (14 s), lightest hardware (4 vCPU/8 GB), file locking works. **Cost ~$52K/yr.**
- **Resilio is rejected** — materially slower on everything and scales poorly, at ~$27K.
- **Direct Access is not a caching solution** — 35–40 s remote open/save.
- **Decisions needed from business:** approve ~$52K budget, confirm storage tier (51–100 TB), decide caching scope for the ~185–200 active users, and authorize a NetApp bridge extension if cutover slips past Sept 2026.
