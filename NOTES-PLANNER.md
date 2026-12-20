# Planner follow-up notes (design v1.1)

This file records only decisions and implementation constraints for the
planner copy. `NOTES.md` was not changed.

## (a) Shared cohort before convolution

Pools that resolve to the same `CohortKey.EvidenceLookupId` now contribute
one beta-binomial distribution. Their required and extra VM counts are summed
before the posterior is used; different cohort keys are still convolved.
`PoolBufferInput` accepts an optional `CohortKey`, so `MultiPoolBufferCalculator`
also has the required information when used outside `Planner`.

With no explicit cohort key, direct calculator callers fall back to
`region|vmSize`, which matches the `regionSize` default. `Planner` always
passes the class-aware key. The one-cohort S12 result is therefore 132 at
1,000 hosts; 89 has the Python-reference probability
`0.9973803402935761`.

## (b) Release policy and hard limits

`ExaminationPlan.IsFeasible` continues to require `Buffer.MeetsTarget`.
`IsReleased` is separate: PI-51 `warn` can release a below-target plan with a
warning, while `block` cannot. Missing capacity, an indeterminate or late S0,
and configured VM limits remain hard blockers regardless of PI-51.

Each allocation now carries its `PlanLimitViolation` list before
`SelectAllocation`. Violating `maxVmsPerExam` or `maxVmsPerSubscription`
removes an allocation from the feasible ranking. If every candidate violates a
limit, one is retained only as a deterministic diagnostic plan and remains
blocked.

## (c) Allocation ranking

Within the existing P+2 search boundary, ranking is:

1. fewest unassigned places;
2. target reached before target missed;
3. target reached: lowest complete estimated cost;
4. target missed: highest success probability, then lowest complete cost;
5. stable allocation key.

The result therefore cannot prefer a key over a cheaper equal-probability
below-target result.

## (d) Seat-group residual risk

More than one `SeatGroup` adds
`BufferNotCalculatedPerSeatGroup`: the implemented buffer remains one shared
reserve and does not claim the per-seat-group margin required by the open
design assumption A-96. This is a report-only residual risk, not a new
per-group calculation.

## (e) Search-space boundary

The P+2 search itself was intentionally not widened. `AllocateAlternatives`
still uses pool-ID order, reverse cost order, and the rotations of cost order.
The S17b regression test uses five pools and verifies that the A+C-only
combination is not discovered by that bounded search; the test records the
known A-95/F25 boundary rather than calling it a planner defect.

## (f) Cohort key classes and UTC days

PI-69 defaults to 25, 100, 250 and 1,000. `BatchSizeClassRules` maps an actual
batch size to `1-25`, `26-100`, `101-250`, `251-1000`, or `1001+` and validates
custom boundaries as strictly increasing. The class boundary string, not the
nominal batch size, is part of `CohortKey`.

`CohortStatistics` supplied by the CLI has `dayUtc`. `CohortKey.StableId`
includes that date; `EvidenceLookupId` does not. `IndexCohortStatistics`
therefore aggregates all retained days for the matching scope/class and
applies the posterior strength cap only after the sum. A duplicate day/scope/
class row is rejected. Programmatic callers can still construct legacy
undated keys for compatibility, but the CLI requires `dayUtc`.

## (g) `regionSize` naming

`CohortKeyLevel.RegionSize` is the serialized and default name.
`RegionVmSizeBatch` is retained as an enum alias. The CLI accepts
`cohortGranularity: "regionSize"` or `"pool"` and still accepts legacy
`cohortKeyLevel: "regionVmSizeBatch"`. Supplying both forms is rejected.

## (h) PI-49 and PI-50

The buffer model still computes:

- `cap_k = ceil(H × PI-49 / 10,000)` when PI-49 is set;
- `floor_k = ceil(H × PI-50 / 10,000)`;
- adaptive `k = max(floor_k, calculated_k)` with no PI-49;
- adaptive `k = min(cap_k, max(floor_k, calculated_k))` when PI-49 is set.

`floor_k <= cap_k` is validated only when a cap exists. Multi-pool policy
uses the total required host count H, while the probability uses the
cohort-grouped model.

## (i) Dutch CLI text

