# B1a implementation notes

- **D-023 supersedes the 10% default.** The design decision in TD-12 and §5.5
  makes `start_k` equal to the calculated no-data buffer. The reference Python
  module still has `DEFAULT_START_BASIS_POINTS = 1000`, so its `policy_buffer`
  and appendix M1 selected-buffer column represent the earlier 10% cap
  (VB-08). `BufferParameters.Default` therefore uses a calculated start
  (`StartBasisPoints == null`). The 10% mode remains available only as an
  explicit basis-point override for fixed-policy or parity use. The M1
  *calculated* columns, M3 and M6 agree with D-023; no expected values were
  changed to conceal the 10% policy discrepancy.
- **Percentage arithmetic rounds upward exactly.** Percentages are integer
  basis points and use quotient/remainder arithmetic to compute
  `ceil(N * basisPoints / 10_000)` without floating-point rounding or overflow
  in the multiplication. For the calculated D-023 start, the resulting VM
  count `k` is used directly rather than converted back to basis points.
- **`requiredVms` is the required VM/host count.** If an image or host serves
  multiple examination places, the caller converts places to required hosts
  before invoking the policy. The buffer is always a count of additional VMs.
- **Evidence counts first attempts only.** `BufferEvidence` has no replacement
  count. Probe attempts and probe failures are each multiplied by
  `ProbeWeight`; first attempts have weight 1. The posterior is capped after
  observations are added, as in appendix B.
- **Boundary interpretation.** A proper beta prior and a predictive target
  require `0 < q0 < 1` and `0 < target < 1`; boundary values are rejected
  instead of creating degenerate beta shapes. `N = 0` returns `k = 0` and
  probability 1. `k = 0` is supported. Counts use `long`, and basis-point
  arithmetic avoids intermediate overflow.
- **Reported distance.** `DistanceToTarget` is the signed
  `success probability - target probability`; a non-negative value means that
  the target is met.

# B1b implementation notes

- **`PoolCapacityAnswer.FreeQuotaVCpus` is an exclusive K1 capacity value.**
  K1 remains responsible for not double-counting regional and family quotas;
  the planner does not add independently reported shared vCPU budgets. This
  keeps FR-K1-01's accounting rule outside the pure K2 allocation step.
- **`maxPoolShare` is relaxed only when one eligible pool exists.** With two or
  more eligible pools, the share is a hard ceiling. With no alternative, using
  the sole pool is the only way to preserve the B1a single-pool result; the
  reduced zone/region/subscription coverage is still reported under NFR-K-03.
- **A cohort batch class is `ceil(N × batchSizeFraction)` places.** The class
  is stable for the plan and uses the place count even when several places use
  one host. Pool-level keys add subscription and zone to the region, VM size
  and batch class from §5.2. A missing key means `BufferEvidence.None`.
- **Hosts round upward independently per assigned pool.** A fractional
  `placesPerHost` tail therefore creates an explicit extra host in that pool;
  this conservative treatment avoids assigning one host across pools. The
  top-level requirement remains `ceil(N / placesPerHost)`.
- **The multi-pool result uses an exhaustive composition search.** Pools are
  sorted by stable key, all feasible extra-VM distributions for a candidate
  total `k` are evaluated with a log-space beta-binomial convolution, and
  equal probabilities choose the lexicographically first stable composition.
  Binary search then finds the smallest `k`; at exhausted capacity the
  highest-probability composition is retained.
- **Throughput buckets follow the §7.1 arithmetic.** ARM and Compute use the
  documented initial bucket; Network is the five-minute request count divided
  by the 80% throughput rate. All three are evaluated in parallel and the
  largest time is S.
- **S0 includes explicit headroom only because PI-46 is an extra lead-time.**
  The default remains zero, so the stated formula is
  `D - (prebuffer + L99 + S)`. A parameter-file prebuffer overrides the exam
  snapshot. Without `l99Seconds`, S0 and complete VM-hours remain `null`.
- **Variable non-VM costs default to zero.** The design names replica storage,
  probes and engine work but does not fix prices. Samples can provide explicit
  USD amounts; VM costs are always calculated from each K1 price, source and
  timestamp.
- **Purity and freshness are input-driven.** Planning never reads the system
  clock. A K1 expiration gate is applied only when `planningTimeUtc` is supplied,
  making the same serialized input byte-stable.
- **Uncovered common failures assume one tenant and one exam image.** Those
  risks are always listed, while region and subscription risks are listed only
  when the selected pools share that scope. Zone grouping includes subscription
  so equal logical zone numbers across subscriptions are never treated as
  physically equivalent.

# B1b-fix

- **D-023 is an uncapped adaptive policy unless an operator sets PI-49.**
  The B1a and multi-pool paths now implement
  `adaptive k = max(floor_k, calculated_k)` when `StartBasisPoints == null`.
  A configured `StartBasisPoints` is the only upper bound:
  `k = min(start_k, max(floor_k, calculated_k))`. `FixedPercentage` remains
  a separate fixed policy and `Calculated` selects the probability-derived
  minimum without the floor. Thus worse evidence can increase 1,000 hosts
  from 132 to 173 VMs; the 10% reference behavior is not the D-023 default.
- **The Python model and golden vectors expose the policy families
  explicitly.** `RISE-K-BUFFER-MODEL-v2.0.py` still carries the older VB-08
  default of 1,000 basis points. The generator therefore derives D-023 values
  itself and gives separate, named `d023`, `calculated`,
  `legacy-adaptive-10-percent`, and `fixed-10-percent` groups. The calculated
  columns remain direct parity with the Python reference.
- **Multi-pool search is polynomial and bounded.** Base allocations consider
  the cost order, stable-key order, reverse cost order, and every cyclic
  rotation, so a failed cheapest pair can be replaced by a later pair. For a
  target buffer, two pools evaluate the `k + 1` bounded splits. Three or more
  pools evaluate a fixed set of deterministic waterfills (equal, required-host,
  spare-capacity, cost, and inverse-failure-rate). Beta-binomial PMFs are
  convolved in log space; binary search finds the first target total within
  this candidate family. This is polynomial in pool count and buffer size
  rather than exponential in the number of pools. The 1,000/3-pool and
  5,000/4-pool scale cases complete in a few seconds. The exact symmetric
  sample minima (89 and 423) remain pinned by independent SciPy tests.
- **Probability takes precedence at the minimal buffer total; cost breaks
  equal choices.** At a candidate `k`, the composition with the highest
  success probability is chosen; equal probability is resolved by extra-VM
  cost and the stable composition key. Across complete base allocations that
  meet the target, the lower total modeled cost wins. This preserves the
  44/45 and 211/212 sample distributions and still compares feasible
  alternatives by target and cost.
- **Below-target causes are distinct.** `QuotaExhausted` means an eligible
  VM quota cap is active; `BufferCapBinds` means an operator-supplied PI-49
  upper bound is active even though quota remains; and
  `TargetProbabilityUnachievable` is used for a fixed or calculated policy
  composition that cannot reach the target. This prevents a policy cap from
  being misreported as quota exhaustion.
- **K1 keys are canonical at model construction.** Subscription IDs are
  lower-cased and trimmed; region names are lower-cased with all whitespace
  removed. Cohort keys use the same normalization. Pool, cohort, evidence,
  throughput, coverage and eligibility comparisons therefore cannot split
  one subscription or region merely because of casing.
- **Share arithmetic uses an exact decimal.** JSON stores `maxPoolShare` as a
  decimal and passes it alongside the public double representation; direct
  callers fall back to the double's round-tripping decimal string. Therefore
  `0.49999999999999994` floors to 49 for 100 places instead of being rounded to
  50. The plan reports the unassigned remainder explicitly.
- **Timing is explicit and fail-visible.** L99 is treated as a supplied
  measurement and labeled `GEMETEN`; S remains a design calculation. Checked
  arithmetic and range-safe `DateTimeOffset` handling turn overflow into a
  plan risk instead of an exception or a start after D. With
  `planningTimeUtc`, a start before planning time or less than L99 + S to D
  is marked `InsufficientLeadTime` and the plan is infeasible.
