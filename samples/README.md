# RISE plan samples

All IDs, subscriptions, prices and workload names in these files are
illustrative. They are not Azure customer data.

Run from the `build` directory:

```text
dotnet run --project src\Rise.Plan\Rise.Plan.csproj -c Release --no-build --
  --exam samples\1000-two-regions\exam.json
  --pools samples\1000-two-regions\pools.json
  --params samples\1000-two-regions\params.json
  --format json
```

`rise-plan` accepts `--stats <file>` as an optional cohort input. The default
text format is Dutch. `--explain` adds the rule or parameter that determined
each choice; `--format json` always contains that explanation.

`--sensitivity` is an explicit sensitivity-analysis mode. In normal mode a
probe weight of `1.00` is rejected; with this option it is accepted, as
required for the R4/M5/M8 sensitivity rows. JSON still serializes the same
English, culture-independent schema.

Input JSON is strict: unknown fields are errors, K1 eligibility booleans are
required, and null list entries are reported as field errors. The process exits
non-zero without a stack trace.

## Exam input

`exam.json` maps to `ExamSpecification`. The fields implement the
specification from design §5.10 and the K2 requirements:

| JSON field | Meaning |
|---|---|
| `examId` | pseudonymous exam ID |
| `requiredPlaces` | required number of student places `N` |
| `placesPerHost` | places served by one VM; the buffer is calculated in VMs/hosts |
| `deadlineUtc` | deadline `D`; the parsed offset must be zero (UTC only) |
| `durationSeconds` | exam duration |
| `preBufferSeconds`, `postBufferSeconds` | desired readiness margin before `D` and teardown margin after the exam |
| `timeZone` | display time zone for the exam |
| `seatGroups` | place groups; their sizes must add up to `requiredPlaces` |
| `allowedRegions` | regions allowed for placement |
| `residencyRequirement` | residency constraint used by K1 |
| `image.name`, `image.galleryVersion` | required image profile and gallery version |
| `image.inGuestProbe` | in-guest readiness probe identified by the image profile |
| `workload` | vCPU, memory, GPU and disk requirements without selecting an Azure VM SKU |
| `equivalenceClasses` | VM classes that E5 declares equivalent |
| `studentGroupId` | opaque group ID; not a person or result |
| `buffer` (optional) | `BufferParameters` snapshot; omitted means the B1a default |

## Pool/K1 input

`pools.json` is an array or `{ "pools": [...] }`. Each item maps to
`PoolCapacityAnswer` and contains the pool key
`subscriptionId|region|zone|vmSize`, `equivalenceClass`, `vmFamily`, free quota
in vCPU (`freeQuotaVCpus`), vCPUs per VM (`vCpusPerVm`), entitlement and all
gating booleans (`restricted`, `policyAllowed`, `imageReplicaReady`,
`subnetProven`, `residencyAllowed`), price and price source/timestamp, and the
assessment timestamp plus `validitySeconds`. The K1 response is a snapshot and
must already avoid double-counting a shared quota budget. `bindingLimitation`
and the optional quota/access request deadline preserve the K1 explanation.

## Cohort input

`stats.json` is an array or `{ "cohorts": [...] }`. A `CohortKey` contains
region, VM size, batch-size class and `dayUtc` (the UTC day on which the
attempt started). A numeric `batchSizeClass` is classified through PI-69's
boundaries (`1-25`, `26-100`, `101-250`, `251-1000`, `1001+`); a class name
can also be supplied directly. At `cohortGranularity: "pool"` the key
additionally contains subscription and zone. Evidence from every retained day
of the matching class is aggregated before applying the strength cap.
Evidence is the B1a `BufferEvidence`:
`firstAttempts`, `firstFailures`, `probeAttempts`, `probeFailures`.
Replacement attempts are intentionally absent. A missing key means no
evidence.

## Planner parameters

The defaults are `maxPoolShare: 0.5` (50%), `minPools: 2`,
`batchSizeFraction: 0.25`, `maxHostsPerPool: 5000`,
`headroomSeconds: 0`, and the documented 80% ARM/Network/Compute limits.
`maxHostsPerPool` is accepted only through the AVD platform maximum of
10,000. Optional `maxVmsPerExam` and `maxVmsPerSubscription` implement the
TD-20 admission ceilings; a plan that crosses a configured ceiling is marked
infeasible and reports each violation. `maxHostPoolsPerWorkspace` defaults to
400, the AVD workspace limit.
`cohortGranularity` is `regionSize` (the design default) or `pool`; the former
name `cohortKeyLevel: "regionVmSizeBatch"` remains accepted as an alias.
`batchSizeClassLimits` defaults to `[25, 100, 250, 1000]`.
`belowTargetAction` is `warn` by default; `block` prevents release. A warned
plan remains mathematically infeasible (`isFeasible=false`) but is released
(`isReleased=true`) and identifies the warning.
`planningTimeUtc` is required for release because otherwise K1 freshness cannot
be established. Optional `preferredPools` is an ordered list of pool stable
IDs or subscription IDs. It precedes cost but never precedes the target.
`l99Seconds` is deliberately nullable: if absent, the plan has no fabricated
S0 and no complete VM-cost estimate. `preBufferSeconds` can override the exam
snapshot. `throughput`, `variableCosts`, `planningTimeUtc`, cohort key scope and
the B1a `buffer` parameters can be supplied explicitly.