The human-readable report now uses a fixed Dutch `NumberFormatInfo`: comma as
decimal separator, dot as group separator, and a space before `%`. It says
"batch" and "doelkans"; it does not call invalid K1 data "verlopen". JSON
remains the English camel-case schema with invariant numeric serialization.

## (j) Probe sensitivity

Normal `BufferParameters` still rejects probe weight 1. A caller must set
`sensitivityMode: true`; `rise-plan --sensitivity` enables that mode for both
exam-embedded and parameter-file buffer settings. The Python sensitivity
vector is explicitly named and remains separate from normal acceptance tests.

## Verification artifacts

- `tools/gen_buffer_vectors.py` now writes a Python-derived sensitivity
  vector with `sensitivityMode=true`.
- `PlannerV11RegressionTests.cs` contains independent Python-reference
  constants for shared-cohort probabilities and the v1.1 selection/release
  behavior.
- `tools/gen_expected_plans.ps1` regenerated all sample JSON snapshots.

## Open points

- The per-seat-group buffer calculation remains the F26/A-96 design gap; this
  version only reports it.
- The P+2 allocation boundary remains an accepted A-95/F25 limitation.
- PI-51 warning delivery to an external application remains outside this
  plan-only library; the library reports `isReleased`, `isFeasible`, and the
  warning in the plan.

# Planner v1.1 review round 1

## P1 / G3: target search and real capacity

The root-per-cohort calculation is now only the upper bound for the total
buffer. For two pools, every feasible split of every candidate total is
evaluated. Binary search uses the actual aggregate quota and hard-cap maximum;
the 1,000-place 0/90 case therefore selects k=90, and the 200-place
40/30-failure case selects the independently verified k=53. The constrained
search never relies on a per-pool root-target as an artificial ceiling.

## P2: hard VM and workspace limits

`maxVmsPerExam` and `maxVmsPerSubscription` participate in each candidate
buffer distribution before ranking. The 632/500 1,132-VM case can therefore
not select a subscription attempt count above 600; the same target is
redistributed instead. `maxHostPoolsPerWorkspace` defaults to 400 and blocks
plans such as `maxHostsPerPool=1` with more host pools than a workspace can
contain. A single-pool cap can truncate the buffer and report
`VmLimitExhausted`; it does not emit an already-violating plan.

## P3: timing before ranking

`AllocationEvaluation` now contains S0. A candidate whose start is
indeterminate, late, or outside the remaining L99+S window is removed before
target/cost/preference ranking. A 932.875-second cheap allocation is rejected
when it does not fit, while the 456.875-second alternative is selected.

## P4: numerical equality

Allocation and buffer-composition probability comparisons use a fixed
relative tolerance of `1e-12`. Values differing only by floating-point ULP
noise are ranked by preference/cost, then stable key. The S17b regression
selects AB over BC as the cheaper equal-probability candidate.

## P5: actual batch class

Planning performs a bounded fixed-point pass: the rollout schedule remains
the 25%-of-N plan, but cohort evidence is re-resolved from the maximum actual
batch of places in the resulting plan. The 100-place two-pool sample resolves
to `26-100`, not `1-25`; the evidence row and expected JSON now reflect that.

## P6: historical and current class keys

Named historical class rows (`101-250`, for example) are parsed as durable
keys and are not reinterpreted after a PI-69 boundary change. Numeric rows
are reclassified under the current limits. An old named `101-250` row is
reported as unmatched when current limits make the target class `151-1000`,
while a numeric 250 row resolves to the latter. The CLI never silently mixes
the old and new partitions.

## P7 / G1: canonical VM size and unmatched evidence

VM size uses the same case-insensitive canonical model as region and
subscription, so `Standard_D4s_v5` and `standard_d4s_v5` share a cohort.
Evidence rows that match no K1 pool add
`UnmatchedCohortStatistics` to the residual-risk list. Such a row is never
used accidentally; it is separate from the prior used for an eligible pool.

## P8: truthful warn status

PI-51 warning is emitted only if the plan has no hard blocker. Missing
places, an invalid/late/indeterminate start, missing K1 freshness, VM limits,
or host-pool limits produce `BelowTargetNotReleased`, never
`BelowTargetReleasedWithWarning`. The Dutch text uses the actual
`isReleased` state.

## P9: sensitivity scope and overflow

