# B1c-ii simulation notes

## Design choices

- The healthy scenario now models 1,000 examination places as 1,000 required
  VM hosts (`placesPerHost=1`) to cover the repaired conservative probe
  reservation path. Other established scenarios retain the explicit
  `placesPerHost=10` scenario input.
- The simulator uses 15-second virtual ticks and one external call at a time.
  Concurrency is still bounded and configurable in `TickRunner`; the
  deterministic scenario path deliberately serializes it so task scheduling
  cannot change a seeded report.
- `rise-sim --fuzz --seeds <n> [--seed-start <s>]` runs the randomized
  crash/fault harness. Each seed is built from the seed alone, and the CLI
  reruns it to compare the trace hash before reporting.
- Each probe observation in the public scenarios consumes eight virtual
  seconds. This models an
  in-guest control-plane read and leaves headroom for the newly repaired
  governor probe cursor to refill create capacity inside a 25-second tick.
  Fuzz runs use a 250 ms probe baseline and separately inject slow calls.
- Planner batches use 5% tranches generally. Healthy uses 25% tranches to
  exercise the one-VM-per-place path with the repaired core. These are
  simulator throughput choices, not B1b policy changes.
- Every stochastic value is derived from the explicit run seed plus a stable
  operation key with a SplitMix64-style generator. There is no `Random`,
  wall-clock input, sleep, network access, or static mutable seed.
- Create completion is log-normal per pool. The healthy median is 45 seconds
  with sigma 0.35. `PoolFaultProfile` can independently vary completion,
  timeout/late success, persistent refusal, quota exhaustion, throttling, and
  degradation.
- Azure-side rate buckets are modeled at 100% of the limits already used by
  the core governor. `ExamSimulation` starts its governor at the 80% effective
  capacity. Consequently a correct governor stays below the simulator limit;
  the dedicated `throttle-storm` profile adds service-side 429 responses to
  verify `Retry-After` handling.
- A repeated `CreateAsync` for the same seat, attempt, and deterministic VM
  name is idempotent. An uncertain timeout can schedule a real late VM, but no
  second physical VM is created for that identity. Old and replacement
  attempts remain distinguishable.
- The simulator's AVD response now carries explicit drain mode evidence
  (`DrainModeEnabled=true`) required by the updated core contract.
- Scenario readiness uses `avd.enabled=false` plus the in-guest probe, except
  in the guest scenarios. The separate simulated AVD and identity gateways are
  exercised by direct adapter tests and remain available to callers that enable
  AVD.
- The guest scenarios run the host steps against `SimulatedGuestWorld`: two
  pools, 10 places per host and a deadline 240 minutes after the start. Step
  durations follow engine design §2 (runs 18-20). Assumed, not measured: the
  probe duration, Windows being up 30 seconds before Azure reports the VM as
  running, and how often something goes wrong (slow canaries, long first
  starts and the share of each fault scenario).
- `ReadyAtDeadline` and the R(t) series are reported in examination places.
  Once R is at least N, the simulation advances directly to D and performs a
  final observation tick. VM hours and cost are integrated through D.
- `restart-midway` replaces only `TickRunner` eight virtual minutes after the
  rollout starts. Store state and the simulated Azure control plane persist;
  the new runner deliberately begins with an empty governor snapshot, as the
  runtime contract specifies.
- The `Slow` Monte-Carlo control runs three cases of 2,000,000 examinations
  each. For every examination it draws q from the exact B1a posterior and then
  samples the conditional binomial. This checks the calculation rule only, not
  real-world probabilities.

## Realistic Azure errors

- Regional vCPU exhaustion uses `OperationNotAllowed`, HTTP 409, the captured
  `Total Regional Cores quota` message shape, and
  `x-ms-ratelimit-remaining-subscription-writes: 799`.
- SKU restriction uses `SkuNotAvailable`, HTTP 409, `target=vmSize`, the
  captured location/SKU message, the 799 subscription-write header, and the
  captured Compute remaining-resource header.
- Policy denial uses `RequestDisallowedByPolicy` and HTTP 403.
- `AllocationFailed` and `ZonalAllocationFailed` use the Microsoft Learn
  messages for insufficient regional or zonal VM capacity (retrieved
  2026-12-20).
