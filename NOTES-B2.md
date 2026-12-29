# B2 implementation notes

## Design choices

- The production allow-list is loaded from `src/Rise.Runner/allowed-subscriptions.json`.
  A missing, empty, or malformed file is a safety failure. The public example
  contains only `00000000-0000-0000-0000-000000000000`. Before a real local
  proof, replace that placeholder with the intended subscription GUID and put
  the same GUID in the private `run.json`; no real subscription is committed to
  the public source.
- `run.json` requires an explicit `owner` of 1-32 ASCII letters, digits, `-`, or
  `_`. The runner has no default and uses that value for every
  resource-group, VNet, NIC, VM, and disk `owner` tag. Public examples use
  `rise-proof-owner`.
- B2 uses newer stable Microsoft Learn API versions than the V-01 capture where
  Learn currently lists one. These are:
  - Compute VMs and VM Run Commands: `2026-04-01`.
  - Network interfaces and virtual networks: `2026-05-01`.
  - Resource groups: `2025-04-01`.
  - Resource SKUs: `2021-07-01`.
  - Compute usages: `2026-04-01`.
  - Policy assignments: `2026-07-01`.
  - Subscription access check: `2022-12-01`.
  The request-shape and error-translation tests exercise these constants. Source
  pages were checked on 20 December 2026 at
  `https://learn.microsoft.com/en-us/azure/templates/microsoft.compute/virtualmachines`,
  `microsoft.network/networkinterfaces`, `microsoft.network/virtualnetworks`,
  `microsoft.resources/resourcegroups`, the Compute Resource SKUs/Usage REST
  references, `microsoft.authorization/policyassignments`, and
  `https://learn.microsoft.com/en-us/rest/api/resources/subscriptions/get?view=rest-resources-2022-12-01`.
- The V-01 response bodies are copied as fixtures and are never rewritten. The
  adapter deliberately passes the quota error as `OperationNotAllowed`; the Core
  classifier interprets its text as quota evidence.
- An ephemeral 2048-bit RSA key is generated in process memory for each
  deterministic VM name. Only an OpenSSH public key is serialized. The private
  key is disposed after public-key construction and never enters a request,
  report, log, or file. This is intentionally nondeterministic cryptographic
  material and is the only production input-dependent nondeterminism.
- Image selection uses the observed `HyperVGenerations` capability. `V2` selects
  `22_04-lts-gen2`; otherwise the adapter selects `22_04-lts`. The L2 K1 image
  proof is the observed SKU capability plus this deterministic selector; the VM
  PUT remains the final Marketplace proof.
- A subnet is marked proven only because `AzureRunController` successfully
  completes the regional VNet PUT and constructs the deployment scope from that
  resource ID. The capacity provider does not infer subnet proof from a name.
- Retail price pages are cached in-process for 30 minutes. A failed or empty
  Retail Prices response uses the configured per-size fixed estimate and emits a
  `priceSource` that explicitly names it as an estimate. A run with no configured
  fallback cannot silently continue.
- K1 is cached by component and subscription/region. Compute SKU pages are
  parsed once and retained for at most 15 minutes; usage (regional and per VM
  family) is retained for at most 20 seconds. A VM failure with
  `SkuNotAvailable`, or quota evidence
  (`QuotaExceeded`/`OperationNotAllowed` with quota text), invalidates both K1
  caches for that region so the next tick performs fresh reads. Price cache TTL
  remains 30 minutes.
- Regional usage and SKU reads start together, and regions are started together
  with `Task.WhenAll`. Unique Retail Prices reads are also parallel. Warm-cache
  K1 calls issue no ARM requests and return an empty `CallCosts` list.
- The proof planner uses a zero-percent fixed buffer with target `0.01` so the
  20-VM hard admission bound is not consumed by spare VMs. The ladder still owns
  retries and replaces attempts under the same `BoundedComputeGateway` total-VM
  cap. Its proof rollout-attempt factor is 2.0 so the intended policy fallback
  can issue one replacement per initial VM without weakening the independent
  20-name cap.
- The proof planner models `maxMinutes` as the L99 lead time. The Planner
  therefore computes `S0` at the run start instead of scheduling the first batch
  at the deadline. The Core reconciler receives `rolloutStartedAtUtc` from the
  same start time.