`--sensitivity` changes only validation of probe weight 1; it no longer
injects a default buffer over the exam's embedded fixed or adaptive policy.
An embedded fixed 3% policy remains 30 VMs even with `--sensitivity`.
Sensitivity evidence additions use checked integer arithmetic before
conversion to the posterior, so a `long` overflow is reported rather than
wrapping.

## P10: duplicate JSON properties

Every JSON object is recursively scanned before deserialization. Duplicate
properties are rejected case-insensitively at every nesting level, including
`restricted`/`Restricted`, with the full JSON field path.

## P11: fixed count

`BufferParameters` supports an additive `fixedExtraVms` input. Fixed mode is
valid with either a basis-point percentage or a count, never both. The fixed
count is independent of the adaptive floor, so `fixedExtraVms: 0` is valid.
The CLI exposes the `fixedExtraVms` JSON field.

## P12: cohort-consistent start buffer

`StartExtraVms` now runs the same no-data cohort grouping and constrained
composition search as the plan. The independent two-region samples report 89
and 423 instead of the old single-cohort 132 and 639.

## G2: K1 validity

`planningTimeUtc` is mandatory for release. Without it the planner produces
an explicitly blocked diagnostic with `K1FreshnessTimeMissing`; it no longer
treats an unclocked K1 answer as valid. With a clock, stale rows remain
excluded through `K1AnswerExpired`.

## G4: preferred pools

`PlannerParameters.PreferredPools` and CLI `preferredPools` accept an ordered
list of pool stable IDs or subscription IDs. The list precedes cost only
after unassigned-place and target gates; it cannot rescue a below-target
preferred composition. The selection rule and list are included in plan
decisions.

# Planner v1.1 review round 2

## Z1: probability by actual batch class

A cohort class is derived from the required host count of the complete
tranche, after the base allocation and before buffer VMs are added. Buffer
VMs inherit the class of the tranche to which they are released. All segments
with the same region, VM size, class, and configured granularity are one
beta-binomial distribution; different classes are convolved. This preserves
a single cohort for normal 250-host batches while treating 26+25+25+25 as two
classes. The fixed-point pass blocks a plan by throwing if the representative
class does not converge.

The convolution remains log-scaled: every PMF and convolution step is
normalized by its logarithmic maximum before linear multiplication, avoiding
underflow without the per-term logarithm cost of the earlier implementation.

## Z2: spread from the actual batch schedule

The aggregate throughput estimate supplies batch release offsets. S is then
the latest release offset plus that tranche's own token-bucket duration with a
full refill allowance at release. The final S, S0, and cost use this completion
time. At a fixed target buffer total, all two-pool distributions are also
ranked for start-time feasibility before cost, so a cheaper but late
distribution cannot suppress a viable balanced one.

## Z3: AVD host-pool platform limit

`maxHostPoolsPerWorkspace` is accepted only in 1..400. The buffer-search upper
bound is checked for a constructible composition before it is used; host-pool
capacity in partially filled pools and genuinely remaining host pools is
counted, but infeasible aggregate capacity is not allowed to make
`BestComposition` fail.

## Z4: admission caps and subscription identity

Base places are reduced to the remaining exam and subscription VM capacities
as they are assigned, before buffer calculation. A parseable subscription
GUID is canonicalized to its lower-case dashed `D` form, including the
subscription part of a preferred stable pool ID. Hyphenated and compact forms
therefore share one cap and one grouping key.

## Z5 / Z1G: target, preference, amount, cost

The retained P+2 orders are always pool-ID, reverse cost, and rotations of
ascending cost; a preference list does not create or replace those
compositions. Candidate selection first compares unassigned places and raw
target status. Among equal target outcomes it compares each listed pool's
allocated place amount in list order, then the complete cost and stable key.
Thus 800 places in the first listed pool beats 200 before cost, while any
below-target preferred composition still loses to a target-reaching one.
The Dutch explanation reports this ordering and is not an English assertion
that the list won a particular comparison.

## Z6: calculated mode uses real capacity

For `calculated` and uncapped `adaptive`, the reported and selected total is
the smallest result of the capacity-constrained target search. The old
root-target value remains only an initial theoretical upper when a constrained
search must expand; it is not used as the result if a 0/90 split requires 90.

## Z7: raw target before tolerance