- Sources:
  <https://learn.microsoft.com/en-us/troubleshoot/azure/virtual-machines/windows/allocation-failure>
  and
  <https://learn.microsoft.com/en-us/troubleshoot/azure/azure-kubernetes/error-codes/zonalallocation-allocationfailed-error>.
- The existing port does not expose the raw Compute remaining-resource header.
  `SimulatedAzure.LastResponseHeaders` therefore exposes it for realism tests
  while `PortCallResult` continues to expose the ARM headers represented by
  the public core contract.

## Bevindingen in de beslislaag

- **B1c-ii-known-1 is repaired by the latest core.** The former probe
  reservation reproduction is now the ordinary test
  `Healthy_OneVmPerPlace_ReachesDeadline`, categorized only as `Slow` for
  suite duration. `Healthy_UsesOneThousandVmHosts` remains in the fast suite,
  and the 1,000-VM run is enabled with `RISE_RUN_SLOW_SCENARIOS=1`.
- No existing `Rise.Core`, `Rise.Plan`, or `Rise.Core.Tests` source was
  modified. The other public scenarios retain explicit host and tranche
  inputs.
- **B1c-i-fix-5: the decision-layer KnownIssues are repaired.** Pool outage,
  zone outage and SKU-unavailable now use the ladder and run as ordinary
  scenario tests. The two restart-midway tests also run ordinarily: a denied
  cold-governor reservation is persisted, then refills on later virtual
  ticks.
- `HighQ_IsCoveredByRetriesAndBuffer` remains a `KnownIssue` because its
  first-attempt injection is `AllocationFailed`, a permanent pool rejection
  that correctly blocks that pool. The scenario currently has only two
  one-zone pools, so reaching its deadline is not a valid expectation for a
  correct core. A later simulator change should inject a transient or
  seat-scoped fault for this scenario.

## Fuzz-aanpassingen

- An unused buffer Seat in `Planned` is now treated as an allowed terminal
  no-work outcome. It is not an examination place and therefore is not an
  I5 failure.
- Human notifications committed before an `IEventSink` crash are recovered
  from the sink's persisted events, rather than being counted as absent only
  because the tick did not return.
- **B1c-i-fix-5 invariant correction:** `Released` is a valid §5.4 terminal
  state after confirmed cleanup. `Releasing` is quiescent-with-human when no
  active VM remains, because an explicitly uncertain old attempt is retained
  for replay. The fuzz quiet loop no longer stops while any active VM lacks a
  Ready owner. This corrects the harness; it does not weaken VM ownership.
- Injected slow calls total at most 20 virtual seconds per tick. The old
  3-30-second per-call profile could itself make the tick exceed its own
  25-second budget and produced simulator-caused I9 noise.
- The quiet period is 60 virtual minutes. Shorter quiet periods were compared
  and did not remove the remaining I5 classes.

## Fuzz-foutklassen

Fix-4 baseline campaign: `rise-sim --fuzz --seeds 2000 --seed-start 1`.
Invariant counts: I1=0, I2=0, I3=0, I4=0, I5=36,758, I6=0, I7=0, I8=0,
I9=0. Every deterministic rerun had the same trace hash. After removing the
simulator artifacts above, every remaining violation belongs to I5 and is
classified below. Shares are calculated over the 36,758 I5 violations.
Seed counts overlap because one seed can expose multiple classes.