- **AVD and admission ceilings are enforced as plan constraints.**
  `maxHostsPerPool` is accepted only up to the documented AVD platform limit
  of 10,000. TD-20's `maxVmsPerExam` and `maxVmsPerSubscription` are optional
  because the design does not choose institution-specific values; when set,
  overruns produce blocking `PlanLimitViolation` entries. Defaults are not
  invented.
- **Host tranches preserve place coverage.** VM counts are distributed over
  tranches from host allocations, place counts are bounded by the host
  capacity in each tranche, and buffer attempts are appended in the final
  tranche so B1c-i maps required-seat and buffer-seat batch sequences
  correctly. Release offsets never exceed S. B1c-i files were not changed.
- **JSON input is strict and model output is canonical.** Unknown nested
  fields and missing K1 booleans are rejected; null list entries are reported
  by field path. Region, equivalence-class and seat-group lists are sorted at
  the model boundary. All planner-generated numeric strings and the Dutch
  text formatter use invariant culture.
- **Residual risk has two independent coverage views.** Assigned-place
  coverage shows what the chosen pools carry; entitlement coverage shows the
  K1 right outside the largest domain. `EngineFailureBeyondHeadroom` is shown
  for every headroom value and states the configured duration. Seat-group
  allocations are reported per selected pool.
- **Independent oracle values are retained next to snapshots.**
  `IndependentOracleTests.cs` computes the 89/423 beta-binomial minima,
  456.875/2,353-second multi-subscription spreads, 970.5/4,914.125-second
  §7.1 columns, 7.921/3.794-minute columns, and
  `08:07:23.125Z` start from formulas and SciPy-derived constants rather than
  from `expected.json`. `tools\gen_expected_plans.ps1` is the checked-in
  deterministic snapshot generator; it is separate from those oracle tests.

# B1c-i implementation notes

- **B1c-i is a single-cell, single-executor pure decision core.** No owner
  tags, cross-cell claims, heartbeat, standby, failover, Graph or Azure I/O are
  modeled. `Seat.Version` is the monotonic integer token intended for a future
  ETag-backed conditional store update (FR-K2-05).
- **Attempt names are immutable and encoded entirely as ASCII.** The VM, NIC
  and disk names use a ten-character base-36 SHA-256-derived exam/role code,
  a five-digit seat, and a one-digit attempt. The Windows computer name is
  `r` + the ten-character code + three base-36 seat digits + one attempt
  digit (15 characters). SHA collisions are astronomically unlikely but not a
  mathematical proof; the exhaustive roster test covers the required 10,000
  places and attempt range, plus a 10,000-exam sample. A future persistence
  layer should still reject a discovered unique-name collision rather than
  reuse a name (FR-K2-06/09).
- **A failed attempt is retained as cleanup intent.** `Seat.PendingCleanup`
  preserves the old `SeatResourceNames` and pool, while the next attempt gets
  attempt + 1 and a different deterministic name. A late observation wins:
  the old resources are adopted before any cleanup or duplicate create. Not so
  for an attempt whose VM was thrown away as a host (join, registration, health
  check, probe, first start, restart or enforcement failed): that VM is only
  cleaned up. Adopting it again undid the replacement in a live run.
- **A 429/5xx/timeout retries the same deterministic `PUT` after backoff.**
  The seat history records those idempotent retries so `maxRetries` still
  bounds the work. Exhaustion advances the ladder; a late VM observation is
  adopted before the retry. If an older attempt succeeds after a replacement
  already started, the replacement's resources are moved into cleanup before
  the old attempt is adopted. A ready current attempt is never displaced by an
  old late success.
- **Unknown errors are replaced elsewhere and reported.** They map to
  `FailureKind.Unknown`. They are never retried under the same name. With
  `ReplaceUnknownFailures` (default true) the seat gets a new attempt in another
  pool (size, zone or region) and a person is told (`check-cause`); with false
  the ladder ends at the human-notification step. A live refusal whose real code
  was hidden left an exam place empty. Allocation failures are initially
  transient for step 1; explicit zonal/overconstrained variants move directly to
  their narrower permanent scope. This maps the ladder to Azure's documented
  "retry, resize, zone/region" guidance.
- **A failure without a reason is looked up.** The resource group VM list shows
  a refused VM as failed without its cause (`ProvisioningFailed`). The tick then
  reads the create operation, and ARM puts the real code, for example
  `ZonalAllocationFailed`, in `error.details` under a wrapper such as
  `ResourceOperationFailure`.
- **Backoff defaults are implementation choices because §5.6 specifies a
  bounded deterministic retry but no base/cap.** `base=2s`, `cap=300s`,
  20% symmetric jitter are used. The jitter is SplitMix64-style from caller
  input (`seed`, retry index), so no `Random` or global state is involved.
  `Retry-After` always wins when longer. The design should replace the values
  only through `BackoffParameters`.
- **Eligibility and equivalence are represented separately.** Every ladder
  candidate must satisfy the K1 flags already exposed by
  `PoolCapacityAnswer`; VM-size fallback is constrained to the failed pool's
  equivalence class unless `mixingAllowed=true`, in which case candidates must
  still be in the exam's supplied class set. Region, image, subnet and
  residency filters remain mandatory (FR-K6-01/02).
- **`maxRetries` counts retries in the same pool.** Prior attempts are carried
  in immutable `Seat.AttemptHistory`; once exhausted, the ladder advances.
  The hard attempt number remains 1..9, matching the one-digit naming format.
- **The governor begins empty, even if Azure's documented steady-state bucket
  is full.** It refills at 80% and reserves 5% of the *80% bucket* for
  owner/heartbeat calls. ARM read/write/delete buckets are keyed by
  subscription and operation kind; Network and Compute add region and keep
  Compute Put/Update/Delete categories separate. Azure-reported remaining
  values cap the effective 80% bucket; a 429 blocks the bucket until
  `Retry-After`.
- **Governor call accounting for a direct create uses the current §5.7/TD-06
  model:** 7 ARM writes, 1 Network write/delete, 1 Compute Put VM, and 4
  Compute Update VM. Cleanup currently models 3 ARM deletes, 1 Network delete,
  and 1 Compute Delete VM. These are pure costs for `Reconciler`, not Azure
  calls.
- **Batch release is an event/action, not an implicit side effect.** The
  deterministic reconciler orders by plan release time and sequence, releases
  only eligible tranches, and blocks later tranches for a failed pool
  (FR-K2-03). A per-tick action count is a hard bound; unscheduled work remains
  in state for the next tick.
- **`avd.enabled` defaults to `true`.** `false` is an explicit L1/simulator mode
  in `ReconcileParameters`: a running/provisioned VM is adopted as `Ready`
  without AVD or probe observations.
- **Ready protection is enforced by the state machine.** `Ready` cannot become
  `Failed`; observed loss first becomes `Degraded`, with a configurable recovery
  window, and only then can the ladder replace it. A `Degraded` host whose
  current evidence returns goes back to `Ready` (see below).
  Cleanup/deletion is never emitted for a `Ready` seat because another seat
  failed (FR-K2-07).
- **Shortage is measured in places, not VM rows.** Reconciler multiplies ready
  examination VMs by `placesPerHost`; this preserves the planner's host/seat
  distinction while the B1c name registry remains one record per VM attempt.

## Microsoft Learn sources used for failure classification

- `AllocationFailed`, `ZonalAllocationFailed`, `OverconstrainedAllocationRequest`
  and their zone/SKU/constraint variants:
  <https://learn.microsoft.com/en-us/troubleshoot/azure/azure-kubernetes/error-codes/zonalallocation-allocationfailed-error>
  and
  <https://learn.microsoft.com/en-us/troubleshoot/azure/virtual-machines/windows/allocation-failure>
  (retry later or change size/zone/region; overconstraint is tied to VM
  size/zone/network/disk constraints).