The adaptive buffer follows D-023: without `startBasisPoints` there is no
implicit cap, so `k = max(floor, calculated)`. If the operator explicitly
sets `startBasisPoints`, that fixed basis-point value is a cap. `fixedPercentage`
selects the percentage itself; `calculated` selects the probability-derived
value without the floor. Fixed mode can alternatively set `fixedExtraVms`.
Subscription IDs and VM sizes are canonicalized to lower case; regions are
lower case without whitespace. Region, class and seat-group lists are emitted
in stable order regardless of their JSON input order.

The full plan contains pool allocation and buffer attempts, host-pool splits,
batches and release times, S0, buffer probability and distance, throughput,
cost components, assigned and K1-entitlement coverage per failure domain,
uncovered residual risks, VM-admission violations, K1 dispositions and every
choice with its rule or parameter.

## Samples

| Directory | Scenario | Expected output |
|---|---|---|
| `1000-two-regions` | 1,000 places across two regions | `expected.json` |
| `100-places` | 100 places with cohort observations | `expected.json` |
| `5000-places` | design-scale 5,000-place exam | `expected.json` |
| `blocked-pool` | cheapest pool has a restriction and is skipped | `expected.json` |
| `below-target` | quota is sufficient for base VMs but leaves no buffer capacity | `expected.json` |

## Requirements-mode sample

`requirements-demo` is the input of `rise-plan --requirements`. It has no
`expected.json`: the tests check the outcome and the structure, not every byte.
All IDs are zero GUIDs and all prices are made up.

| File | Meaning |
|---|---|
| `requirements.json` | what a person states: `requiredVms`, `billableHours`, the range of `vCpus` and `memoryGiB`, GPU, platform requirements, `fairness` (burstable, lowest series version, processor vendor) and optional `settings`. It never names a VM size, a region, a zone or a disk controller; `rise-plan` refuses those fields (`imageSupportsNvme` too: the image says that) |
| `subnets.json` | the existing subnets that a person designates, by `resourceId`, with what only a person knows: the egress path, its `envelope` from the network team (all three limits), the `proof` state and, optionally, `reservedAddresses` (addresses that other work will use soon and that the usages do not show yet). It has no `region` and no `addresses` field: `rise-plan` refuses them |
| `catalog\subnets.json` | the region and the addresses of those subnets as Azure gives them (the location of the virtual network and its usages), and the optional `intake`: `provisioningState`, `delegations` (service names), `customDnsServers` and `peeringsNotInSync` (counts, so no DNS addresses or peering names). A catalog without `intake` still works; `rise-plan` then says that the intake data is missing. An `intake` with a field missing is refused |
| `catalog\<subscriptionId>\<region>\skus.json` | the Resource SKUs API (`Microsoft.Compute/skus`): sizes, zones and the restrictions of the subscription |
| `catalog\<subscriptionId>\<region>\usages.json` | the Compute usages API: the regional vCPU total and one row per VM family |
| `catalog\prices\<region>.json` | the Azure Retail Prices API: hourly prices per size |
| `catalog\images.json` (optional) | the designated images and their features as Azure gives them: `[ { "reference": ..., "features": [ { "name": "DiskControllerTypes", "value": "SCSI, NVMe" } ], "regions": [ "westeurope" ] } ]`. `DiskControllerType` counts too. The image decides which disk controllers a VM can use; an image without the feature supports SCSI only, and without the file SCSI is assumed. `regions` (optional, names such as `westeurope` or `West Europe`) lists where a gallery version has a finished replica: a subnet in another region does not take part. Without `regions` the image is available everywhere (a Marketplace image). The order is the order of preference |
| `catalog\collected.json` (written by the collector, absent in this sample) | the pairs of subscription and region, and the regions with prices, that the collector finished; `rise-plan` refuses what is not listed |
| `evidence.json` (optional) | first attempts and failures per region and size, which move the buffer calculation |

`tools\Collect-AzureCatalog.ps1` saves everything in `catalog` from Azure with
read-only requests, starting from the subnet file. It first removes what an
earlier run left in that folder. Keep that output outside the repository.

The tests run each sample and compare its JSON output byte-for-byte.
`expected.json` contains the exact JSON and one LF terminator.

The human-readable text always uses Dutch decimal and thousands separators,
uses "batch" and "doelkans", and is independent of the machine culture.

When planner behavior changes intentionally, regenerate all snapshots with:

```text
pwsh -NoProfile -File tools\gen_expected_plans.ps1
```

The independent values in `IndependentOracleTests.cs` are deliberately not
read from these snapshots.