| Rang | Foutklasse | Seeds | Schendingen / aandeel | Kleinste voorbeeld en spoor | Beste kernhypothese |
|---:|---|---:|---:|---|---|
| 1 | `I5-BLOCKED-PLANNED-NO-HUMAN` | 1,153 | 15,118 / 41.13% | seed 1848: N=5, 1 plaats/host, 1 pool, 1 crash; tick 1 policy-`ReplanBatch`, tick 2 `IEventSink.WriteAsync` crasht ná schrijf, daarna blijven alle 5 plekken `Planned` terwijl alleen globale meldingen worden herhaald | `Reconciler.ReleaseEligibleBatches` sets `Skipped`; `ShiftOutOfFailedRegions` only handles explicit outage signals, so K1/quota/policy block does not relocate or terminate the seat |
| 2 | `I5-RESTART-PLANNED-STALL` | 652 | 13,171 / 35.83% | seed 1235: N=5, 8 plaatsen/host, 1 pool, 5 crashes; repeated `IClock.GetUtcNowAsync:before`, then only observation actions; places stay `Planned` | denied probe/governor reservation is not persisted in `TickRunner.ReserveProbeBatchAsync`; incomplete observation triggers `Reconciler.ProcessExam`'s Observe-only return |
| 3 | `I5-RESTART-CREATING-STALL` | 952 | 3,583 / 9.75% | seed 703: N=5, 7 plaatsen/host, 1 pool; tick 1 `ClaimCreate`/`ReleaseBatch`, crash before `IComputeGateway.ObserveAsync`, thereafter only Observe and the seat ends `Creating` | same restart-governor liveness defect, with a persisted `BeforeCreate` claim |
| 4 | `I5-ORPHAN-VM` | 454 | 2,297 / 6.25% | seed 788: N=5, 10 plaatsen/host, 2 pools; quota replan and 5xx/time-out, the completed VM remains after the quiet period without a Ready owner | `Reconciler.ProcessSeat` adopts/handles late operational evidence before `TryProcessCleanup`, while the retained `SeatCleanupIntent` never reaches a delete |
| 5 | `I5-PLANNED-NO-ESCALATION` | 29 | 1,429 / 3.89% | seed 510: N=16, 2 plaatsen/host, 3 pools; tick 25 probe failures and human notifications, then later batches/seats remain `Planned` | `ReleaseEligibleBatches`/`PreviousTrancheEvaluated` does not turn a stalled batch into a seat-level terminal/human decision |
| 6 | `I5-READINESS-STALL` | 222 | 1,143 / 3.11% | seed 788: after server error/timeout, VM reaches Provisioned/Registering/Probing but never becomes Ready, Failed, or Abandoned | readiness timeout plus late-adoption cycle in `ProcessOperationalObservation` and `ProcessSeat` |
| 7 | `I5-CREATING-STALL` | 4 | 14 / 0.04% | seed 79: N=54, 1 place/host, 4 pools, no crash; tick 59 mass `AgentNotRegistered` failures/adoptions, one create remains `Creating` | operation timeout/retry recovery in `TickRunner`/`ProcessTimeout`; likely action-cap starvation after large follow-up batches |
| 8 | `I5-FAILED-NO-HUMAN` | 2 | 2 / 0.01% | seed 1288: N=28, 2 plaatsen/host, 2 pools, crashes at `IClock` in ticks 2 and 4; seat 12 ends Failed while no notification is stored | failure claim can persist before its `NotifyHuman` action/event survives the restart; replay does not re-derive the ladder notification |
| 9 | `I5-RELEASED-NO-HUMAN` | 1 | 1 / <0.01% | seed 235: N=98, 9 plaatsen/host, 2 pools; seat 5 ends Released and VMs 15/16 are unowned | release/cleanup transition is accepted without an exam-level operator explanation, and active VM ownership is no longer consistent |

The first 20 seeds per class are emitted by `rise-sim`; JSON carries the
same lists and bounded trace excerpts. Fix-4 seeds 1235, 1848, 703, 788,
510, 79, 1288 and 235 are now ordinary regression tests and require no
environment variable. `Fuzz_20000Seeds_Completes` remains gated by
`RISE_RUN_SLOW_FUZZ=1`.

Fix-5 campaign after the core and harness corrections:

```text
dotnet run --project src\Rise.Sim\Rise.Sim.csproj -c Release -- --fuzz --seeds 2000
```

Result: I1=0, I2=0, I3=0, I4=0, I5=0, I6=0, I7=0, I8=0, I9=0; no fault
classes and no failing seeds. The two-hundred-seed unit campaign also asserts
that `FaultClasses` is empty, so future reintroduction of any I5 class fails
the normal test suite.

## Open points

- A production adapter should decide how in-guest probe reads and starts are
  reserved after the probe-reservation finding is repaired.
- A durable report store may need a port extension for raw response headers
  beyond the three ARM remaining values currently represented.
- The simulator does not model AVD draining writes, cross-cell ownership,
  heartbeats, or failover because B1c-ii excludes those.
- `--shrink` is intentionally omitted. Every report already includes the first
  20 failing seeds, a stable trace hash, and bounded excerpts for the first
  three failures; seed 1 is a small, direct reproduction.