- `SkuNotAvailable` and wrapper `InvalidTemplateDeployment` plus the
  "requested size is currently not available" message:
  <https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/error-sku-not-available>.
- `QuotaExceeded`, `OperationNotAllowed` when the message mentions quota, and
  regional/family-core quota wording:
  <https://learn.microsoft.com/en-us/troubleshoot/azure/virtual-machine-scale-sets/scaling/virtual-machine-scale-sets-quota-exceeded>
  and
  <https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/common-deployment-errors>.
- `RequestDisallowedByPolicy`:
  <https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/common-deployment-errors>
  (also the linked policy-specific article).
- 429, `Retry-After`, ARM operation buckets, and
  `x-ms-ratelimit-remaining-subscription-{reads,writes,deletes}`:
  <https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/request-limits-and-throttling>.
- Network 1,000 write/delete per 5 minutes and Compute 1,500 bucket / 500 per
  minute for separate Put VM and Update VM categories:
  the ARM throttling page above and
  <https://learn.microsoft.com/en-us/azure/virtual-machines/compute-throttling-limits>.

# B1c-i-fix

This section supersedes contradictory B1c-i notes where the review fix
changes the implementation (classification scope, create costs, state
matrix, cleanup, tranche and governor semantics).

- **The §5.4 matrix is the only transition API.** `SeatStateMachine` permits
  18 edges: the 17 of the design table and `Degraded` -> `Ready` (recovery).
  `Degraded` can only progress to `Ready` or `Failed`, and `Failed` can only
  become `Planned` (through a new issued attempt) or `Abandoned`. Late
  observations use explicit `Adopt` operations and can never replace a `Ready`
  current attempt. The AVD-off simulator path uses the same explicit operation,
  not a generic state-machine jump.
- **Attempt identity is monotonic.** `Seat.HighestAttemptIssued` is independent
  of the active attempt. If an older late success is adopted, the next new
  attempt still uses `HighestAttemptIssued + 1`, so names are never reissued.
- **Create crash points are explicit.** `BeforeCreate` is persisted by a
  `ClaimCreate` action; a later governor-admitted action performs the
  idempotent PUT and records `CreateSubmitted`. `RetriesExecuted` counts only
  performed retry PUTs, not observations or repeated 429 responses.
- **Cleanup intent remains until both deletion proofs exist.** A timeout/429/5xx
  replacement records an `UncertainOutcome`; it is not deleted from an absent
  observation. A confirmed terminal failure or duplicate late success permits
  VM cleanup, followed separately by identity cleanup. Intent remains until an
  explicit identity deletion confirmation.