- `TickRunner` requests probe evidence for `Creating` seats. The adapter skips a
  Run Command while the seat is still in `BeforeCreate`; a Run Command PUT 404
  is also treated as no evidence yet, not as an ARM protocol failure. This
  closes the port interaction gap that could otherwise repeatedly probe a VM
  before the first NIC/VM PUT and leave the seat unable to advance.
- `--dry-run` is deliberately offline: it creates a synthetic K1 answer from the
  validated config, runs the real Planner, and prints the intended calls. It
  does not construct an Azure client or obtain a token.
- `--check-access` validates the config and allow-list before constructing a
  client. It performs exactly one authenticated
  `GET /subscriptions/{id}?api-version=2022-12-01` and prints HTTP status,
  display name, and subscription state. It creates no resource group, ledger
  report, event file, or any Azure write.
- If `RISE_ARM_ACCESS_TOKEN` is non-empty, the runner uses it in memory as the
  first credential choice. The token is short-lived and is intended only for
  controlled local proofs; it is never logged, included in report/evidence, or
  written to disk. If the variable is absent, the existing non-interactive
  `DefaultAzureCredential` chain is used.
- An environment token is static and cannot be refreshed. A 401 with
  `ExpiredAuthenticationToken` or `InvalidAuthenticationToken` stops the
  run, records known resource groups in the report and `cleanup-needed.txt`,
  and emits a clear manual-cleanup instruction. For
  `DefaultAzureCredential`, the client constructs a fresh chain once and
  retries the rejected ARM request.
- `--check-access` also prints a known token expiry in UTC. JWT `exp` is used
  for the environment token; an opaque token reports unknown.
- Without `RISE_ARM_ACCESS_TOKEN`, the first credential is
  `AzureCliCredential` configured with the exact config subscription and a
  30-second process timeout. On Windows Azure.Identity resolves `az.cmd` from
  PATH. This is followed by environment, workload identity, managed identity,
  Visual Studio, Visual Studio Code, Azure PowerShell, and Azure Developer CLI.
  The chain caches the acquired token and refreshes it five minutes before
  expiry. The selected source and known expiry are exposed by `--check-access`.
- Policy-deny probes are empty VNet PUTs at the target resource-group scope.
  A successful probe is deleted and confirmed before the five-second delay;
  twenty failed activation probes stop the run and enter the cleanup path.
- Cleanup has an independent 30-minute overall token that starts only after
  the work watchdog has ended and is not linked to that token. Every
  resource-group DELETE is issued concurrently and receives its own 20-minute
  confirmation deadline.
- Resource-group cleanup reports three distinct outcomes: `DeletedConfirmed`,
  `DeleteAcceptedPending` (HTTP 202 but asynchronous Azure deletion not yet
  confirmed), and `DeleteNotAccepted` (manual cleanup). Pending/rejected groups
  are also written to `cleanup-needed.txt`.

  The observed `04:48:53` cancellation in the healthy run was therefore the
  cleanup budget after a `04:28:53` cleanup start, not the work watchdog. The
  fix removes the sequential 5+15-minute use of one budget by starting all RG
  deletes together.
- `rise-run` writes an in-memory/in-file JSON-lines event stream and emits JSON
  plus Dutch-text reports. The JSON evidence contains sanitized method, URI,
  status, correlation ID, ARM remaining buckets, global writes, and Compute
  resource buckets; bearer tokens are never recorded.
- Live work writes each ARM start/completion and each major phase to stdout and
  immediately flushes the same line to `<examName>-calls.log`. A completed ARM
  line contains a query-free path, API version, HTTP status, duration,
  `x-ms-request-id`, correlation ID, and remaining-call headers.
- Every Run Command GET emits `provisioningState`,
  `instanceView.executionState`, exit code, and short output/error excerpts.
  Each tick also emits one Seat line with state, operation phase, and the
  concrete readiness blocker.
- Probe success requires `executionState=Succeeded`, exit code 0, and the
  `rise-probe-ok` marker somewhere in stdout. The marker may follow warning
  lines or line endings. Run Command deletion is not awaited or required for
  readiness; the resource group cleanup removes any retained Run Command.
- The overall work watchdog is `maxMinutes + 3` and covers provisioning, K1,
  planning, and ticks. Provisioning LRO waits are bounded at 10 minutes and
  perform a direct resource GET when an operation timeout expires. Resource
  group deletion remains bounded at 20 minutes.
- The runner initializes each governor bucket at its normal effective capacity
  for the new run. The Core then applies its normal refill, reservation,
  throttle, and response-header rules. This avoids treating a fresh run as
  having zero starting tokens for every Network/Compute/ARM bucket.
