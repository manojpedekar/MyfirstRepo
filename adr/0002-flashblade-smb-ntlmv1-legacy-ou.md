# 0002 — SMB mount to Pure FlashBlade fails with "System error 53" from legacy-OU server (NTLMv1)

**Status:** Accepted (root cause confirmed empirically; permanent remediation outstanding)
**Date:** 2026-09-02
**Investigation date:** 2026-08-31 (packet capture)
**Source server:** 192.168.35.23 (Windows Server 2022, legacy-server OU)
**Target:** `\\wdc-pure-fb-01-data-vif01.ssnc-corp.cloud` (10.221.96.198) — Pure FlashBlade SMB
**Account used in failing tests:** `admgmt\mpedekar-adm`

---

## Context

An SMB share on the Winchester FlashBlade could not be mounted from
192.168.35.23. Every attempt failed with:

    System error 53 has occurred.
    The network path was not found.

The same share mounted successfully from a different server, and
`Test-NetConnection -Port 445` reported `TcpTestSucceeded: True` from the
failing server. That combination — port open, share unreachable — drove the
investigation down a network-fault path first, which turned out to be wrong.

Error 53 is misleading here. The failure was **SMB authentication**, not
network reachability.

---

## Findings

### 1. Every network-layer cause was eliminated

| Test | Result | Eliminates |
|---|---|---|
| `Test-NetConnection … -Port 445` | `TcpTestSucceeded: True` | Port blocked / route missing |
| `ping -f -l 1472 10.221.96.198` | 4/4 replies, 0% loss, 55 ms | MTU / PMTUD blackhole |
| `Resolve-DnsName` | correct A record → 10.221.96.198 | DNS |
| `net use` **by IP** | identical error 53 | DNS / name resolution |
| FlashBlade interface query | 10.221.96.198 = `data01`, enabled VIP, VLAN 16, services `["data"]` | Array-side / VIP fault |
| `net view` from a working server | lists shares (`adv_sql`, `adv_sre`, `ABCBS-MPWeb-*`, …) | Invalid share name; array SMB service down |

Note: `net view` returning error 53 from the failing host was **not**
diagnostic. `net view` relies on legacy share enumeration that many modern SMB
targets do not answer; it fails independently of whether file access works.

### 2. The packet capture located the failure precisely

`pktmon` filtered to `-i 10.221.96.198 -p 445`, capturing a reproduced failure:

| Time | Dir | Len | Meaning |
|---|---|---|---|
| .559 | → SYN | 0 | TCP open |
| .615 | ← SYN,ACK | 0 | server answers |
| .615 | → ACK | 0 | **TCP established** |
| .616 | → PSH | 159 | SMB2 NEGOTIATE request |
| .671 | ← PSH | 228 | SMB2 NEGOTIATE **response** |
| .671 | → PSH | 344 | SESSION_SETUP (auth begins) |
| .726 | ← PSH | 288 | SESSION_SETUP response (challenge) |
| **+1.5 s stall** | | | Kerberos timing out before NTLM fallback |
| 49.245–49.302 | ↔ | 166 / 305 / 337 | further SESSION_SETUP exchange |
| 49.937 | ← PSH | **77** | short final SESSION_SETUP verdict (status code) |
| 49.937 | → **RST** | 0 | **client** tears down the connection |

Decisive observations:

- SMB NEGOTIATE and multiple SESSION_SETUP round-trips **traversed cleanly in
  both directions**. No server RST, no dropped or retransmitted packets.
  There is no firewall, IPS, or MTU fault on this path.
- The array returned a **77-byte** session-setup response — a bare SMB2 header
  plus a status code, i.e. a logon **verdict**.
- The **client** issued the RST after receiving it. TREE_CONNECT was never
  reached, so no share was ever requested.
- The ~1.5 s stall is the fingerprint of Kerberos failing before NTLM fallback.

Conclusion: the server answered the logon with a rejection. Application-layer
refusal, not a network block.

### 3. `LmCompatibilityLevel = 1`, set by a legacy-OU GPO

SMBClient/Security **Event ID 31003**:

    Configured LM Compatibility Level: 1
    Default LM Compatibility Level:    3

Registry confirmed:

    HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\LmCompatibilityLevel = 1

RSOP confirmed the winning GPO:

| Policy | Setting | Winning GPO |
|---|---|---|
| Network security: LAN Manager authentication level | Send LM & NTLM — use NTLMv2 session security if negotiated | **SSNC Domain Policy** |

The GPO is **scoped to the legacy-server OU**, applied for legacy-server
compatibility. Servers built in the new OU structure do not receive it and
therefore run the default level 3 (NTLMv2) — which is why the other server
worked.

Key distinction: level 1 sends a legacy **NTLMv1 authentication response**.
NTLMv2 *session security* (signing/sealing) is a separate mechanism and does
not make the auth response NTLMv2. The FlashBlade requires NTLMv2 and refuses
NTLMv1.

### 4. Two conditions had to combine

`LmCompatibilityLevel` is only consulted when a connection falls back to NTLM.
**If Kerberos succeeds, the setting is irrelevant.** The failure required both:

1. **Kerberos unavailable** — the account was cross-domain
   (`admgmt\mpedekar-adm`), and connections **by IP never attempt Kerberos**
   (no SPN lookup). This is why the by-IP test failed identically and is not
   an independent data point about the network.
2. **NTLM fallback pinned to NTLMv1** by the legacy-OU GPO → array rejects.

### 5. Confirmation

