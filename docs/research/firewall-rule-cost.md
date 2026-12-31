# What a firewall decision costs — and whether a compiler or an FSA would pay

**Measured** on the pure rule engine (`src/http/Wirthy.HttpFirewall.pas`,
`4fafcf2`), Linux x86-64, FPC 3.3.1, `-O2 -CX -XX`, `examples/firewall_bench.pas`
(`make firewall-bench`). Clock: `clock_gettime(CLOCK_MONOTONIC)`.

The question the operator asked: **do we need to compile the rule set — to a
state machine or a compiled form — to get a flat lookup and near-flat
evaluation?**

**"Compiled" here means prepared, not built.** Nothing in this note is about
FPC producing machine code: a *compiled rule set* is the rule array parsed
once into a form the match path can walk cheaply — sorted, every condition
pre-digested into its parts (a CIDR into net/mask, a window into two
integers), and nothing allocated per evaluation. The same sense as a compiled
regular expression or a compiled query plan. "Compile error" in the source
means the FPC compiler; this does not.

The short answer: **yes to a compiled rule set, no to an FSA.** The two costs
that grow with rule count are the **per-call priority sort** and the
**per-evaluation condition parsing**, and both disappear by preparing the set
once at load. The path glob is already cheap; a state machine for it would
buy nothing.

## Arms

The bench has three arms over the same facts:

1. **SCALING** — `FirewallEvaluate` with N rules, the match at the first, the
   middle, the last rule, and no match at all. `FirewallEvaluate` is O(N)
   anyway (first match wins ⇒ a rule that misses costs its conditions); what
   the arms show is the shape and the per-rule price.
2. **SORT** — `FirewallEvaluate` (which rebuilds a priority sort on a fresh
   array **every call**) against the same walk over the same rules walked in a
   plain loop with no sort and no allocation.
3. **CONDITION** — one rule, one condition, one of each kind.

## 1. Scaling (ns per evaluation)

| rules | match #1 | match mid | match last | no match |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 160 | 158 | 163 | 129 |
| 10 | 182 | 431 | 604 | 568 |
| 100 | 369 | 2,715 | 4,984 | 4,936 |
| 1,000 | 2,110 | 26,157 | 50,225 | 50,161 |
| 10,000 | 20,975 | 264,317 | 511,208 | 508,100 |

Two readings:

- **The scan is linear at ~50 ns per rule** — 4,936 ns for 100 rules, 50,161
  for 1,000, 508,100 for 10,000. That is the cost of evaluating a rule's
  conditions. It is the floor any compiled form must beat; it does not change
  shape with N, so "flat evaluation" means "no per-rule allocation, cheap
  conditions", not "an index" — for *matching*.
- **`match #1` grows linearly too, and that is the sort, not the match.** At
  10,000 rules the first rule matches after 21 µs — the sort over 10,000
  indices costs ~21 µs before the match even starts. With no sort it would be
  one rule's conditions (~50-150 ns).

## 2. The priority sort is rebuilt on every call — and is O(N²) in the worst case

`FirewallEvaluate` sorts the rule indices with an insertion sort **inside the
call** (and allocates a fresh `Order` array each time):

| rules | Evaluate (ns) | pre-sorted (ns) | overhead |
| ---: | ---: | ---: | ---: |
| 10 | 639 | 485 | **24%** |
| 100 | 5,056 | 4,784 | 5% |
| 1,000 | 52,789 | 47,743 | 10% |
| 10,000 | 527,182 | 506,619 | 4% |

That is the **best case**: the bench builds the rules with priorities in
insertion order, so the insertion sort is O(N) with one comparison per rule.
With priorities in **reverse** order — a normal thing for an operator's rule
file to be — the insertion sort is O(N²):

| rules | reversed priorities |
| ---: | ---: |
| 100 | 10 µs |
| 1,000 | 666 µs |
| 3,000 | 5.76 ms |
| 6,000 | 25.0 ms |

A 6,000-rule set with descending priorities takes **25 ms per request**. That
is a denial-of-service by configuration, not a performance nit.

**Fix:** sort once when the rule set is loaded/compiled, keep the array in
priority order, and walk it directly. Removes the per-call `SetLength(Order)`
and the sort — flat, and O(N) only in the linear scan that matching actually
needs.

## 3. The conditions: parsing and allocation on every evaluation

One rule, one condition (ns per evaluation, `firewall-bench`):