- Every tick summary reports completed ARM calls by ledger kind. A warm K1 tick
  therefore shows no `ComputeUsage`/`ComputeSku` entries, while VM observation
  normally shows one `VirtualMachine` list call per selected region.

## Fault scenario attempt bounds

- `example-healthy.json`: 8 initial B1s VM names, split four/four across
  `westeurope` and `swedencentral`. With no injected failure, the scenario needs
  at most 8 unique VM names.
- `example-policy-deny.json`: the planner places all 8 B1s VMs in the cheaper
  `swedencentral` pools (4 per zone). Policy denial can replace each with one
  `westeurope` attempt, for at most 16 unique VM names. The 20-name gateway cap
  remains binding.
- `example-overstate-quota.json`: the planner reports 40 free vCPUs in
  `westeurope` and places 12 B2s VMs there (6 per zone). The real 20-vCPU
  regional quota permits 10 B2s VMs, so at most the remaining 2 fail with quota
  evidence and each receives one `swedencentral` replacement: at most 14 unique
  VM names.

## Gaten in de poorten

- The B1c-i-fix-2 port now exposes global subscription writes and parsed
  `x-ms-ratelimit-remaining-resource` entries. The adapters populate both
  through the same exact response metadata and retain the raw strings in the
  live ledger.
- `PortCallResult<T>` has no Azure `target` or `additionalInfo` field. Code and
  message are passed through; the full policy fixture evidence remains only in
  the fake response test and the HTTP log does not retain the response body.
- `PoolCapacityAnswer` has no image-generation or zone-detail field. The adapter
  keeps the SKU profile in `AzureSkuProfileStore`, keyed by the full `PoolKey`,
  and the Compute gateway consults that side channel.
- `OperationReference` carries one opaque URI but does not record whether Azure
  supplied `Azure-AsyncOperation` or `Location`. The adapter therefore polls the
  URI and interprets `status`, `provisioningState`, or final-resource semantics.
- The Core state has no resource-group, VNet, or subnet reference. The runner
  maintains an immutable `AzureDeploymentScope` outside the Seat state and keeps
  it identical for all gateway calls in one subscription/region.
- `IProbeGateway` has no `enabled` flag and no durable probe handle. The adapter
  uses `rise-probe-v1-{attempt}` as idempotent evidence identity. In disabled
  mode it reports successful evidence without an HTTP call so `avd.enabled=false`
  can still make a running VM Ready.
- `IProbeGateway` receives no VM observation alongside the seat. The adapter
  uses `SeatOperationPhase.BeforeCreate` to suppress the probe until an external
  create has been submitted; this is the bounded adapter-side workaround for
  the Core asking a probe for `Creating` seats.
- `IIdentityGateway` is called by cleanup even in the non-AVD path. The disabled
  implementation confirms identity deletion for every supplied VM name because
  no identity resource was created by this proof.
- `DeleteResourceGroupAsync` returns `ComputeOperationResult`, not a distinct
  resource-group deletion result. The adapter only returns `Succeeded=true`
  after its `Location`/`Azure-AsyncOperation` has completed or the group is 404.
- `ISeatStore` has no durable production implementation in this build; the runner
  uses the supplied in-memory store as permitted by the L2 proof contract.

## Open points

- This builder performed no Azure request, including no read-only call. The parent
  session must perform the safety review and V-01 proof.
- The selected current API versions are newer than the V-01 capture; the proof
  must confirm that Azure accepts every body at the selected versions before any
  release outside this controlled run.
- Fixed fallback prices are operator-configured estimates. They are safe for the
  cost ceiling but are not billing evidence.
- The `DefaultAzureCredential` fallback is intentionally non-interactive. The
  proof identity still needs the least-privilege rights to create/delete the
  tagged proof groups, policy assignments at those group scopes,
  VMs/NICs/VNets/disks, and Run Commands. The static-token path is an alternative
  for local proofs, not a production token store.

## Hang diagnosis from the first healthy proof

- The runner used `maxMinutes` as the exam deadline while giving the Planner an
  L99 lead time of zero. The Planner therefore calculated the first batch start
  at the deadline. Until then, ticks could only refresh K1 and list VMs, which
  exactly explains a long visually idle period after both VNets succeeded.