Setting `LmCompatibilityLevel = 3` on the source server made the mount succeed.
Root cause confirmed empirically, not merely inferred.

---

## Options considered

| # | Option | Pros | Cons |
|---|---|---|---|
| 1 | **Register the `cifs/wdc-pure-fb-01-data-vif01.ssnc-corp.cloud` SPN; connect by hostname with a same-domain account** | Fixes the *cause* (NTLM fallback). Kerberos succeeds, so level 1 never applies. Legacy NTLMv1 baseline stays intact for any other dependency. Benefits every modern SMB target this server uses. | Requires storage/AD action; needs a same-domain account and hostname (not IP) at the call site. |
| 2 | **Move the server to the modern OU** | Inherits default level 3; no exception to maintain. | Drops the whole legacy baseline — unsafe until legacy dependencies are ruled out. The server is in that OU deliberately. |
| 3 | **Scoped, security-filtered GPO setting level 3 for this server** | Surgical; survives `gpupdate`. | Adds a GPO exception to maintain; still loosens this host's legacy posture machine-wide. |
| 4 | **Local registry change** | Immediate; proved the diagnosis. | **Not a fix** — GPO reverts it at the next policy refresh or reboot. |

Trade-off that governs the choice: `LmCompatibilityLevel` is **machine-wide
with no per-destination override**. Raising it to 3 cannot be scoped to the
FlashBlade alone, so if this server has a genuine LM/NTLMv1 dependency
elsewhere, options 2 and 3 risk breaking it and option 1 is the only safe path.

## Decision

**Root cause accepted:** legacy-OU GPO pins the client to NTLMv1; the
FlashBlade requires NTLMv2; Kerberos was unavailable (cross-domain account and
by-IP connection), so the connection fell back to NTLM and was refused at
SMB2 SESSION_SETUP.

**Remediation:** pursue **option 1** as the preferred permanent fix — register
the FlashBlade `cifs` SPN and connect by hostname with a same-domain account.
Fall back to **option 3** if Kerberos cannot be made to work, or **option 2**
only after confirming no NTLMv1 dependency exists.

The current level-3 registry value is **temporary** and will be reverted by
GPO. The permanent fix is outstanding.

Ownership: storage/AD team (SPN, trust) for option 1; AD/GPO team for
options 2 and 3. No application or server code change is required.

---

## Reported issues and problems encountered

- **Wrong turn 1 — firewall/SYN-proxy theory.** Because `Test-NetConnection`
  reported the port open while SMB failed, the working hypothesis was a
  stateful firewall proxying the TCP handshake while dropping the SMB payload.
  The packet capture disproved it outright: NEGOTIATE and SESSION_SETUP
  completed in both directions. *Lesson:* `Test-NetConnection` validates only
  the TCP handshake and says nothing about the SMB session; it cannot
  distinguish a network block from an auth rejection.
- **Wrong turn 2 — assumed the GPO was domain-wide.** On seeing the winning
  GPO named "SSNC Domain Policy", the conclusion was briefly retracted on the
  reasoning that the working server would have the same setting. The GPO is in
  fact **scoped to the legacy-server OU**. *Lesson:* a GPO's display name does
  not indicate its scope — confirm OU/link scope before reasoning from it.
- `pktmon start --capture -c <ip>` is invalid. `-c` selects components;
  address/port filtering requires `pktmon filter add <name> -i <ip> -p <port>`
  **before** `pktmon start`.
- Event 31003 is a configuration **warning**, not the logon-failure event, and
  the entries retrieved were dated 2026-08-23 rather than the test date. It
  corroborates the misconfiguration; the packet capture is the stronger proof.
- `net view` error 53 from the failing host was a red herring (legacy share
  enumeration, unsupported by the target).

---

## Open Questions & Assumptions

**Assumptions (material to the decision):**

- The FlashBlade refuses NTLMv1 and requires NTLMv2. Inferred from the
  session-setup rejection plus the confirmed fix at level 3; not read from
  array-side configuration.
- The working server's success is attributable to the default level 3 from the
  modern OU. Its `LmCompatibilityLevel` was not read directly.
- The legacy-OU GPO applies uniformly to that OU. Verified for this host only.

**Open questions:**

- **Does this server have a genuine LM/NTLMv1 dependency?** Unverified, and it
  gates whether level 3 can be made permanent (options 2/3) or whether the SPN
  route (option 1) is mandatory. This is the single most important open item.
- Is a `cifs` SPN registered for `wdc-pure-fb-01-data-vif01.ssnc-corp.cloud`?
  If absent, **all** clients fall back to NTLM against that VIP, and other
  legacy-OU servers will hit this same failure.
- Is there a trust/Kerberos path from `admgmt` to the FlashBlade's domain, or
  must a same-domain account always be used?
- Exact NTSTATUS in the 77-byte rejection was never decoded (the text dump does
  not decode it, and no same-minute SMBClient/Security failure event was
  correlated). Would distinguish "logon refused" from "authorized but denied on
  the share".
- Why is this server in the legacy OU? Answering it likely answers the
  dependency question above.

**Risks:**

- **The current fix will silently revert** at the next `gpupdate` or reboot,
  reintroducing the failure. Highest-probability follow-on incident.
- Raising `LmCompatibilityLevel` is machine-wide; if an undiscovered legacy
  dependency exists, options 2/3 trade one outage for another.
- Other legacy-OU servers needing this FlashBlade will fail identically. This
  is likely a **class** of issue, not a single-host one.
- Level 1 permits LM/NTLMv1 and is materially weaker than the default; every
  host under this GPO carries that exposure independent of this incident.