Target membership is decided directly with `probability >= target` before the
`1e-12` numerical comparison tolerance. A 0.998629702969105 composition below
the supplied 0.998629702969370 target can therefore not beat the
0.998629702969689 composition merely because their probabilities are close.

## Z8: fixed-count overflow

Planner capacity clamping occurs before `CalculateProbability`; a
`fixedExtraVms=long.MaxValue` is reduced to the feasible exam/subscription
capacity consistently for one and many pools. Direct BCL policy calls reject
an unrepresentable `requiredVms + extraVms` with an
`ArgumentOutOfRangeException` instead of leaking checked-overflow behavior.

# Planner v1.1 review round 3

## W1: PI-69 classes use places, probability uses hosts

A tranche cohort class is computed from the sum of its assigned places.
The beta-binomial inputs continue to use required and extra host attempts.
Consequently a 50-place tranche on 25 hosts resolves `26-100`, while uneven
tranche sizes can produce more than one cohort even when all required hosts
would otherwise fit the same host-count class. Class-specific evidence is
resolved again per tranche before convolution.

The assumption is that PI-69 names rollout batch size in the same place unit
used by `batchSizeFraction` and `PlannedBatch.PlannedPlaces`, not in K2's
internal host-attempt unit.

## W2: shared token buckets and queues

The schedule simulator keeps an independent state for each
operation/scope bucket: ARM by subscription, Network by subscription/region,
and Compute PUT/UPDATE by subscription/region. State includes available
burst tokens, refill rate, pending calls, and last arrival. A later batch
does not reset the bucket or discard work queued by an earlier batch.

S is the latest of aggregate throughput time and every queue's completion.
The reported `BindingLimit` names the queue whose tracked completion wins;
the aggregate bucket list remains the deterministic §7.1 throughput model.
The 208/340-VM reviewer schedule completes at 460.718 seconds, and an idle
bucket that refills fully retains the inverse 167.5-second boundary.

## W3: failed waterfill strategy does not remove other strategies

Each of the five fixed waterfill strategies is attempted independently.
An `InvalidOperationException` from a strategy that cannot take the next VM
is recorded only by omitting that composition; the other capacity, equal,
cost, and posterior strategies still run. A target is accepted only if one
of the surviving compositions satisfies the hard exam, subscription, and
host-pool limits.

For the 100/100/100-host case with spare capacity 1/100/0 and one remaining
host pool, the capacity strategy places all 43 extras in the middle pool.
If every strategy fails, the plan remains below target and blocked under
`belowTargetAction=block`.

## W4: start-time feasibility participates in target search

After the probability minimum is found, an active planning clock and L99
search for a composition that both reaches the target and fits S0. The
search first rejects an allocation whose zero-buffer base already misses
S0, then evaluates successive constructible totals. The W4 53-extra
composition takes 115.134881 s; k=55 with 7/48 takes 109.5 s and is selected
for a 110-second window. At 116 seconds k=53 remains the minimum.

To keep one diagnostic allocation polynomial, this forward pass is bounded
at 256 extra totals. If no start-feasible composition is found in that
window, the original probability minimum is retained and the plan is
conservatively blocked by S0; this may miss a farther feasible reallocation
but cannot release an optimistic plan.

## W5: minimum pool count reserves hosts

Base allocation reserves one actual host slot in future candidates for every
pool still needed to satisfy `minPools`. This reserve participates in both
the exam-wide VM cap and the current subscription cap, while the original
one-place reserve remains for place accounting.

With 1,000 places at four per host and 250 exam VMs, the first pool is
therefore limited to 996 places/249 hosts and the second receives 4/1.
With only 249 VMs, the resulting four places remain explicitly unassigned
rather than being silently under-provisioned.

## W6: fixed-count diagnostics are clamped and bounded

Planner diagnostics evaluate a fixed count after clamping it to actual
capacity. `long.MaxValue-100` at a 150-VM exam cap therefore becomes 50
before any posterior, CDF, or single-pool policy result is calculated.

Direct BCL calls remain useful outside the planner, but beta-binomial CDF
evaluation rejects thresholds above 1,000,000 terms. Zero-required-host
calls still return probability 1 before that iteration limit. This
prevents an essentially infinite recurrence without changing ordinary
planner and golden-vector ranges.