| condition | value | ns | matches |
| --- | --- | ---: | --- |
| `fcPeer` | `203.0.113.7` | 142 | yes |
| `fcPeerCidr` | `203.0.113.0/24` | **935** | yes |
| `fcPeerCidr` | `203.0.113.0/32` | 907 | no |
| `fcHost` | `api.example.com` | 276 | yes |
| `fcMethod` | `POST` | 144 | yes |
| `fcPathPrefix` | `/api/` | 172 | yes |
| `fcPathGlob` | `/api/*/42` | 180 | yes |
| `fcRoute` | `/api/users/:id` | 145 | yes |
| `fcQueryParam` | `page=2` | **385** | yes |
| `fcHeader` | `Accept=*/*` | **439** | yes |
| `fcPrincipal` | `user-42` | 142 | yes |
| `fcScope` | `write` | 145 | yes |

The pattern: the cheap conditions are **string compares** (140-180 ns, and
that includes `FirewallEvaluate`'s ~105 ns fixed wrapper). The expensive ones
are the ones that **parse or allocate per call**:

- **`fcPeerCidr` — 935 ns**: `ParseIPv4` runs on the peer *and* on the CIDR on
  every evaluation. The CIDR is static — it should be parsed ONCE when the set
  is prepared — and the peer parses once per request, not once per rule.
- **`fcHeader` — 439 ns**: `HeaderMatches` lowercases the name and compares
  with `Pos`/`Copy` per evaluation. Pre-lowercase the name when the set is
  prepared.
- **`fcQueryParam` — 385 ns**: `NameValueMatches` calls `Split(['&'])` on the
  query string **per evaluation** — an allocation.
- **`fcHost` — 276 ns**: `FirewallNormalizeHost` runs on both sides per
  evaluation.

**Fix:** a compiled condition carries its parsed form (a CIDR becomes
(net, mask) LongWords; a host becomes a lowercase string; a header name is
lowercased; a query/route param becomes a name; a glob is the pattern). The
request side is parsed once into the facts, not once per rule.

## 4. Where the fixed overhead is

`FirewallConditionHolds` alone: **31.7 ns**. Through `FirewallEvaluate` with
one rule: **136.7 ns**. The ~105 ns difference is the per-call wrapper —
`Default(TFirewallDecision)`, the `Order` allocation and fill, the sort, and
`ADecision.Reason := 'rule ' + Id` (string concatenation per match). A
compiled set removes the allocation and sort; the `Reason` string can be built
only when someone asks for it.

## What to do — and what not to

**Do (the prepared rule set — "prepare once at load"):**

1. **Sort once** at load and walk the ordered array directly — kills the
   per-call sort and its O(N²) worst case.
2. **Pre-parse every condition** at load: CIDR → (net, mask); host → lowercase;
   header name → lowercase; query/route param → the name.
3. **No allocation per evaluation** — no `SetLength(Order)`, no `Split`, no
   concatenated `Reason` string on the match path.
4. **Parse the request side once** (peer → LongWord, query → parsed, headers
   → lowercased names) into the facts, not once per rule.

**APPLIED (`66d074a`)** — `TFirewallRuleSet` compiles a rule array once at
load (sorted, every condition pre-parsed, in-place matching). Measured with
`make firewall-bench`, the COMPILED arm:

| condition | reference | compiled | gain |
| --- | ---: | ---: | ---: |
| `fcPeerCidr` | 931 ns | 390 ns | 2.39x |
| `fcHeader` | 432 | 66 | **6.58x** |
| `fcQueryParam` | 400 | 51 | **7.85x** |
| `fcHost` | 281 | 69 | 4.08x |
| `fcPathGlob` | 190 | 75 | 2.54x |
| `fcPathPrefix` | 165 | 40 | 4.08x |
| `fcMethod` | 143 | 41 | 3.50x |
| `fcPeer` | 137 | 35 | 3.89x |
| `fcRouteParam` | 144 | 43 | 3.39x |
| `fcTimeWindow` | 343 | 33 | **10.27x** |
| `fcReputation` | 158 | 31 | 5.13x |
| **100 rules, no match** | **4,934** | **865** | **5.70x** |

**`fcTimeWindow` is the widest gap in the table** — and the reason is the one
the compiled set exists for: the reference re-parses `"22:00-06:00"` on every
call (two `TimeOfDayOk` plus three `Copy`), while the compiled set parsed it
ONCE at load into two integers. The independent measurement of that is the
`--firewall` HTTP phase below.

The sort's 4-24% (and its O(N²) worst case) is gone entirely, and the match
path allocates nothing — asserted by `GetHeapStatus` over 1,000 evaluations
(`TheCompiledSetDoesNotAllocateOnTheMatchPath`).

**APPLIED (`81992e7`)** — the request side is now parsed ONCE per Evaluate, not
once per rule: `TFirewallParsed` carries the peer's LongWord down the walk.

The first cut parsed it unconditionally and the bench caught the cost at once:
every non-CIDR condition went 35-75 ns → 380-420 ns, because `ParseIPv4` ran
even for a set with no CIDR rule. `TFirewallRuleSet.FNeedsPeer` (set at
compile when any condition is `fcPeerCidr`) keeps the parse off the sets that
do not use it. After the fix: `fcHeader` 61 ns, `fcQueryParam` 47, `fcHost`
59, `fcPathPrefix` 37, `fcMethod` 38, `fcPeer` 34, 100 rules no match 905 ns —
and `fcPeerCidr` 387 ns (its own remaining cost is the mask compare).

**NO — not on this evidence (an index — a "flat lookup" over the rule set):**

Matching is O(N) because first-match-wins means every non-matching rule is
walked, so an index would be the obvious next move. `CompiledScaling` in
`examples/firewall_bench.pas` (added `92014b0`) measures what it would have to
beat — the COMPILED set's own ns per rule, which the earlier `Scaling` arm
never did (that one priced the reference path, whose per-call sort dominates
and which nobody deploys):

| rules | no match | ns per rule |
| ---: | ---: | ---: |
| 1 | 36.0 ns | — |
| 10 | 117.3 ns | 11.73 |
| 100 | 885.7 ns | 8.86 |
| 1,000 | 8,574 ns | 8.57 |
| 10,000 | 94,455 ns | 9.45 |

Genuinely linear at **~8.6 ns per rule**, flat from 100 to 10,000. Now the
arithmetic that settles it: at the measured 81,329 req/s a `/health` request
costs ~12,296 ns, so a **10-rule walk is 117 ns — 1.0% of a request**. An
index that cut that walk to nothing would save 1%. It cannot be where the
`--firewall` HTTP phase's **-13.3%** comes from.

**That -13.3% is `BuildFacts`, not the walk.** The `none` arm (empty rule set)
answers `Count = 0` and exits before `BuildFacts` at all, while `scan` builds
the facts — 12 `SliceText` calls (path, method, query, host, peer, every
header name and value) and a string concat per header — and then walks a set
that matches nothing. So the honest reading of the three HTTP arms is:

- `none` vs `plain` (-2%) = **the chain and the empty check**
- `scan` vs `none` (-11%) = **`BuildFacts`**, mostly
- the 10-rule walk itself = **117 ns, ~1%**

So the next optimisation here is not an index over rules; it is the facts.
Only worth revisiting the index if a deployment runs hundreds of rules, where
8.6 ns each becomes a multiple of that 117 ns — and even 1,000 rules is 8.6 us
of a 12 us request, which is where it would finally show.

**APPLIED (`10d7b23`) — the facts are gated on the rule set.** Each fact is
built only when a rule reads it (`NeedsPath`, `NeedsQuery`, `NeedsHost`,
`NeedsHeaders`, `NeedsPeerFact`, set at compile). The HTTP effect is NOT
established, and this note does not claim one: a 5-rep run of the same arms
after the change read `scan` 84,356 and `gate` 86,970 against `plain` 82,957
— the arms that must be *below* plain came out above it, which is the noise
again. So the gates are correct and strictly less work, but on this machine
the BuildFacts attribution (-11% of the `scan` arm) is not re-measurable
either. Two of the three HTTP attributions are therefore confidence, not
measurement:

| claim | evidence |
| --- | --- |
| the 10-rule walk is ~1% of a request | **measured** (117 ns of 12,296 ns) |
| `BuildFacts` is the rest of the -13% | arithmetic + the `none` fast path, not re-measured |
| the fact gates reduce it | **not measurable here** (noise) |

What IS measured after the change: the match path is unchanged (`CompiledScaling`
still 8.8-9.7 ns per rule), and a rule set that reads no headers no longer
allocates an array of them — which the `-OOM`-sensitive paths and the leak gate
both care about regardless of the throughput figure.

**No (an FSA / DFA):**

An FSA would compile the *path globs* into a state machine. But `fcPathGlob`
is already 112-180 ns — the same as a plain prefix compare — so the glob is not
where the cost is. A DFA over exact-match conditions is a hash lookup the
discriminator index already gives you. The expensive parts are condition
*parsing* (fixed by pre-parsing) and the per-call *sort* (fixed by sorting
once). **No state machine is warranted.**

## What this means for the TODO

**Phase 1.5, compile the rule set — DONE (`66d074a`).** `TFirewallRuleSet` is
what Phase 3's middleware link must consume, not the raw `TFirewallRuleArray`.
The reference `FirewallEvaluate` stays as the readable definition and the
differential oracle (a test asserts the two agree). The bench
(`examples/firewall_bench.pas`, `make firewall-bench`) is the guard: run it
before and after any change to the match path.

Still open from the list above: parsing the request side once into the facts
(item 4), and the discriminator index (item 5) if a deployment has enough
rules for the scan to show.

## What it costs over HTTP, on the real server (`--firewall`)

Everything above is a microbench — one process, no socket, no TRequest. The
number a deployment pays is measured by the `--firewall` phase in
`scripts/bench_all.sh`: the release server, wrk at c=50, `/health`, one flag
apart. The rules are written by `scripts/fw_rules.sh` into `build/fwbench/`
(they load or the server logs why — a wrong fixture fails the LOAD, it is not
a silent no-op).

| arm | what it is | median req/s (3 reps, 3 s) |
| --- | --- | ---: |
| plain | no chain at all | 81,751 *(reps: 81,751 / 93,853 / 81,639)* |
| none | `--firewall`, empty rule set | 91,957 *(81,770 / 91,957 / 92,023)* |
| scan | `--firewall`, 10 rules, all miss | 75,625 *(75,625 / 75,463 / 77,853)* |
| gate | `--firewall`, 1 rule fires (403) | 73,437 *(- / 73,437 / 72,299)* |

**READ THE `none` ROW AS A WARNING, NOT A RESULT.** It came out *faster* than
`plain`, which is impossible for a chain that adds a link. That is the honest
state of this measurement: the machine's run-to-run spread on ONE binary is
**±13%** (`plain` alone read 81,751 / 93,853 / 81,639), which is WIDER than the
empty-chain effect. So:

- **The 10-rule scan is real.** Every rep of `scan` sits below every rep of
  `plain` (75.5–77.9k against 81.6–93.9k), so a 10-rule walk costs roughly
  **-8 to -10%** of `/health` throughput. That is the ~9 ns/rule scan from the
  microbench finally visible as an HTTP number.
- **The `gate` arm is consistent with it** (73–82k, one rule firing plus a 403
  written instead of a 200 body).
- **The empty-chain cost is NOT measurable here.** Quote no number for it. The
  arm exists and is wired (it is the honest control); the figure needs either a
  quieter machine or more reps (`FW_REPS=N`).

**A SECOND RUN, LATER THE SAME DAY** — the same four arms, medians of three
3 s reps, on the machine as it happened to be then:

| arm | median req/s | reps |
| --- | ---: | --- |
| plain | 90,160 | 91,516 / 80,311 / 90,160 |
| none | 91,400 | 92,183 / 90,565 / 91,400 |
| scan | 70,786 | 70,709 / 75,113 / 70,786 |
| gate | 79,772 | 83,398 / 72,408 / 79,772 |

The same shape, and the same warning: `none` is again level with `plain`, which
it cannot be, so the empty-chain cost stays unquoted. What IS stable across both
runs is the **scan** — 75.6k then 70.8k against a plain baseline of 81.8k then
90.2k, i.e. **-9% and -22%** of `/health`. The direction is certain; the
magnitude is not to two digits, and the honest statement is "a 10-rule walk
costs roughly a tenth of `/health` throughput, more on a loaded machine".

**A THIRD RUN — THE FULL `make bench` AT SCALE=1** (all 13 phases PASS; the
firewall phase took medians of three 5 s reps):

| arm | median req/s | reps |
| --- | ---: | --- |
| plain | 81,329 | 90,634 / 81,329 / 80,504 |
| none | 79,701 | 79,255 / 79,894 / 79,701 |
| scan | 70,484 | 70,484 / 70,016 / 76,194 |
| gate | 75,782 | 80,563 / 75,782 / 70,371 |

     chain (empty set)             -2.0%       1,628 req/s
     10-rule scan (miss)          -13.3%      10,845 req/s
     1-rule gate (fires)           -6.8%       5,547 req/s

**This is the FIRST run where the ordering is sensible** — `none` below `plain`
(-2.0%), and `scan` below `none` below `plain` — which is what a chain that
adds a link should produce. The first two runs had `none` at or above `plain`
and could not be quoted. So the empty-chain cost is now *measurable* at about
**-2%** on a quiet machine, and the two earlier runs say not to trust a single
run for it.

The scan is consistent across all three runs (75.6k → 70.8k → 70.5k against
plain baselines of 81.8k → 90.2k → 81.3k): **-9%, -22%, -13%**. Eight to
twenty per cent of `/health` throughput for ten rules, depending on how loaded
the machine is; that is the number a deployment should plan with.

A phase that reports an impossible ordering has to say so, which is what this
section is — and the third run is what tells you the first two were noise
rather than the effect.

## Reproduce

```
make firewall-bench                 # the three arms, defaults 200k evals
build/release/bin/firewall-bench 200000
make bench SCALE=0.2                # includes the --firewall phase (above)
FW_REPS=5 make bench                # more reps, for the noisy empty-chain arm
```