- Even when a batch became due, `TickRunner` requests a probe for a seat in
  `Creating/BeforeCreate`. Without the adapter workaround, a Run Command PUT
  against a VM that did not yet exist could keep the observation incomplete and
  prevent the external create. The new fake pipeline test now proves the complete
  RG → VNet → K1 → plan → tick → NIC path.

## Hang diagnosis from the second healthy proof

- The second run did not fail K1 entitlement, equivalence, pool matching, or
  `validitySeconds`. Claims were persisted because local actions happened while
  the observation phase still fitted inside the tick.
- The next external action was skipped by `TickRunner`'s real-clock check after
  the long sequential K1/observation phase had consumed the 25-second tick
  budget. The Core left the claimed Seat in `BeforeCreate`, so no NIC/VM PUT was
  issued. There was also unnecessary startup delay from zero-filled governor
  buckets for the first create.
- The fix is structural rather than loosening `requireFreshK1`: cached K1
  snapshots are assembled at the tick time, so the 120-second answer remains
  fresh; slow 5-second SKU reads are cached for 15 minutes; usage is refreshed at
  20-second intervals; and all regional reads are parallel. The end-to-end fake
  test proves that a 5-second virtual SKU read plus 0.4-second usage still
  reaches its first NIC PUT by tick 3.

## Readiness diagnosis from the fourth healthy proof

- The VM and Run Command writes succeeded; the likely readiness blocker was in
  the adapter evidence parser, not in the Core. It required the complete
  `instanceView.output` string to equal `rise-probe-ok`. Azure Run Command may
  prepend a warning or extension banner and/or retain line endings, so a valid
  marker was rejected.
- The parser now validates only a successful `executionState`, exit code 0, and
  marker presence in stdout, while retaining the latest attempt/time for
  `ProbeObservedAtUtc`. A TickRunner integration test proves that this produces
  a Ready Seat with AVD disabled.
- A successful Run Command previously triggered a synchronous DELETE and
  long-running delete poll before returning the probe observation. That delete
  is not readiness evidence and no longer gates `Ready`; the resource may remain
  until resource-group cleanup.

- A managed Run Command GET requires literal `$expand=instanceView` to return
  `properties.instanceView`; without it, Azure returns no execution state and
  the probe remains incomplete even after `Succeeded`.
- VM list observation already uses `statusOnly=true`, which supplies VM
  `instanceView.statuses` (and therefore `VM running`) without an additional
  `$expand`; call logs now show only the safe GET `$expand`/`$filter` query.

## Authentication and readiness diagnosis after the fourth healthy proof

- The production credential chain is now subscription-aware. Without
  `RISE_ARM_ACCESS_TOKEN`, `AzureCliCredentialOptions.Subscription` is set to
  the validated config subscription before the CLI is asked for a token. This
  avoids the Azure Lighthouse wrong-issuer path where the CLI otherwise uses
  its default subscription context.
- The Azure CLI token is cached in the chain and refreshed five minutes before
  expiry. A 401 `ExpiredAuthenticationToken`,
  `InvalidAuthenticationToken`, or `InvalidAuthenticationTokenTenant` is
  retried once with a newly created chain.
- For a static environment token, the same 401 is terminal. The runner writes
  every known proof resource-group name to `cleanup-needed.txt` and to the
  report, marks cleanup `ManualRequired`, and exits with an explicit manual
  cleanup instruction. It does not continue ticking with known authentication
  failure.
- A fake `az.cmd` test verifies the exact `--subscription` argument, in-memory
  token caching, the five-minute refresh threshold, and no token leakage.

## Fix-4 adapter compatibility

- Fix 4 canonicalizes `PoolKey.VmSize` to lowercase. The eight adapter
  regressions were therefore comparisons and dictionary lookups that retained
  ordinal, display-case assumptions (`Standard_B1s` versus `standard_b1s`).
  Safety validation remains the same fixed allow-list, but the set and dry-run
  price lookup are now case-insensitive.
- Azure request payloads and Retail Prices filters convert the canonical pool
  value back to the ARM spelling (`Standard_B1s`, etc.). No VM-size, count,
  cost, subscription, or resource-scope boundary changed.
- The existing fake E2E again proves that the normalized core `PoolKey` reaches
  a NIC PUT within the first three ticks; watchdog, cleanup, and dry-run remain
  covered.

## ARM resource IDs and HTTP error visibility