- **An identity gateway that removes nothing never yields a deletion claim.**
  With `IIdentityGateway.RemovesDevices` false (today's Azure adapter), the
  intent ends once VM deletion is confirmed, the event says the Entra device,
  if any, is left for a person, and no identity delete is ever called.
- **Exam-code reservation is collision-aware but not yet durable.**
  `ExamCodeRegistry.Allocate` derives the first free code from an immutable
  assignment set, and rejects duplicate exam/role and duplicate code
  ownership. Tenant-wide durable/conditional reservation is deliberately a
  later persistence concern; `NamingPolicy.ForAllocatedCode` is the API that
  consumes an assigned code.
- **Failure evidence is preserved.** `Seat` stores the full
  `FailureClassification`: reason, kind, scope, retry policy, rule and original
  signal. Known Azure codes precede message text. Unknown failures use
  `FailureReason.UnknownFailure`; authorization has its own known class.
  Probe/join/agent/health failures are seat-scoped and do not block later
  tranches.
- **Step 1 is same-name only and limited to 429, 5xx and timeout.**
  `AllocationFailed` goes to another zone; overconstrained and regional SKU
  refusals skip a same-region zone retry. Conflicting duplicate K1 keys throw.
  Candidate pools require entitlement, allowed region, freshness, equivalence
  and an unblocked state. The source equivalence class comes from the seat or
  the full pool catalog, including an ineligible source.
- **Backoff is bounded before and after jitter.** Its exponent is the executed
  retry count. A supplied `Retry-After` is honored directly as a server
  directive; local exponential overflow and post-jitter cap overflow are
  prevented.
- **Ready evidence is current evidence.** With AVD enabled, Ready requires a
  running VM, ready session host, successful probe and an explicit drain
  read-back. Missing, failed or stale evidence becomes `Degraded`. While AVD
  reports a host ready, a failed or running VM operation does not count against
  it as long as the VM exists (`keepAvailableHosts`, default true). A `Degraded`
  host goes back to `Ready` when its evidence is current again, also when the
  recovery window has just passed (`recoverDegradedHosts`, default true). The
  design table has no such edge; without it a healthy exam host is deleted and
  rebuilt, which costs a place for the whole rebuild time. Without current
  evidence it becomes `Failed` after the window, unless AVD reports user
  sessions on it: then it stays and a person is asked to sign the users out
  (`keepHostsWithSessions`, default true). That also covers a late success of an
  earlier attempt, which does not displace such a host, nor one that could not
  be read this tick. The core window is 120 s (design);
  the host waits 10 minutes (`degradedMinutes`). In a live run hosts lost their
  health checks 6 minutes after they were ready; the cause is not proven, so the
  host gives them time before it replaces them.
  The B1c-i evidence-age default is 60 seconds because the design fixes no
  numeric K3 evidence TTL; it is an L1 parameter, not an Azure timing claim.
  With host steps a host with only non-fatal failed checks is ready too, see
  `# Host steps (runner)`.
- **Governor feedback is conservative.** Azure-reported remaining space can
  lower local balance to `min(local, reported, 80% cap)`, but cannot refill an
  empty restarted bucket. `Retry-After` blocks the matching bucket and keeps
  the longest deadline. One response names the maximum wait across all
  requested buckets; impossible requests return `CanEverSucceed=false` and no
  retry time. Clock rollback is ignored per bucket.
- **Network has a rolling five-minute ledger as well as tokens.** ARM is keyed
  by canonical subscription and operation; Network/Compute add canonical
  region. At 80%, regular Network work has 760 calls plus the 40-call
  owner/heartbeat reserve in each rolling 300-second window.
- **Direct-create call costs are explicit and are not called “complete.”**
  This pure model uses 2 ARM reads, 7 ARM writes, 1 ARM delete, 1 Network
  write/delete, 1 Compute Put VM and 4 Compute Update VM calls. Cleanup uses 1
  ARM delete, 1 Network delete and 1 Compute delete. It does not execute or
  claim to model every future Azure/AVD adapter call.
- **Tick accounting is separate from concurrency.** PI-53's
  `tickBudgetSeconds` defaults to 25 while `maxActionsPerTick` remains the
  §5.3 action/concurrency cap. Configurable L1 durations are: local 0.01 s,
  observe 1 s, create 2 s, delete 2 s, identity delete 0.25 s, K1 refresh 1 s,
  human notification 0.01 s. These are scheduling assumptions, not measured
  Azure latency.
- **Tranches are sequential.** Without `ReleaseAtUtc`, a release offset is a
  delay from the previous tranche's release. A later tranche waits for all
  prior seats to be evaluated and for fresh K1/K6; a failed pool remains
  blocked until an explicit pool decision changes it. Region outage shifts
  only unreleased Planned work and preserves Ready seats. With host steps the
  meaning of "evaluated" differs, see `# Host steps (runner)`.
- **Replan uses coverage, not only the failed row.** Ready plus in-flight
  examination VM capacity is multiplied by `placesPerHost`; a zero shortage
  becomes a handled replan/abandon result. A positive seat-scoped shortage may
  create a new same-pool attempt; otherwise the result is the permitted
  ladder step or an explicit human action.
- **FR-K6-05/06 are explicit.** `ReconcileRiskSignal` triggers a human alert
  below its threshold; `RegionOutageSignal` drives region movement. Human
  actions carry options, cost, remaining time and probability context.
  Crossing PI-14 produces `RequestOperatorDecision` before an extra attempt.
- **Public API additions in this fix are recorded.** They include
  `HighestAttemptIssued`, operation/cleanup phases, `ExamCodeRegistry`,
  `FailureScope`, full failure evidence on Seat/event, regional outage and K6
  pool decisions, risk/human notification, action timing and governor
  window-entry state. `ReconcileEvent.Failure` now carries the full
  classification because replaying only a reason loses scope and retry
  semantics.
- **No B1a/B1b source file was changed for B1c-i-fix.**

# B1c-ii-0

- **The B1c-ii-0 scope stops at ports, TickRunner and test implementations.**
  No `Rise.Core.Simulation`, `ExamSimulation`, scenario definitions or
  `rise-sim` code was added. Those are explicitly deferred to the next build.
- **Two IClock contracts coexist for compatibility.** `Rise.Core.IClock`
  remains the synchronous clock used by the existing stateful `Governor`.
  `Rise.Core.Ports.IClock` is the Task-based runtime port. `VirtualClock`
  implements both so existing governor tests and TickRunner use one monotone
  source.
- **The smallest readiness split is three narrow ports.** `IAvdGateway`
  observes session-host/drain evidence, `IProbeGateway` observes the in-guest
  proof and `IIdentityGateway` observes device registration/group membership
  and deletes identity objects. With
  `avd.enabled=false`, the Reconciler still requires the probe to be
  successful, matching "VM running and probe succeeded".
- **Gateway outcomes are intentionally lossless.** `PortCallResult<T>` carries
  original Azure code, HTTP status, Retry-After, ARM remaining headers and
  actual governor call costs. Adapters return protocol failures; they do not
  map them to core enums themselves.
- **TickRunner trusts the pure governor permit.** `Reconciler.Decide` already
  consumes an action's declared call costs and omits a denied action. The
  runtime then claims the output Seat on `Version`; it does not debit the same
  request twice. Azure response feedback only tightens the balance and applies
  Retry-After.
- **A claim is committed before an external call.** The create/delete state and
  operation phase are stored first. A late response/crash can therefore be
  recovered by name/operation observation. A version conflict skips the whole
  action and its Seat events.
- **Only-local Seat actions in one decision are claimed at their final state.**
  This avoids reconstructing intermediate `MarkFailed` plus `Replace` rows.
  Each external gateway action still has its own conditional claim and is
  never called without one.
- **Identity IDs are explicit Seat fields.** `AvdSessionHostObjectId` and
  `IdentityObjectId` are added alongside `OperationReference`. The identity
  adapter may discover an ID by controlled name lookup, but delete requests
  require the exact stored object-ID.
- **Tick duration is measured by the clock port, not wall time.**
  `TickRunnerOptions.TickBudget` defaults to 25 seconds. The pure action model
  still has its own PI-53 estimate; the runtime stops scheduling additional
  work once the measured clock reaches the hard runtime budget.
- **Concurrency is bounded by task scheduling, not by extra state models.**
  One call is a serial deterministic path; four/32 use independent Seat groups
  and conditional claims. The tests compare complete Seat output, not arrival
  order, for concurrency 1 and 4.
- **`InMemorySeatStore` changes only its own locked dictionaries.** It has real
  exact-Version semantics and separate decision-state persistence, but is not
  durable storage and makes no cross-cell/owner claims.
- **Port XML comments and `PORTS.md` are normative for the first Azure adapter
  build.** Event writes are expected to be idempotent; identity deletes never
  use a name as deletion authority.

# B1c-i-fix-2

- **Cleanup identity is canonical and proof-gated.** `SeatResourceNames`
  supplies a canonical ID independent of a legacy omitted pool. Active Ready
  resources cannot be queued as cleanup. `Releasing` with no cleanup intent is
  not `Released`; the final Releasing→Released transition is emitted only
  from confirmed identity deletion of the last VM-linked cleanup intent.
- **Adoption is bounded by both source state and cleanup phase.** `Adopt` and
  `AdoptPreviousAttempt` reject Ready, terminal and cleanup states. A resource
  with `VmDeleteSubmitted`, identity-pending or identity-submitted cleanup
  cannot be adopted; an in-flight DELETE therefore cannot be turned into a
  successful current attempt by a late `Running` observation.
- **Evidence timestamps and drain direction are separate.** Registration/AVD,
  probe and identity evidence carry their own UTC timestamps. Missing evidence
  time is not current. `Ready` requires identity/group membership, a
  successful probe, session-host readiness and a read-back of drain mode
  **off**. Registration/probing requires a read-back of drain mode **on**.
  Registration and probe deadlines are checked before a running VM can
  advance.
- **Pool use is checked at release and immediately before PUT.** The checks
  cover entitlement, policy, restriction, quota count, fresh K1, image,
  subnet, residency, allowed region and equivalence class. A stale answer
  requests refresh; an explicit refusal produces the corresponding terminal
  classification and no gateway create.
- **Only an active region-outage signal moves work between regions.** A
  pool/zone quota, policy or SKU refusal blocks only its represented scope.
  Same-region healthy pools remain; any shift still uses the exam's
  `AllowedRegions`.
- **Retries are reclassified.** A permanent error observed while
  `RetryScheduled` stops the retry. A 429 applies `Retry-After` to the governor
  even when `maxRetries=0`; only an absent/permitted transient fault can cause
  the next same-name PUT.
- **Tranche release uses one anchor and explicit dispositions.**
  `ReconcileBatchRelease.Disposition` distinguishes Released from Skipped.
  A blocked pool batch is skipped once with the tranche's existing anchor;
  healthy pool batches are not held by it. Relative offsets use
  `currentOffset - previousOffset`, never a cumulative offset added again.
- **The ladder no longer uses a silent Abandoned fallback.** Step 3 stays in
  the source equivalence class even when general mixing is allowed. Attempt 9
  disables only new-attempt steps, so the buffer can still be used. With no
  permitted replacement/replan, the result is step 8/human notification.
  A human-notification action cannot evict a failure without being recorded:
  the Seat stays Failed for replay if the action cannot fit the tick.
- **Exam-code reservations are carried by every attempt and stored state.**
  `Seat.AllocatedExamCode` and `ReconcileExamState.ExamCodeRegistry` travel
  through every replacement. `TickRunner` skips a gateway create when the
  Seat code is absent from or conflicts with the stored registry.
- **Governor waits include the owner/heartbeat reserve.** A regular request
  waits until `available >= reserve + request`, so one request from an empty
  ARM bucket waits 1.125 seconds at 8 tokens/second. A new Network bucket with
  unknown five-minute history has a conservative `WindowSafeAtUtc` 300
  seconds ahead; a restored snapshot can set it to the proven safe time.
- **Failure code precedence is strict.** Known Azure codes are handled before
  message text. Explicit regional quota text on `OperationNotAllowed` maps to
  QuotaExceeded/Region; `OperationNotAllowed` without that evidence remains
  Unknown. `AllocationFailed` never becomes quota based on its message.
  Numeric/undefined `FailureReason` parses are rejected as UnknownFailure.
  `SkuNotAvailable` is regional only when the message says a location without
  an explicit zone value; otherwise zone fallback remains.
- **Real Azure fixtures are retained.** The test project copies the captured
  `quota-exceeded`, `sku-not-available-location` and
  `request-disallowed-by-policy` responses plus headers. Tests assert status,
  code/message mapping, 799 ARM writes, the 11,999 global header boundary and
  Compute Put VM remaining-resource policies.
- **Port compatibility is additive.** Existing constructor parameter order for
  `PortCallResult<T>`, `AvdObservation` and `IdentityObservation` is retained;
  new fields are appended. See the `Wijzigingen` section of `PORTS.md`.

## Voor de planner

- B1c-i-fix-2 changed no planner, planner-model or CLI file. `Reconciler`
  expects each `PlannedBatch.ReleaseOffsetSeconds` to be an offset from one
  rollout anchor when `ReleaseAtUtc` is absent. If a future planner chooses
  per-batch delays instead, it must populate explicit `ReleaseAtUtc` or update
  this B1c contract explicitly; the runtime never adds the cumulative offset
  twice.
- A `ReconcileBatchRelease` is keyed by planned batch sequence. A skipped pool
  batch still receives a release record with
  `Disposition=Skipped`; later `RequiredVms`/place accounting must not assume
  every release means a VM was started.
- The planner's selected pools, entitlement, equivalence and allowed regions
  remain the source values that the reconciler rechecks. A later planner must
  not encode a synthetic eligible pool solely to make a tranche release.

# B1c-i-fix-3

- **Cleanup identity belongs to one attempt, not to the active Seat.**
  `SeatCleanupIntent.IdentityObjectId` captures the exact Entra object ID
  when that attempt leaves the active role. The runner reuses that value for
  the matching deterministic resource set and never falls back to a newer
  active attempt's ID. Name lookup may populate an intent without an ID, but
  it does not overwrite an ID already captured for that attempt.
- **Follow-up failure decisions use the whole current exam.** A failed PUT is
  reconciled with all current Seats while the operation itself is scoped to
  the one returned Seat. This makes the PI-14 issuance ceiling and pool-scope
  blocking see the real exam size. Follow-up decisions are serialized under a
  runner gate and persisted before another Seat can reserve a replacement.
- **Governor reservations are checked, not charged twice.** The runtime uses
  the additive `Governor.EvaluateReserved` check immediately before a
  gateway call. A 429/Retry-After or rolling-window block from an earlier
  serial call therefore suppresses the later precomputed PUT while preserving
  the original pure-decision debit. Fresh K1 is also checked on this path.
- **Clock use follows observation and budget boundaries.** Pure reconciliation
  receives the clock value after observations and reference updates, so
  observed evidence from a delayed read is not treated as future evidence.
  The hard 25-second runtime budget is checked again after every claim and
  before observation/gateway calls.
- **Runtime-reference metadata cannot clear an operation deadline.**
  `WithRuntimeReferences` preserves `NextActionAt` and returns the original
  Seat when no reference changed. A restart therefore cannot turn a submitted
  create into an open-ended wait.
- **Only real Seat changes receive a conditional update.** Event-only
  notifications with an unchanged version are published without calling the
  store. Follow-up Seat events are queued only after their own replacement
  claim succeeds. The store continues to reject a lower/equal replacement
  version instead of making that API idempotent by accident.
- **The runner's create claim is strictly pre-PUT.** The pure reconciler keeps
  its existing final `CreateSubmitted` decision API, while `TickRunner`
  translates that action into a versioned `BeforeCreate`/`RetryScheduled`
  claim. `CreateSubmitted`, retry execution count and operation reference are
  persisted only after the gateway call returns. A crash or cancellation
  between claim and call therefore replays the same idempotent name.
- **Adoption never enters cleanup states.** `AdoptPreviousAttempt` remains an
  explicit active-attempt operation; `Abandoned`, `Releasing`, `Released`
  and `Cancelled` observations proceed only through their cleanup intents.
- **Probe observations are partitioned by governor permit.** A request is
  grouped by subscription/region/pool and its count is selected by binary
  search over one conservative governor reservation. A rotating Seat cursor
  prevents the same prefix from starving the remainder after refill.
- **Buffer promotion is a prerequisite claim.** The buffer Seat is claimed as
  Exam before the failed Seat is claimed as Abandoned. If that promotion
  conflicts, the failed Seat remains Failed. No external call is required.
- **A skipped tranche is evaluated, not implicitly released.** The skipped
  record lets later tranches proceed while its pool is still ineligible.
  Once every target is eligible again, the same batch is explicitly
  re-evaluated and its record is replaced with `Released`; a Planned Seat
  cannot start from `Skipped` alone.
- **The PI-14 ceiling uses the persisted current Seat rows.** The maximum
  issued attempts is `ceil(current Seat count * rolloutAttemptFactor)`;
  this avoids counting only the one Seat in an isolated post-call decision.
- **Public compatibility is additive.** No port or runtime member was removed
  or renamed. `Governor.EvaluateReserved` and cleanup-attempt identity data
  are additive. The changes are recorded in `PORTS.md`.

# B1c-i-fix-4

- **References are attempt-owned (Q1).** `SeatCleanupIntent` stores identity,
  AVD and operation references for that exact resource set. Re-adopting an
  older attempt copies only its captured references; a displaced newer
  attempt retains its own references in cleanup. A missing old identity ID
  never falls back to the active attempt's ID.
- **A returned create outcome is durable (Q2).** `PendingCreateFailure`
  is stored in the same conditional update as `CreateSubmitted`, deadline and
  operation reference. After a crash, the reconciler consumes that exact
  403/429/5xx/timeout outcome before the timeout can issue a blind PUT.
  `RecordCreateResponse` increments retry count only for a call that actually
  returned.
- **Attempt issuance is revalidated at every claim (Q3).** The runner
  serializes exam-wide claim decisions and recalculates `sum(HighestAttemptIssued)`
  from the loaded exam before accepting a replacement. A precomputed decision
  cannot consume a slot already taken by a serial PUT follow-up.
  `SeatClaimStatus.AttemptLimitReached` is a normal, non-gateway outcome.
- **Live pool and governor changes stop reserved PUTs (Q4).** Before a PUT the
  runner reloads blocked pools and checks the live governor state without
  debiting twice. External actions in one subscription are serialized so a
  policy block or `remaining-writes=0` response reaches that check before the
  next precomputed PUT. `EvaluateReserved` treats a token balance below the
  5% owner/heartbeat reserve as blocked.
- **Partial evidence and probe headroom are explicit (Q5).** A probe request is
  a bounded subset; names omitted from the subset are carried as
  `UnobservedVmNames` and cannot degrade a Ready seat. Probe sizing reserves
  the complete declared cost of one create before debiting the probe itself.
  The 153-seat case therefore queries 145, retaining ARM-write reserve and
  processing the remaining seats on a later rotating tick.
- **Every resource is observed in its own scope (Q6).** VM list requests are
  grouped from each active/cleanup resource's retained `Pool`, not from the
  active Seat alone. A region shift cannot move an old VM observation to the
  replacement region.
- **Cleanup updates are scoped to cleanup time (Q7).** VM/identity intent
  transitions update only `SeatCleanupIntent.NextActionAtUtc`; the active
  attempt's `Seat.NextActionAt` and operation deadline remain unchanged.
- **Buffer substitution is resumable and role-stable (Q8).** A promoted buffer
  carries `BufferPromotionForSeatNumber`; after a crash between the two Seat
  claims, the next reconcile abandons the original failed Seat without
  consuming the buffer twice. Post-PUT follow-up decisions claim all changed
  Seats, buffer first. `NamingRole` remains the original role for exam-code
  validation and future resource names while `Role` becomes Exam for capacity.
- **Blocked pre-PUT seats enter the ladder (GQ1).** A blocked Planned/Creating
  seat is classified before the PUT and processed as a normal failure rather
  than returning an inert false. An active region outage uses the allocation
  path; a persisted pool block uses the policy path. Both can reach another
  pool, buffer/human, or deadline handling.
- **Create events are protocol events, not intentions (GQ2).** The pure
  create event is withheld until `CreateAsync` has actually returned. A
  budget stop, live-governor denial or cancellation between claim and call
  leaves the Seat resumable but publishes no create event.
- **Protected planner merge files were not changed.** This repair is limited
  to non-planner core/runtime/port code, runtime regression tests and the two
  documentation files; the merged planner, planner tests, samples, tools and
  `Rise.Plan` files remain owned by the planner build.

# B1c-i-fix-5

- **A denied governor evaluation is now durable liveness state.** Probe
  batch selection writes back the refreshed snapshot from a refused
  reservation when no count is feasible. A cold restarted ARM bucket
  therefore refills from the observed `UpdatedAtUtc` instead of restarting
  from empty on every tick. The same path supports a persisted BeforeCreate
  claim without treating a denied observation as a lost create.
- **Blocked Planned work is never silently retained.** Before tranche release,
  each exam Seat whose K1/pool is permanently unusable is moved in ladder
  order to an equivalent eligible zone, VM size, region or subscription.
  If no target exists, the Seat leaves Planned through a classified failure
  and terminal/human path. Stale K1 remains a refresh action; a fresh
  permanent refusal is not retried.
- **Skipped batches carry a recoverable human decision.** A skipped batch
  emits a global notification with recovery options, cost context and
  remaining time. Existing skipped records re-emit that action until an
  explicit K1 decision makes reevaluation possible, so an event-sink crash
  cannot erase the only explanation.
- **Incomplete observations do not stop safe terminal work.** Failed,
  Abandoned, Releasing and cleanup intents are processed without fresh
  readiness evidence. Only state transitions that need current VM proof or
  permit a new PUT remain gated by complete observation. This separates
  liveness recovery from Azure read completeness.
- **Operational evidence cannot revive a finalized failure.** A Failed Seat
  is reconciled through the ladder and, with no safe fallback, abandoned
  with human notification and cleanup. Running evidence does not cycle it
  back through Provisioned/Registering indefinitely. Planned work at or past
  the deadline is likewise terminalized with human options.
- **Cleanup is resource-complete, not first-intent-only.** Abandoning a
  replacement queues the active resource even when older cleanup intents
  already exist. Cleanup selects the first actionable intent; an uncertain
  old attempt with no proof does not block a later confirmed active attempt.
  Missing VM observation remains non-proof and the uncertain intent is
  retained for replay/late success.
- **The simulator's quiescence model was corrected as an invariant model, not
  production logic.** `Released` is valid after confirmed cleanup; `Releasing`
  is quiescent-with-human only when the control plane owns no active VM.
  The fuzz quiet loop therefore continues while any non-Ready VM still
  exists. This prevents an `Abandoned`/`Releasing` state from hiding an
  orphan merely because a human action was present.
- **Resolved KnownIssue reproductions are ordinary tests.** Pool/zone/SKU
  fallback scenarios, both restart scenarios and the retained fuzz seeds
  1235, 1848, 788, 703, 510, 79, 1288 and 235 no longer depend on
  `RISE_RUN_KNOWN_ISSUES=1`.
- **The High-Q scenario remains excluded.** Its `firstAttemptFailureProbability`
  injects `AllocationFailed`, which the classifier correctly treats as a
  permanent pool rejection; with two one-zone pools, "retry and meet the
  deadline" is not a valid expectation. It is retained as KnownIssue pending
  a simulator scenario change to a transient/seat-scoped failure.
- **Header fixtures contain no real correlation identifiers.** Every GUID
  in the `headers-*.json` Azure fixtures is now the zero GUID; status and
  rate-limit fields remain unchanged.
- **Protected planner files were not changed.**

# B1c-i-fix-6 (review checkpoint)

Fix-6 was started but the attempted repair was rolled back because the
reviewed fix needed more than one coupled state-machine/store/tick change.
The checkout was restored to the green review-r5-grok baseline; no partial
implementation was retained. The planner merge remained untouched.

## Known errors

- **Q1 / definitive refusal after a pre-write crash — open.**
  `TickRunner.ExecuteExternalAsync` receives a quota/policy/SKU refusal before
  `ReplaceAfterCallAsync`, but a crash at `ISeatStore.TryReplaceSeatAsync:before`
  leaves the Seat in `BeforeCreate`. A later runner can repeat the PUT in that
  pool. Reproductions: fuzz seeds `300723` (quota) and `300207` (SKU).
- **Q2 / NotifyHuman followed by cleanup — intentionally unchanged, but
  operator recovery is open.** The design decision is that the failed attempt
  remains eligible for K5 cleanup while the human handles the exam shortfall;
  this is not treated as a claim that the exam can be recovered. There is
  currently no dedicated port/input that converts an operator
  `confirm-and-retry` decision into `Failed -> Planned`; this path must be
  defined explicitly rather than inferred from a K6 pool decision.
- **Q3 / incomplete observation still reaches Failed-seat processing —
  open.** `ProcessExam` calls `ProcessSeat` when `ObservationComplete=false`;
  a Failed/Abandoned cleanup can then proceed without complete VM-list
  evidence and may miss late success. The fix must permit safe orphan cleanup
  while prohibiting ladder, DELETE and new-attempt work for an unobserved
  resource. Reproduction: see grok F5 review Q3.
- **Q4 / Released end-state oracle is too broad — partially isolated,
  open.** `InvariantTracker.CheckFinal` and `ExamFuzzer.IsQuiescent` accept
  every Released Seat. A strict harness found 1,636 I5 violations in seeds
  `0-1999`; seed `0` has Exam seats 2, 3, 4, 11 and 12 Released without a
  notification. The next harness must track “ever Ready” and accept Released
  only for Buffer, ever-Ready, or a delivered seat/global human notification.
- **Q5 / Planned step-3 class mixing — open.**
  `SelectPlannedFallback` may select a different equivalence class when
  `mixingAllowed=true`. Step 3 must remain same class and same region.
  Test to add: E5 source plus cheaper E6 candidate and a valid later E5 pool.
- **F5-1 / durable human intent — open.**
  A deadline/ladder transition can be written while its NotifyHuman event is
  lost after a crash. Seeds `200065`, `200200` and `200210` were identified
  as silent shortfall tests. A required new invariant I10 must verify the
  actually written `IEventSink` events; the current I1-I9 run can remain zero
  while `R(D)<N` and no NotifyHuman event exists.
- **F5-2 / late adoption can erase the current attempt — open.**
  If attempt 1 is uncertain and attempt 2 is `BeforeCreate`/may already have
  taken external effect, adopting attempt 1 must retain a cleanup intent for
  attempt 2. Current `AdoptPreviousAttempt` and `ProcessSeat` can select the
  old resource without preserving the displaced possibly-sent attempt.
- **F5-3 / Planned fallback bypasses `Ladder` invariants — open.**
  `ResolveBlockedPlannedSeats` can reuse stale positive zone K1 under a
  regional quota failure, cross equivalence classes, and produce an invalid
  `Planned -> Failed` transition. It must consume the same classified failure
  scope as `Ladder.cs`, rebind observations to attempt/pool, and emit only
  valid single-seat transitions.
- **F5-4 / deadline is not checked at final dispatch — open.**
  A `Creating/BeforeCreate` or `RetryScheduled` Seat can still produce Create
  after D. Test both states with fresh K1 and available governor tokens at D+1.
- **F5-5 / K1 freshness ordering — open.**
  A stale zero-quota answer can be classified as quota exhaustion before its
  validity is checked. File: `Reconciler.IsPoolUsableForRelease` and
  `ResolveBlockedPlannedSeats`; test an expired zero-quota answer before D
  and require `RefreshK1`, not terminal cleanup.
- **F5-6 / repeated Skipped notifications starve work — open.**
  Unchanged `ReconcileBatchRelease.Disposition=Skipped` can re-emit
  NotifyHuman every tick and consume the action budget. The notification
  needs a stable exam+batch+decision key and only changes or confirmed
  non-delivery should enqueue it.
- **F5-7 / operation read 404 is misclassified — open.**
  A 404 from `ObserveOperationAsync` is treated like the VM create itself
  failing. A read-back failure must remain uncertain until the operation or
  VM reaches a positive terminal outcome or a create timeout.
- **F5-8 / final clock read is missing — open.**
  A slow last store/K1/governor read can consume more than the 25-second
  budget, while `ExecuteSeatGroupAsync` still starts `CreateAsync` using an
  earlier clock value. Repro: advance the clock 26 seconds in the final
  pre-PUT read and assert no external create begins.

## Structural proposal for the next session

The recurring pattern is a **state transition committed without the matching
external-world intent**: a create response, human notification, pool block or
cleanup action exists only after separate work. Crashes between the steps
lose intent or repeat an irreversible/forbidden effect.

The proposed fix is **intent first**:

1. durably claim a versioned intent (stable key: exam + seat + attempt +
   operation/reason);
2. execute the gateway call or event write;
3. persist completion/response;
4. replay only the pending intent;
5. make the adapter/event sink idempotent on that key.

This likely requires a small additive port/store capability to atomically
write Seat state plus pending intent/blocked-pool state, and a TickRunner
outbox loop. No such API change was made in this checkpoint.

# Windows exam VM in the compute gateway

- **`AzureDeploymentScope.ExamVm` switches the VM body.** Without a profile
  the gateway still builds the Linux test VM. With an `AzureExamVmProfile` it
  builds the Windows 11 exam VM that proof P-16 creates
  (`deploy/proofs/vm.template.json`): licence type `Windows_Client`, Trusted
  Launch with Secure Boot and vTPM, `provisionVMAgent` on and automatic
  updates off, `Premium_LRS` OS disk and NIC with `deleteOption=Delete`, no
  public address, an optional system-assigned identity without roles and an
  optional `userData` (base64, at most 65,535 bytes decoded) that carries the
  RISE profile.
- **The proof template is the oracle.** A test reads the template from the
  repository and fails when the body drops or changes a fixed value of the
  template or adds a property that neither the template nor the short list of
  engine-only additions (disk name, `primary` on the NIC reference) names.
- **The image is a fixed version.** `AzureVmImageReference.Gallery` accepts
  only a gallery image version (`major.minor.patch`), `Marketplace` takes the
  four parts, and neither accepts `latest`: a retry must not start another
  image than the plan chose.
- **The disk controller follows the planner rule.** SCSI when image and size
  both support it, else NVMe when both support it, else the create is refused.
  `AzureSkuProfile` now carries `SupportsScsi` and `SupportsNvme`, read from
  the `DiskControllerTypes` capability like `SkuCatalogParser` does; a test
  compares the result with `ImageInfo.ControllerFor` for every combination.
- **The administrator password is derived, not stored.** An HMAC over the
  scope and VM name with a secret seed gives the same password on every
  retry of the same VM PUT (Azure refuses another `adminPassword` on an
  existing VM). The default factory has a random seed for the process; a
  durable host must keep the seed and hand it to the constructor. The
  password is never logged; sign-in is by Entra.
- **Not in this step:** the `AADLoginForWindows` extension and restart (see
  `# Login extension and restart`), the
  in-guest steps (first start, canary, registration, probe) and everything
  in AVD. They need the host lifecycle design (explicit governed actions,
  deadlines that do not depend on observations) and a durable intent store.
- **Run live.** The engine proofs of 29 December 2026 made their exam VMs
  through this gateway (for example run 52568452750, image 2026.12.13). The
  Trusted Launch size check
  is `HyperVGenerations` containing `V2` (`SupportsGeneration2`); the
  `TrustedLaunchDisabled` capability is checked by the selection layer, not
  by the gateway.

# AVD session host observation

- **`AzureAvdGateway` only reads.** It lists the session hosts of the exam's
  host pool (all pages) and matches them to the seats by the VM resource ID
  that the agent reports; the computer name counts only while a host names no
  VM. A host that names another VM is not ours.
- **Ready means `Available` and no failed health check.** The option
  `AcceptNeedsAssistance` is the design's fatal-only setting. An own age limit
  on the heartbeat is optional and off by default (`MaximumHeartbeatAge`): RISE
  follows the status that AVD reports. A 10-minute default replaced hosts that
  were `Available`: in the Sweden Central proof of 29 December 2026 (run
  52548381898) three ready hosts turned "not ready" about 10 minutes after they
  became `Available`, while AVD still said `Available`. No documented heartbeat
  interval was found, and it is not measured when AVD reports a silent host as
  unavailable; the engine log (`heartbeat=Ns`) shows the age. The heartbeat
  after boot that the lifecycle design asks for is not checked here;
  `AvdObservation.LastHeartbeatUtc` carries the time for that rule.
- **Usable is wider than ready.** `SessionHostUsable` is `Available` or
  `NeedsAssistance`, whatever the option says (with a heartbeat limit, the
  heartbeat must be fresh too); the host steps decide whether that is enough.
- **The VM limit of the engine host counts VMs that exist.** A name counts from
  the first request until Azure confirms its delete. A request that the limit
  refuses has the code `RiseVmLimitReached`: it is retried later for the same
  attempt and blocks no pool. A limit that counted every name ever requested
  stopped the replacements in run 52548381898, and its refusal was read as a
  policy denial that blocked the pool.
- **Read only with `AvdEnabled`.** `Rise.Runner` keeps `avdEnabled: false`. The
  engine host (`Rise.EngineHost`) leaves it on, and its proofs read AVD this
  way.

# AVD session host writes

- **A separate port, `IAvdCommandGateway`.** Observing never starts a write.
  The runner calls it in host mode. The engine proofs got the registration token
  through this adapter; a drain or a removal has not been confirmed against
  Azure.
- **A write counts when the result is seen.** Drain is read back. A removal is
  done when a GET on the exact ID answers 404; a list without the host is no
  proof.
- **Only the exam's own pool.** A session host ID must be a direct child of the
  configured host pool; `.` and `..` are refused, because a URI would resolve
  them to the parent.
- **Token validity** is at least 65 minutes and at most 27 days. The maximum is
  from [Add session hosts to a host pool](https://learn.microsoft.com/en-us/azure/virtual-desktop/add-session-hosts-host-pool);
  the minimum of one hour is only from a
  [Microsoft Q&A answer](https://learn.microsoft.com/en-us/answers/questions/855786/how-to-generate-new-registration-token-for-hostpoo).
- **Revoke is not proven.** A proof run showed that the revoke PATCH succeeds,
  not that the old token is refused afterwards.
- **One owner per pool:** the runner, see `# Host steps (runner)`.

# AVD objects per exam

- **Per exam:** one pooled host pool (breadth first, one session per host), one
  desktop application group and one workspace, in one metadata location; the
  session hosts may be in any region.
- **Ownership by tag.** The adapter changes or deletes only objects that carry
  `rise-exam=<exam>`. An existing host pool is never PUT again, because what a
  second PUT does to its registration token is not known; settings are PATCHed.
- **Redirections are closed by default**, also the ones that Azure leaves open
  (smart cards, WebAuthn, COM ports, Plug and Play devices): see
  [Supported RDP properties](https://learn.microsoft.com/en-us/azure/virtual-desktop/rdp-properties).
  The exam image blocks redirections by policy too
  (`image/policy/registry/rds.json`), so allowing one needs both.
- **Run live.** The engine proofs made the exam's objects through this adapter,
  and its check accepted what Azure returned. The check accepts another order and
  extra properties of `customRdpProperty`, but no second value for one of ours.
  `DeleteAsync` has not run against Azure; the proof script removes the objects
  itself.
- **Wired in before the first VM.** The engine ensures the objects before it
  creates the first VM of an exam; assigning the student group to the
  application group belongs to admission.

# Guest steps

- **One Run Command per step, and the waiting happens inside the VM.** The four
  starters in `src/Rise.Azure/Guest` only call what is in the image and print one
  small fixed report. Reading never starts anything.
- **Names are never reused** (`rise-<step>-a<attempt>-b<boot>-c<call>`). After
  `RemoveAsync` the caller passes a new call number.
- **A report counts by its content, not by the Azure state.** The last
  `RISE-REPORT` line with the exact keys wins; `ok` needs exit code 0 and
  successful facts.
- **Tested in Constrained Language Mode** in Windows PowerShell 5.1, with a fake
  `dsregcmd.exe` and seeded state files (`AzureGuestGatewayTests`), and run on
  exam VMs through Run Command in the engine proofs (image 2026.12.13).
- **The lifecycle step must restart after the first start.**
  `register-host.ps1` asks for the boot proof of the current boot, and its header
  gives the order first start, restart, proof, register. A first start can also
  succeed with `appLockerProof` `pending-after-restart`, so restarting only on
  reboot-pending, as the engine design says, is not enough.
- **Run Commands stay.** The runner does not call `RemoveAsync`; they are
  deleted with the VM.

# Login extension and restart

- **A separate port, `IVmLifecycleGateway`.** The engine design puts these two
  calls on `IComputeGateway`. That port has many implementers (simulator, runner
  wrapper, fuzz wrapper, test doubles) that would need stubs before the
  reconciler uses the calls, so they live in their own port, as `IGuestGateway`
  does.
- **The extension is added once.** A read comes first; a failed extension is not
  repaired here, the lifecycle replaces the host.
- **A restart is one POST.** A timeout means the outcome is unknown, so the
  caller must treat the VM as possibly restarted. A restart counts only when the
  guest reports a boot time later than the request.
- **Run live.** The engine proofs added the extension and restarted the exam VMs
  through this adapter.

# Guest failure classification

- **Two classes.** `ClassifyHostStep` gives every failure after the VM runs a
  `Host` or `Wave` class. `Wave` is the short list of reason codes that every
  host of the same image or profile shares (image content, profile, tenant,
  command-line auditing, pool token) plus `entra-join-timeout`, as the engine
  design says. A code that is not in the list, including an unknown one, is
  `Host`.
- **Never a capacity problem.** No same-attempt retry, no scope block and no
  zone or size fallback: a new attempt uses the same pool, size and region.
- **New reasons.** `FirstStartFailed`, `RestartFailed` and
  `EnforcementNotProven` are appended to `FailureReason`; existing values keep
  their numbers.
- **Used by the host steps.** `HostDecider` classifies every failure it finds.

# Guest failures in the ladder

- **Reserve first.** A `Host` failure takes a `Ready` reserve when there is one,
  and the failed seat is abandoned.
- **Else one more host in the same pool.** Only while the deadline is at least
  `hostReplacementSeconds` away (default 1800, configurable), the pool is still
  eligible and fewer than 9 attempts were issued. It never walks zone, size,
  region or subscription. Otherwise a person decides.
- **Wave code.** A `Wave` code gets no new attempt and burns no reserve; a person
  decides. One code that hits many hosts at once stops the wave (see below).
- **A discarded host stays discarded.** Late adoption skips an attempt that
  failed in the guest, also while its VM still runs.

# Host steps (state)

- **One state machine.** A running host has a `HostProgress` on its seat:
  `LoginExtension`, `FirstStart`, `Restart`, `Enforcement`, `Register`,
  `SessionHost`, `Probe`. `EnterHostStep` allows only the listed moves and moves
  the seat state with them (`Registering`, `Probing`). A seat with host steps
  cannot skip to `Registering`, `Probing` or `Ready` through `Transition`.
- **Two restarts per attempt.** Entering `Restart` forgets the known boot time, and
  a report from the boot before it is refused.
- **Calls are stored before they leave.** `PlanHostCall` records the call as
  `Intended`, and no second call of that kind is planned while one is `Intended` or
  `Uncertain`: the engine first reads what Azure has.
- **Cleared with the attempt.** A failure, a new attempt or a new pool drops it.
- **Storage is still in memory.** The durable store of the engine design is not
  built.

# Host steps (decider)

- **Pure.** `HostDecider.Decide` takes the stored seat, what was just read and the
  time, and returns the next seat with at most one call to send, or a classified
  failure. It calls nothing.
- **Only fresh reads count.** A read counts when it was made after the call it
  answers (for AVD also: for this VM). A session host is trusted only after it
  settled and sent a heartbeat of the current boot.
- **Restart after every first start.** A part of the image policy starts to apply
  only after it. The engine design asked for a restart only on a pending reboot.
- **Bounded.** Each step has its own time limit, the host has 60 minutes over all
  steps, a call that fails three times ends the host, and there are at most two
  restarts. All limits except the restarts are configurable. The restart limit is
  15 minutes; in the simulator a restart that hangs takes about 10.
- **A read that fails is not an answer.** While AVD or the guest cannot be read,
  the deadline of the step moves along, up to the 60 minutes of the host. Before
  this, a simulated 10-minute AVD read outage removed 98 of 100 running hosts.
- **The exam deadline does not shorten a step.** The engine design had that. The
  ladder already stops new attempts near the deadline, and a host that becomes
  ready late can still be used.

# Host steps (runner)

- **Host mode** is `AvdEnabled` with `ReconcileParameters.HostSteps`. The runner
  then needs `HostStepPorts` (lifecycle, guest and AVD commands). The engine
  host wires them; `Rise.Runner` does not.
- **Read, decide, store, send.** Each tick the runner reads the evidence for the
  step of each due host, the reconciler lets `HostDecider` choose the next call,
  and the call is sent after the seat is stored. Reads and calls count for the
  governor and the tick budget; a host that was not read waits.
- **Answers to a call.** Success is `Accepted`; no answer, 408 and 5xx are
  `Uncertain`, so the engine reads before it sends again; anything else is
  `Failed`.
- **Registration token.** One per exam host pool, asked for when the first host
  registers, shared until 5 minutes before it expires and revoked when no seat
  still has to register. It is kept in memory only.
- **A host with only non-fatal failed checks is used.** AVD reports it as
  `NeedsAssistance` and
  [users can still connect](https://learn.microsoft.com/en-us/azure/virtual-desktop/session-host-status-health-checks).
  A proof run had such a host with a stale `UrlsAccessibleCheck` (see
  `deploy/README.md`). The engine waits `FullHealthWait` (5 minutes) for full
  health and then takes the host; a `Ready` host in that state is not replaced.
  `AcceptNonFatalFailures = false` turns this off.
- **Proving tranche.** The first tranche (`ProvingTranches`, default 1) shows that
  image and configuration work: the next one is released once half of its hosts
  (`ProvingReadyFraction`) are `Ready`, or all have ended. Later tranches only
  wait until the VMs of the previous one exist or failed, so hosts start in
  parallel. When every host of the first tranche had to be `Ready` or ended, one
  hanging first start delayed the whole simulated exam: on time in 30% of 20
  runs without reserves, against 100% now.
- **Around it.** The engine creates the exam's AVD objects
  (`IAvdExamObjectsGateway`) before the first VM and removes the session host of
  a VM before it deletes the VM. Nothing admits the student group.

# Wave stop

Engine design §3.4: when many hosts fail for the same reason, the cause is shared
and a new host fails the same way. `WaveStop.Find` derives this from the seats, so
nothing extra is stored.

- **When.** Within 30 minutes, more hosts of one exam fail in the guest at the
  same step with the same code than the higher of 3 and 25% of the hosts released
  so far. `ReconcileParameters.WaveStop` holds the numbers and an off switch. The
  design gave 5% as a value to tune in the simulator: with 5%, restarts that hang
  now and then (20% of hosts) stopped the wave in 20 of 20 runs and no exam was
  on time. With 25% a broken image still stops it in 20 of 20 runs.
- **One exam.** Another exam on the same image finds it on its own.
- **One pool or the exam.** A pool stops when its own failures pass the number. The
  whole exam stops when two pools are stopped, or when the failures spread over
  other pools pass it too. A stopped pool is no longer a relocation target.
- **Effect.** A failed host in a stopped scope gets no new attempt and takes no
  reserve. Planned hosts there wait. Running hosts are not touched.
- **It stays.** Once triggered, every later failure with that code counts, even
  after the window. A person resumes it by setting `IgnoreFailuresBeforeUtc` to
  the moment the cause was fixed.
- **Reporting.** One notification per finding on each full pass, plus one per
  abandoned host. The text carries the running count, so a notifier must group on
  exam and reason, not on the text.
- **Not built.** Hosts that the stop abandoned are not tried again after the
  resume. That belongs to the resume action, which needs the API.