- ARM JSON bodies contain root-relative resource IDs only. Request URIs still
  combine `https://management.azure.com` with that path, while NIC subnet IDs,
  VM NIC IDs, and the policy-definition ID begin with `/subscriptions/` or
  `/providers/`. `AzureDeploymentScope` rejects an absolute subnet URL.
- Tests enumerate every `id`/`*Id` string in the NIC and VM bodies and verify
  the exact relative-ID field set. The policy-assignment body is checked
  separately so controller-owned ID fields cannot regress.
- For every ARM status `>= 400`, the live evidence now carries the Azure error
  code plus a sanitized 300-character message excerpt. `calls.log` emits it
  immediately. Embedded ARM resource IDs are replaced with `<resource-id>`;
  bearer tokens and repeated subscription values are not logged.

## Bevindingen in de beslislaag

- Geen echte kernfout gevonden voor deze compatibiliteitsronde. De 8 falende
  adaptertests waren veroorzaakt door de ontworpen, additieve fix-4
  normalisatie van VM-maten; de adapters zijn daarop aangepast. Daarom is geen
  `KnownIssue`-overslag toegevoegd.

## Bekende fouten — review ronde 1

Bron: het bevindingenbestand van de toetsing (ronde 1, gpt-6.2-sol) in de werkmap van het project. Het staat niet in deze repository.

- B01 (blokkerend) — bestaand/onnabelijk eigen resource group kan worden
  bijgewerkt of verwijderd; `AzureRunController.cs:63–91`, `RiseRunApplication.cs:527–558`.
- B02 — VM-grens telt namen, niet volledige resource-ID's en niet over
  processen; `BoundedComputeGateway.cs:14–15,34–64`.
- B03 — scope-validatie en uitvoering normaliseren lettercase/spaties niet
  consequent; `RunnerSafety.cs:94–101,181–199`, `AzureRunController.cs:62–83`.
- B04 — iedere policy-403 kan ten onrechte als bewijs van de eigen assignment
  gelden; `AzureRunController.cs:107–114,154–200`.
- B05 (blokkerend) — log-/report-redactie is niet uniform voor nextLink, LRO,
  fouttekst, probe-output en JSONL; `ArmHttpClient.cs:833–913`,
  `RunReport.cs:139–147,224–229`.
- B07 (blokkerend) — LRO `200 Failed`, poll-404 zonder resource read-back en
  foutieve 202-fallback kunnen als cleanupbevestiging gelden;
  `AzureComputeGateway.cs:435–456`, `ArmHttpClient.cs:529–585`.
- B08 — poll-429/Retry-After, absolute LRO-deadline en onzeker netwerkbeheer
  worden onvoldoende afgedwongen; `ArmHttpClient.cs:452–464,518–585`.
- B09 — VM power state is via RG-list/statusOnly mogelijk niet betrouwbaar;
  `AzureComputeGateway.cs:184–225,839–844`.
- B10 — K1 houdt alleen regionaal core-quota bij, niet familiewijde vCPU-quota;
  `AzureCapacityProvider.cs:234–253,317–341`. Opgelost: het vrije quotum van een
  pool is het laagste van het regionale en het familiequotum.
- B11 — SKU-zones en regioscoping van restrictions kunnen K1 en Create
  uiteen laten lopen; `AzureCapacityProvider.cs:267–280,600–652`.
- B12 — Retail Prices leest `priceType` terwijl de responsecontractvorm `type`
  is; `AzureCapacityProvider.cs:513–545,695–718`. Opgelost: de adapter leest
  `type` en slaat de Spot- en Low Priority-meters over.
- B13 — malformed ARM JSON kan als generieke exception ontsnappen;
  `RunCommandProbe.cs:291–355`, `AzureComputeGateway.cs:679–696`.
- B14 — sequentiële cleanup kon één gedeeld budget uitputten; voor fix-4 zijn
  DELETE's parallel en per groep begrensd (`RiseRunApplication.cs:527–599`,
  `CleanupGuard.cs:26–43`).
- B15 — kill/crash mist een duurzaam intent-/herstelregister;
  `RiseRunApplication.cs:389–391,639–672`, `AzureRunLedger.cs:25–47`.
- B16 — gedeeltelijke cleanup kan onvolledige of te brede herstelstatus leveren;
  `RiseRunApplication.cs:507–602`, `RunReport.cs:214–229`.

`bevindingen-B2-code-ronde1-grok.md` was bij deze oplevering nog niet aanwezig;
grok-punten kunnen daarom pas in een volgende fix-sessie worden toegevoegd.
