using System.Collections.Concurrent;
using Rise.Core.Ports;

namespace Rise.Core.Runtime;

/// <summary>
/// Instellingen voor de imperatieve tickuitvoer.
/// </summary>
public sealed record TickRunnerOptions
{
    public TickRunnerOptions(
        int maxConcurrentCalls = 32,
        double tickBudgetSeconds = 25)
    {
        if (maxConcurrentCalls <= 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxConcurrentCalls));
        }

        if (!double.IsFinite(tickBudgetSeconds)
            || tickBudgetSeconds <= 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(tickBudgetSeconds));
        }

        MaxConcurrentCalls = maxConcurrentCalls;
        TickBudget = TimeSpan.FromSeconds(tickBudgetSeconds);
    }

    /// <summary>
    /// Maximaal aantal externe aanroepen tegelijk; 1 geeft vaste uitvoervolgende.
    /// </summary>
    public int MaxConcurrentCalls { get; }

    /// <summary>
    /// Harde reken-/klokgrens voor één tick.
    /// </summary>
    public TimeSpan TickBudget { get; }

    public static TickRunnerOptions Default { get; } = new();
}

/// <summary>De poorten voor de hoststappen van VM tot Ready.</summary>
/// <param name="Lifecycle">Herstarten en de login-extensie.</param>
/// <param name="Guest">Stappen in de VM via Run Command.</param>
/// <param name="AvdCommands">Registratietoken en drain-modus.</param>
/// <param name="ExamObjects">Host pool, app-groep en workspace van het examen.</param>
public sealed record HostStepPorts(
    IVmLifecycleGateway Lifecycle,
    IGuestGateway Guest,
    IAvdCommandGateway AvdCommands,
    IAvdExamObjectsGateway ExamObjects);

/// <summary>
/// Aanvullende, externe invoer voor één examen-tick.
/// </summary>
public sealed record TickRequest
{
    public TickRequest(
        string examId,
        ReconcileParameters? parameters = null,
        IEnumerable<RegionOutageSignal>? regionOutages = null,
        ReconcileRiskSignal? risk = null,
        DateTimeOffset? rolloutStartedAtUtc = null,
        IEnumerable<ReconcilePoolDecision>? poolDecisions = null,
        AvdExamObjectsRequest? examObjects = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (rolloutStartedAtUtc is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException(
                "The rollout start must be in UTC.",
                nameof(rolloutStartedAtUtc));
        }

        ExamId = examId.Trim();
        if (examObjects is not null && examObjects.ExamId != ExamId)
        {
            throw new ArgumentException(
                "The exam objects belong to another exam.",
                nameof(examObjects));
        }

        ExamObjects = examObjects ?? new AvdExamObjectsRequest(ExamId, ExamId);
        Parameters = parameters ?? ReconcileParameters.Default;
        RegionOutages = RecordLists.Copy(regionOutages);
        Risk = risk;
        RolloutStartedAtUtc = rolloutStartedAtUtc;
        PoolDecisions = RecordLists.Copy(poolDecisions);
    }

    /// <summary>Examen dat in deze tick wordt verzoend.</summary>
    public string ExamId { get; }

    /// <summary>Pure reconciliatieparameters voor deze tick.</summary>
    public ReconcileParameters Parameters { get; init; }

    /// <summary>Actuele region outage-signalen.</summary>
    public IReadOnlyList<RegionOutageSignal> RegionOutages { get; }

    /// <summary>Optionele live kansmelding voor FR-K6-05.</summary>
    public ReconcileRiskSignal? Risk { get; }

    /// <summary>Optioneel beginmoment voor de eerste tranche.</summary>
    public DateTimeOffset? RolloutStartedAtUtc { get; }

    /// <summary>Verse K6-besluiten om een pool te blokkeren of vrij te geven.</summary>
    public IReadOnlyList<ReconcilePoolDecision> PoolDecisions { get; }

    /// <summary>
    /// De AVD-objecten die in hostmodus vóór de eerste VM moeten bestaan; standaard
    /// heet het examen naar zijn id en is elke omleiding uit.
    /// </summary>
    public AvdExamObjectsRequest ExamObjects { get; }
}

/// <summary>
/// Resultaat van één uitgevoerde actie.
/// </summary>
public sealed record TickActionExecution(
    /// <summary>Pure actie waarvoor de uitvoer is geprobeerd.</summary>
    ReconcileAction Action,
    /// <summary>Voorwaardelijke claimuitkomst; leeg als er geen Seat-actie was.</summary>
    SeatClaimStatus? ClaimStatus,
    /// <summary>Waar als exact één gatewaymethode is aangeroepen.</summary>
    bool ExecutedExternally,
    /// <summary>Waar bij geslaagde lokale overgang of protocoluitkomst.</summary>
    bool Succeeded,
    /// <summary>UTC-moment waarop de actie-uitvoer is afgerond.</summary>
    DateTimeOffset CompletedAtUtc,
    /// <summary>Beknopte reden bij skip, conflict of onzekere uitkomst.</summary>
    string? Detail = null);

/// <summary>
/// Samenvatting van één TickRunner-uitvoering.
/// </summary>
public sealed record TickResult
{
    public TickResult(
        string examId,
        DateTimeOffset startedAtUtc,
        DateTimeOffset completedAtUtc,
        bool tickBudgetExceeded,
        ReconcileResult decision,
        GovernorSnapshot governorState,
        IEnumerable<TickActionExecution> executions,
        int claimConflicts,
        int externalCalls)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        ArgumentNullException.ThrowIfNull(decision);
        ArgumentNullException.ThrowIfNull(governorState);
        if (startedAtUtc.Offset != TimeSpan.Zero
            || completedAtUtc.Offset != TimeSpan.Zero
            || completedAtUtc < startedAtUtc)
        {
            throw new ArgumentException(
                "Tick times must be monotonic UTC values.");
        }

        ExamId = examId.Trim();
        StartedAtUtc = startedAtUtc;
        CompletedAtUtc = completedAtUtc;
        TickBudgetExceeded = tickBudgetExceeded;
        Decision = decision;
        GovernorState = governorState;
        Executions = RecordLists.Copy(executions);
        ClaimConflicts = claimConflicts;
        ExternalCalls = externalCalls;
    }

    /// <summary>Verzoend examen.</summary>
    public string ExamId { get; }

    /// <summary>UTC-starttijd van de tick.</summary>
    public DateTimeOffset StartedAtUtc { get; }

    /// <summary>UTC-eindtijd van de tick volgens de poortklok.</summary>
    public DateTimeOffset CompletedAtUtc { get; }

    /// <summary>Waar als de gemeten tijd de configureerde budgetgrens bereikte.</summary>
    public bool TickBudgetExceeded { get; }

    /// <summary>Pure reconciliatie-uitkomst die als plan voor de uitvoer diende.</summary>
    public ReconcileResult Decision { get; }

    /// <summary>Governorstand na alle uitgevoerde antwoorden en 429's.</summary>
    public GovernorSnapshot GovernorState { get; }

    /// <summary>Stabiel geordende uitvoerresultaten per actie.</summary>
    public IReadOnlyList<TickActionExecution> Executions { get; }

    /// <summary>Aantal plaatsclaims dat door versieconflict is overgeslagen.</summary>
    public int ClaimConflicts { get; }

    /// <summary>Aantal daadwerkelijk uitgevoerde gatewayaanroepen.</summary>
    public int ExternalCalls { get; }

    /// <summary>Gemeten tikduur op de poortklok.</summary>
    public TimeSpan Elapsed => CompletedAtUtc - StartedAtUtc;
}

/// <summary>
/// Imperatieve uitvoerschil rond de pure <see cref="Reconciler"/>.
/// </summary>
public sealed class TickRunner
{
    private readonly Rise.Core.Ports.IClock clock;
    private readonly ISeatStore store;
    private readonly IComputeGateway compute;
    private readonly ICapacityProvider capacity;
    private readonly IAvdGateway avd;
    private readonly IProbeGateway probe;
    private readonly IIdentityGateway identity;
    private readonly IEventSink events;
    private readonly TickRunnerOptions options;
    private readonly SemaphoreSlim tickGate = new(1, 1);
    private readonly SemaphoreSlim governorGate = new(1, 1);
    private readonly SemaphoreSlim followUpGate = new(1, 1);
    private readonly Dictionary<(string ExamId, string Pool), int>
        probeCursors = new();
    private readonly HostStepPorts? hostStepPorts;
    private readonly Dictionary<string, int> hostReadCursors = new(StringComparer.Ordinal);
    // Alleen in het geheugen: na een herstart van de runner wordt een nieuw token uitgegeven.
    private readonly ConcurrentDictionary<string, AvdRegistrationToken> registrationTokens =
        new(StringComparer.Ordinal);
    private readonly SemaphoreSlim tokenGate = new(1, 1);
    // Alleen in het geheugen: na een herstart worden de AVD-objecten opnieuw nagelopen.
    private readonly HashSet<string> ensuredExamObjects = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> reportedExamObjectFailures = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim examObjectsGate = new(1, 1);
    // Mislukte verwijderingen per session host; alleen in het geheugen, dus na een herstart telt hij opnieuw.
    private readonly ConcurrentDictionary<string, int> sessionHostRemovalFailures =
        new(StringComparer.OrdinalIgnoreCase);
    // Zo lang moet een token nog geldig zijn om er een registratie mee te starten.
    private static readonly TimeSpan RegistrationTokenMargin = TimeSpan.FromMinutes(5);
    private readonly ConcurrentDictionary<string, SemaphoreSlim>
        subscriptionExecutionGates = new(StringComparer.Ordinal);
    private GovernorSnapshot governorState = GovernorSnapshot.Empty;

    public TickRunner(
        Rise.Core.Ports.IClock clock,
        ISeatStore store,
        IComputeGateway compute,
        ICapacityProvider capacity,
        IAvdGateway avd,
        IProbeGateway probe,
        IIdentityGateway identity,
        IEventSink events,
        TickRunnerOptions? options = null,
        GovernorSnapshot? initialGovernorState = null,
        HostStepPorts? hostStepPorts = null)
    {
        this.hostStepPorts = hostStepPorts;
        this.clock = clock
            ?? throw new ArgumentNullException(nameof(clock));
        this.store = store
            ?? throw new ArgumentNullException(nameof(store));
        this.compute = compute
            ?? throw new ArgumentNullException(nameof(compute));
        this.capacity = capacity
            ?? throw new ArgumentNullException(nameof(capacity));
        this.avd = avd
            ?? throw new ArgumentNullException(nameof(avd));
        this.probe = probe
            ?? throw new ArgumentNullException(nameof(probe));
        this.identity = identity
            ?? throw new ArgumentNullException(nameof(identity));
        this.events = events
            ?? throw new ArgumentNullException(nameof(events));
        this.options = options ?? TickRunnerOptions.Default;
        governorState = initialGovernorState ?? GovernorSnapshot.Empty;
    }

    /// <summary>
    /// Huidige in-memory governorstand. Na een nieuwe runner herstart deze
    /// standaard leeg, conform het ontwerp.
    /// </summary>
    public GovernorSnapshot GovernorState => governorState;

    /// <summary>
    /// Voert één volledige waarnemen-beslissen-claimen-uitvoeren-vastleggen-tick uit.
    /// </summary>
    public async Task<TickResult> RunAsync(
        TickRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (!identity.RemovesDevices)
        {
            request = request with
            {
                Parameters = request.Parameters with
                {
                    EntraDevicesRemovedByPerson = true,
                },
            };
        }

        if (HostMode(request.Parameters) && hostStepPorts is null)
        {
            throw new InvalidOperationException(
                "Host steps need the lifecycle, guest and AVD command ports.");
        }

        await tickGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var startedAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            contextGovernorParameters = request.Parameters.Governor;
            var state = await store
                .LoadExamAsync(request.ExamId, cancellationToken)
                .ConfigureAwait(false)
                ?? throw new KeyNotFoundException(
                    $"Exam '{request.ExamId}' is not present.");
            var dueSeats = await store
                .GetDueSeatsAsync(
                    request.ExamId,
                    startedAt,
                    cancellationToken)
                .ConfigureAwait(false);
            var observation = await ObserveAsync(
                state,
                dueSeats,
                request.Parameters,
                startedAt,
                cancellationToken)
                .ConfigureAwait(false);
            var referenceNow = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            state = await ApplyReferenceUpdatesAsync(
                state,
                observation,
                referenceNow,
                cancellationToken)
                .ConfigureAwait(false);
            var decisionNow = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            var decisionInput = new ReconcileExamInput(
                state,
                observation.Observations,
                observation.Complete,
                observation.CapacityAnswers,
                request.RegionOutages,
                request.Risk,
                request.RolloutStartedAtUtc,
                request.PoolDecisions,
                observation.UnobservedVmNames)
            {
                HostEvidenceBySeat = observation.HostEvidence,
            };
            var decision = Reconciler.Decide(new ReconcileInput(
                [decisionInput],
                governorState,
                decisionNow,
                request.Parameters));
            SetGovernorState(decision.GovernorState);

            var executionContext = new ExecutionContext(
                request,
                state,
                decision,
                observation.CapacityAnswers,
                startedAt);
            var pureState = decision.Exams.Single();
            await store.SaveDecisionStateAsync(
                request.ExamId,
                pureState.BlockedPools,
                pureState.BatchReleases,
                cancellationToken)
                .ConfigureAwait(false);
            var executions = await ExecuteAsync(
                executionContext,
                cancellationToken)
                .ConfigureAwait(false);
            await RevokeRegistrationTokenAsync(executionContext, cancellationToken)
                .ConfigureAwait(false);

            var committedEvents = CollectCommittedEvents(
                decision.Events,
                executionContext,
                executions);
            if (committedEvents.Count > 0)
            {
                await events
                    .WriteAsync(committedEvents, cancellationToken)
                    .ConfigureAwait(false);
            }

            var completedAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            return new TickResult(
                request.ExamId,
                startedAt,
                completedAt,
                completedAt - startedAt >= options.TickBudget,
                decision,
                governorState,
                executions,
                executions.Count(item =>
                    item.ClaimStatus
                    == SeatClaimStatus.VersionConflict),
                executions.Count(item =>
                    item.ExecutedExternally));
        }
        finally
        {
            tickGate.Release();
        }
    }

    private async Task<ObservationBatch> ObserveAsync(
        ReconcileExamState state,
        IReadOnlyCollection<Seat> dueSeats,
        ReconcileParameters parameters,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        var capacityAnswers = state.Plan.Pools
            .Select(pool => pool.Pool)
            .ToArray();
        var complete = true;
        var poolKeys = capacityAnswers
            .Select(pool => pool.Key)
            .Concat(
                state.Plan.PoolDispositions
                    .Select(disposition => disposition.Pool.Key))
            .Distinct()
            .OrderBy(pool => pool.StableId, StringComparer.Ordinal)
            .ToArray();

        var capacityAt = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        if (HasTickBudget(nowUtc, capacityAt)
            && await ReserveOnlyAsync(
                [new GovernorCallCost(GovernorCallKind.ArmRead, 1)],
                poolKeys.FirstOrDefault(),
                capacityAt,
                cancellationToken).ConfigureAwait(false))
        {
            var response = await capacity
                .GetAsync(
                    new CapacityRequest(
                        state.ExamId,
                        poolKeys,
                        nowUtc),
                    cancellationToken)
                .ConfigureAwait(false);
            var capacityResponseAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            await ApplyResponseAsync(
                response,
                [new GovernorCallCost(GovernorCallKind.ArmRead, 1)],
                poolKeys.FirstOrDefault(),
                capacityResponseAt,
                cancellationToken).ConfigureAwait(false);
            if (response.Succeeded && response.Value is not null)
            {
                capacityAnswers = response.Value.ToArray();
            }
            else
            {
                complete = false;
            }
        }
        else
        {
            complete = false;
        }

        var vmObservations = new List<VmObservation>();
        var avdObjectIds = new Dictionary<string, string>(
            StringComparer.Ordinal);
        var avdByName = new Dictionary<string, AvdObservation>(
            StringComparer.Ordinal);
        var hostEvidence = NoHostEvidence;
        var hostMode = HostMode(parameters);
        var identityObjectIds = new Dictionary<string, string>(
            StringComparer.Ordinal);
        var unobservedVmNames = new HashSet<string>(
            StringComparer.Ordinal);
        var resourceScopes = state.Seats
            .SelectMany(seat =>
                seat.CleanupIntents
                    .Select(intent => (
                        Pool: intent.Resources.Pool ?? seat.Pool,
                        intent.Resources.VmName))
                    .Append((
                        Pool: seat.Resources.Pool ?? seat.Pool,
                        seat.Resources.VmName)))
            .GroupBy(item => (
                item.Pool.SubscriptionId,
                item.Pool.Region))
            .OrderBy(group => group.Key.SubscriptionId, StringComparer.Ordinal)
            .ThenBy(group => group.Key.Region, StringComparer.Ordinal)
            .ToArray();
        foreach (var scope in resourceScopes)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var pool = scope
                .Select(item => item.Pool)
                .OrderBy(
                    item => item.StableId,
                    StringComparer.Ordinal)
                .First();
            var names = scope
                .Select(item => item.VmName)
                .Distinct(StringComparer.Ordinal)
                .Order(StringComparer.Ordinal)
                .ToArray();
            if (names.Length == 0)
            {
                continue;
            }

            var costs = new[]
            {
                new GovernorCallCost(GovernorCallKind.ArmRead, 1),
                new GovernorCallCost(
                    GovernorCallKind.ComputeHighCostGet,
                    1),
            };
            var observeAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            if (!HasTickBudget(nowUtc, observeAt)
                || !await ReserveOnlyAsync(
                    costs,
                    pool,
                    observeAt,
                    cancellationToken).ConfigureAwait(false))
            {
                complete = false;
                unobservedVmNames.UnionWith(names);
                continue;
            }

            var response = await compute
                .ObserveAsync(
                    new ObserveVmsRequest(
                        state.ExamId,
                        pool.SubscriptionId,
                        pool.Region,
                        names),
                    cancellationToken)
                .ConfigureAwait(false);
            var observeResponseAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            await ApplyResponseAsync(
                response,
                costs,
                pool,
                observeResponseAt,
                cancellationToken).ConfigureAwait(false);
            if (response.Succeeded && response.Value is not null)
            {
                vmObservations.AddRange(response.Value);
            }
            else
            {
                complete = false;
                unobservedVmNames.UnionWith(names);
            }
        }

        var byName = vmObservations.ToDictionary(
            observation => observation.VmName,
            StringComparer.Ordinal);
        var dueSeatNumbers = dueSeats
            .Select(seat => seat.SeatNumber)
            .ToHashSet();
        foreach (var seat in state.Seats
            .Where(seat =>
                seat.OperationPhase == SeatOperationPhase.CreateSubmitted
                && seat.OperationReference is not null
                // The VM list gives no reason for a failure; the create operation does.
                && (!byName.TryGetValue(seat.Resources.VmName, out var listed)
                    || listed.IsUncodedFailure))
            .OrderBy(seat =>
                dueSeatNumbers.Contains(seat.SeatNumber) ? 0 : 1)
            .ThenBy(seat => seat.SeatNumber))
        {
            var operationCosts = new[]
            {
                new GovernorCallCost(
                    GovernorCallKind.ComputeOperationRead,
                    1),
            };
            var operationAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            if (!HasTickBudget(nowUtc, operationAt)
                || !await ReserveOnlyAsync(
                    operationCosts,
                    seat.Pool,
                    operationAt,
                    cancellationToken).ConfigureAwait(false))
            {
                complete = false;
                continue;
            }

            var response = await compute
                .ObserveOperationAsync(
                    new ObserveOperationRequest(
                        seat,
                        new OperationReference(
                            seat.OperationReference!)),
                    cancellationToken)
                .ConfigureAwait(false);
            var operationResponseAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            await ApplyResponseAsync(
                response,
                operationCosts,
                seat.Pool,
                operationResponseAt,
                cancellationToken).ConfigureAwait(false);
            if (response.Succeeded && response.Value is not null)
            {
                byName[response.Value.VmName] = response.Value;
            }
            // A listed failure whose operation cannot be read waits for the next tick.
            else if (!response.Succeeded && !byName.Remove(seat.Resources.VmName))
            {
                byName[seat.Resources.VmName] = new VmObservation(
                    seat.Resources.VmName,
                    error: new FailureSignal(
                        response.AzureErrorCode,
                        response.HttpStatus,
                        response.AzureErrorMessage,
                        retryAfter: response.RetryAfter,
                        callKind: GovernorCallKind.ComputeOperationRead));
            }
        }

        var readinessSeats = state.Seats
            .Where(seat => seat.State is SeatState.Provisioned
                or SeatState.Registering
                or SeatState.Probing
                or SeatState.Ready
                or SeatState.Degraded)
            .OrderBy(seat =>
                dueSeatNumbers.Contains(seat.SeatNumber) ? 0 : 1)
            .ThenBy(seat => seat.SeatNumber)
            .ToArray();
        var avdUnreadable = false;
        if (parameters.AvdEnabled
            && readinessSeats.Length > 0)
        {
            var avdAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            if (!HasTickBudget(nowUtc, avdAt))
            {
                complete = false;
                unobservedVmNames.UnionWith(
                    readinessSeats.Select(
                        seat => seat.Resources.VmName));
                return new ObservationBatch(
                    capacityAnswers,
                    byName.Values
                        .OrderBy(
                            observation => observation.VmName,
                            StringComparer.Ordinal)
                        .ToArray(),
                    complete,
                    avdObjectIds,
                    identityObjectIds,
                    unobservedVmNames,
                    hostEvidence);
            }

            var avdResponse = await avd
                .ObserveAsync(
                    new AvdObservationRequest(
                        state.ExamId,
                        readinessSeats),
                    cancellationToken)
                .ConfigureAwait(false);
            var avdResponseAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            if (avdResponse.Succeeded && avdResponse.Value is not null)
            {
                foreach (var item in avdResponse.Value)
                {
                    avdByName[item.VmName] = item;
                    var current = byName.GetValueOrDefault(item.VmName)
                        ?? EmptyObservation(item.VmName);
                    var updated = Merge(
                        current,
                        sessionHostReady: item.SessionHostReady,
                        sessionHostUsable: item.SessionHostUsable,
                        sessions: item.Sessions,
                        drainConfirmed: item.DrainConfirmed,
                        drainModeEnabled: item.DrainModeEnabled,
                        avdObservedAtUtc: item.ObservedAtUtc,
                        observedAtUtc: item.ObservedAtUtc);
                    byName[item.VmName] = updated;
                    if (!string.IsNullOrWhiteSpace(
                        item.SessionHostObjectId))
                    {
                        avdObjectIds[item.VmName] =
                            item.SessionHostObjectId.Trim();
                    }
                }
            }
            else
            {
                complete = false;
                avdUnreadable = true;
            }

            var avdPool = readinessSeats[0].Pool;
            await ApplyResponseAsync(
                avdResponse,
                [],
                avdPool,
                avdResponseAt,
                cancellationToken).ConfigureAwait(false);
        }

        // In hostmodus komt het bewijs van een host uit de hoststappen, niet uit een aparte probe.
        var probeSeats = state.Seats
            .Where(seat => !hostMode
                && (seat.State is SeatState.Probing
                        or SeatState.Ready
                        or SeatState.Degraded
                    || !parameters.AvdEnabled
                        && seat.State is SeatState.Creating
                            or SeatState.Provisioned))
            .OrderBy(seat =>
                dueSeatNumbers.Contains(seat.SeatNumber) ? 0 : 1)
            .ThenBy(seat => seat.SeatNumber)
            .ToArray();
        if (probeSeats.Length > 0)
        {
            foreach (var scope in probeSeats
                .GroupBy(seat => seat.Pool.StableId, StringComparer.Ordinal)
                .OrderBy(group => group.Key, StringComparer.Ordinal))
            {
                var pool = scope.First().Pool;
                var cursorKey = (state.ExamId, pool.StableId);
                var cursor = probeCursors.GetValueOrDefault(cursorKey);
                var candidates = scope
                    .OrderBy(seat =>
                        seat.SeatNumber > cursor ? 0 : 1)
                    .ThenBy(seat => seat.SeatNumber)
                    .ToArray();
                var callAt = await clock
                    .GetUtcNowAsync(cancellationToken)
                    .ConfigureAwait(false);
                if (!HasTickBudget(nowUtc, callAt))
                {
                    complete = false;
                    unobservedVmNames.UnionWith(
                        candidates.Select(
                            seat => seat.Resources.VmName));
                    continue;
                }

                var permitted = await ReserveProbeBatchAsync(
                    candidates,
                    pool,
                    callAt,
                    cancellationToken).ConfigureAwait(false);
                if (permitted == 0)
                {
                    complete = false;
                    unobservedVmNames.UnionWith(
                        candidates.Select(
                            seat => seat.Resources.VmName));
                    continue;
                }

                var batch = candidates.Take(permitted).ToArray();
                unobservedVmNames.UnionWith(
                    candidates
                        .Skip(permitted)
                        .Select(seat =>
                            seat.Resources.VmName));
                var probeCosts = ProbeCosts(batch.Length);
                var probeResponse = await probe
                    .ObserveAsync(
                        new ProbeObservationRequest(
                            state.ExamId,
                            batch),
                        cancellationToken)
                    .ConfigureAwait(false);
                var responseAt = await clock
                    .GetUtcNowAsync(cancellationToken)
                    .ConfigureAwait(false);
                if (probeResponse.Succeeded && probeResponse.Value is not null)
                {
                    foreach (var item in probeResponse.Value)
                    {
                        var current =
                            byName.GetValueOrDefault(item.VmName)
                            ?? EmptyObservation(item.VmName);
                        byName[item.VmName] = Merge(
                            current,
                            probeSucceeded: item.Succeeded,
                            probeObservedAtUtc:
                                item.ObservedAtUtc,
                            observedAtUtc: item.ObservedAtUtc);
                    }

                    probeCursors[cursorKey] =
                        batch[^1].SeatNumber;
                }
                else
                {
                    complete = false;
                    unobservedVmNames.UnionWith(
                        batch.Select(
                            seat => seat.Resources.VmName));
                }

                await ApplyResponseAsync(
                    probeResponse,
                    probeCosts,
                    pool,
                    responseAt,
                    cancellationToken).ConfigureAwait(false);
            }
        }

        if (hostMode)
        {
            // Een mislukte hostlezing zet de waarneming niet op onvolledig: dat zou elke plaats stilzetten.
            hostEvidence = await ReadHostEvidenceAsync(
                    state,
                    state.Seats.Where(seat =>
                            dueSeatNumbers.Contains(seat.SeatNumber)
                            && seat.State is SeatState.Provisioned
                                or SeatState.Registering
                                or SeatState.Probing)
                        .ToArray(),
                    avdByName,
                    avdUnreadable,
                    nowUtc,
                    cancellationToken)
                .ConfigureAwait(false);
        }

        var cleanupResources = state.Seats
            .SelectMany(seat => seat.CleanupIntents)
            .Select(intent => intent.Resources)
            .Distinct()
            .OrderBy(resources => resources.Attempt)
            .ThenBy(resources => resources.VmName, StringComparer.Ordinal)
            .ToArray();
        var identityResources = state.Seats
            .Where(seat => parameters.AvdEnabled
                && seat.State is SeatState.Provisioned
                    or SeatState.Registering
                    or SeatState.Probing
                    or SeatState.Ready
                    or SeatState.Degraded)
            .Select(seat => seat.Resources)
            .Concat(cleanupResources)
            .Distinct()
            .OrderBy(resources => resources.Attempt)
            .ThenBy(resources => resources.VmName, StringComparer.Ordinal)
            .ToArray();
        if (identityResources.Length > 0)
        {
            var identityAt = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            if (!HasTickBudget(nowUtc, identityAt))
            {
                complete = false;
                unobservedVmNames.UnionWith(
                    identityResources.Select(
                        resources => resources.VmName));
                return new ObservationBatch(
                    capacityAnswers,
                    byName.Values
                        .OrderBy(
                            observation => observation.VmName,
                            StringComparer.Ordinal)
                        .ToArray(),
                    complete,
                    avdObjectIds,
                    identityObjectIds,
                    unobservedVmNames,
                    hostEvidence);
            }

            var identityResponse = await identity
                .ObserveAsync(
                    new ObserveIdentityRequest(
                        state.ExamId,
                        identityResources),
                    cancellationToken)
                .ConfigureAwait(false);
            if (identityResponse.Succeeded
                && identityResponse.Value is not null)
            {
                foreach (var item in identityResponse.Value)
                {
                    var current = byName.GetValueOrDefault(item.VmName)
                        ?? EmptyObservation(item.VmName);
                    byName[item.VmName] = Merge(
                        current,
                        identityDeletionConfirmed:
                            item.DeletionConfirmed,
                        identityReady:
                            item.GroupMembershipConfirmed,
                        identityObservedAtUtc:
                            item.ObservedAtUtc,
                        observedAtUtc: item.ObservedAtUtc);
                    if (!string.IsNullOrWhiteSpace(
                        item.IdentityObjectId))
                    {
                        identityObjectIds[item.VmName] =
                            item.IdentityObjectId.Trim();
                    }
                }
            }
            else
            {
                complete = false;
            }
        }

        return new ObservationBatch(
            capacityAnswers,
            byName.Values
                .OrderBy(
                    observation => observation.VmName,
                    StringComparer.Ordinal)
                .ToArray(),
            complete,
            avdObjectIds,
            identityObjectIds,
            unobservedVmNames,
            hostEvidence);
    }

    private static readonly IReadOnlyDictionary<int, HostEvidence> NoHostEvidence =
        new Dictionary<int, HostEvidence>();

    private static bool HostMode(ReconcileParameters parameters) =>
        parameters is { AvdEnabled: true, HostSteps: not null };

    // Leest per plaats die aan de beurt is het bewijs voor de stap waarin de host staat. Een plaats zonder
    // vermelding is niet gelezen (tikbudget of governor) en blijft staan tot een volgende tick.
    private async Task<IReadOnlyDictionary<int, HostEvidence>> ReadHostEvidenceAsync(
        ReconcileExamState state,
        IReadOnlyList<Seat> seats,
        IReadOnlyDictionary<string, AvdObservation> avdByName,
        bool avdUnreadable,
        DateTimeOffset startedAt,
        CancellationToken cancellationToken)
    {
        // Ook deze leesrondes draaien rond, anders komt een hoog plaatsnummer bij een krap budget nooit aan bod.
        var cursor = hostReadCursors.GetValueOrDefault(state.ExamId);
        var ordered = seats
            .OrderBy(seat => seat.SeatNumber > cursor ? 0 : 1)
            .ThenBy(seat => seat.SeatNumber)
            .ToArray();
        using var slots = new SemaphoreSlim(options.MaxConcurrentCalls);
        var reads = new List<Task<(Seat Seat, HostEvidence? Evidence, bool Read)>>(ordered.Length);
        foreach (var seat in ordered)
        {
            reads.Add(ReadOneAsync(seat));
        }

        var results = await Task.WhenAll(reads).ConfigureAwait(false);
        var lastRead = results.LastOrDefault(result => result.Read).Seat;
        if (lastRead is not null)
        {
            hostReadCursors[state.ExamId] = lastRead.SeatNumber;
        }

        return results
            .Where(result => result.Evidence is not null)
            .ToDictionary(result => result.Seat.SeatNumber, result => result.Evidence!);

        async Task<(Seat Seat, HostEvidence? Evidence, bool Read)> ReadOneAsync(Seat seat)
        {
            await slots.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                var (evidence, read) = await ReadSeatEvidenceAsync(
                        state.ExamId,
                        seat,
                        avdByName,
                        avdUnreadable,
                        startedAt,
                        cancellationToken)
                    .ConfigureAwait(false);
                return (seat, evidence, read);
            }
            finally
            {
                slots.Release();
            }
        }
    }

    private async Task<(HostEvidence? Evidence, bool Read)> ReadSeatEvidenceAsync(
        string examId,
        Seat seat,
        IReadOnlyDictionary<string, AvdObservation> avdByName,
        bool avdUnreadable,
        DateTimeOffset startedAt,
        CancellationToken cancellationToken)
    {
        if (seat.Host is not { } host)
        {
            return (HostEvidence.None, false);
        }

        if (host.Step == HostStep.SessionHost
            || host.Step == HostStep.Probe && host.LastCall(HostCallKind.SetDrainOff) is not null)
        {
            return (
                new HostEvidence(
                    Avd: avdByName.GetValueOrDefault(seat.Resources.VmName),
                    Unreadable: avdUnreadable),
                false);
        }

        var kind = host.Step switch
        {
            HostStep.LoginExtension => HostCallKind.AddLoginExtension,
            HostStep.Restart => HostCallKind.Restart,
            _ => HostCallKind.StartGuestStep,
        };
        if (host.LastCall(kind) is not { } call
            || kind == HostCallKind.Restart
                && (call.State == HostCallState.Failed || call.OperationReference is null))
        {
            return (HostEvidence.None, false);
        }

        GovernorCallCost[] costs =
        [
            new(
                kind == HostCallKind.Restart
                    ? GovernorCallKind.ComputeOperationRead
                    : GovernorCallKind.ArmRead,
                1),
        ];
        var at = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
        if (!HasTickBudget(startedAt, at)
            || !await ReserveOnlyAsync(costs, seat.Pool, at, cancellationToken).ConfigureAwait(false))
        {
            return (null, false);
        }

        var ports = hostStepPorts!;
        switch (kind)
        {
            case HostCallKind.AddLoginExtension:
                var extension = await ports.Lifecycle
                    .ReadLoginExtensionAsync(new LoginExtensionRequest(examId, seat), cancellationToken)
                    .ConfigureAwait(false);
                await ApplyAnswerAsync(extension, costs, seat.Pool, cancellationToken).ConfigureAwait(false);
                return (
                    new HostEvidence(
                        LoginExtension: extension.Succeeded ? extension.Value : null,
                        Unreadable: !extension.Succeeded),
                    true);
            case HostCallKind.Restart:
                var restart = await ports.Lifecycle
                    .ObserveRestartAsync(new OperationReference(call.OperationReference!), cancellationToken)
                    .ConfigureAwait(false);
                await ApplyAnswerAsync(restart, costs, seat.Pool, cancellationToken).ConfigureAwait(false);
                return (
                    new HostEvidence(
                        Restart: restart.Succeeded ? restart.Value : null,
                        Unreadable: !restart.Succeeded),
                    true);
            default:
                var guest = await ports.Guest
                    .ReadAsync(
                        new GuestStepRequest(examId, seat, GuestStepFor(host.Step), host.BootGeneration, call.Number),
                        cancellationToken)
                    .ConfigureAwait(false);
                await ApplyAnswerAsync(guest, costs, seat.Pool, cancellationToken).ConfigureAwait(false);
                return (
                    new HostEvidence(
                        Guest: guest.Succeeded && guest.Value is { } observed
                            ? new GuestEvidence(call.Number, observed)
                            : null,
                        Unreadable: !guest.Succeeded),
                    true);
        }
    }

    private async Task ApplyAnswerAsync<T>(
        PortCallResult<T> response,
        IReadOnlyCollection<GovernorCallCost> reservedCosts,
        PoolKey pool,
        CancellationToken cancellationToken)
    {
        var respondedAt = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
        await ApplyResponseAsync(response, reservedCosts, pool, respondedAt, cancellationToken)
            .ConfigureAwait(false);
    }

    private static GuestStep GuestStepFor(HostStep step) => step switch
    {
        HostStep.FirstStart => GuestStep.FirstStart,
        HostStep.Enforcement => GuestStep.Enforcement,
        HostStep.Register => GuestStep.Register,
        HostStep.Probe => GuestStep.Probe,
        _ => throw new InvalidOperationException($"Host step {step} runs no script in the VM."),
    };

    private async Task<ReconcileExamState> ApplyReferenceUpdatesAsync(
        ReconcileExamState state,
        ObservationBatch observation,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        var seats = state.Seats.ToList();
        var changed = false;
        foreach (var seat in seats.ToArray())
        {
            var avdId = observation.AvdObjectIds.GetValueOrDefault(
                seat.Resources.VmName);
            var identityId = observation.IdentityObjectIds.GetValueOrDefault(
                seat.Resources.VmName);
            var avdChanged = avdId is not null
                && avdId != seat.AvdSessionHostObjectId;
            var identityChanged = identityId is not null
                && identityId != seat.IdentityObjectId;
            var cleanupIdentityChanged = seat.CleanupIntents.Any(
                intent =>
                    intent.IdentityObjectId is null
                    && observation.IdentityObjectIds.ContainsKey(
                        intent.Resources.VmName));
            if (!avdChanged
                && !identityChanged
                && !cleanupIdentityChanged)
            {
                continue;
            }

            var replacement = SeatStateMachine.WithObservedRuntimeReferences(
                seat,
                nowUtc,
                avdId,
                identityId,
                observation.IdentityObjectIds);
            var claim = await store
                .TryReplaceSeatAsync(
                    state.ExamId,
                    seat.Version,
                    replacement,
                    cancellationToken)
                .ConfigureAwait(false);
            if (claim.Succeeded)
            {
                seats[seats.FindIndex(
                    item => item.SeatNumber == seat.SeatNumber)] =
                    replacement;
                changed = true;
            }
        }

        if (!changed)
        {
            return state;
        }

        return await store
            .LoadExamAsync(state.ExamId, cancellationToken)
            .ConfigureAwait(false)
            ?? new ReconcileExamState(
                state.Plan,
                seats,
                state.BlockedPools,
                batchReleases: state.BatchReleases);
    }

    private async Task<IReadOnlyList<TickActionExecution>> ExecuteAsync(
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var executions = new ConcurrentBag<TickActionExecution>();
        var seatGroups = context.Decision.Actions
            .Where(action => action.SeatNumber is not null)
            .GroupBy(action => action.SeatNumber!.Value)
            .OrderBy(group => group.Key)
            .ToArray();
        var callGate = new SemaphoreSlim(
            options.MaxConcurrentCalls,
            options.MaxConcurrentCalls);
        var tasks = seatGroups.Select(async group =>
        {
            await callGate.WaitAsync(cancellationToken).ConfigureAwait(false);
            SemaphoreSlim? subscriptionGate = null;
            var subscriptionLocked = false;
            try
            {
                // Een hostaanroep blokkeert geen pool, en een voor een per abonnement is te traag voor een zaal vol hosts.
                var external = group.FirstOrDefault(
                    action => IsExternal(action) && action.Kind != ReconcileActionKind.HostCall);
                if (external?.Pool is { } pool)
                {
                    subscriptionGate =
                        subscriptionExecutionGates.GetOrAdd(
                            pool.SubscriptionId,
                            _ => new SemaphoreSlim(1, 1));
                    await subscriptionGate
                        .WaitAsync(cancellationToken)
                        .ConfigureAwait(false);
                    subscriptionLocked = true;
                }

                foreach (var execution in await ExecuteSeatGroupAsync(
                    context,
                    group.Key,
                    group.OrderBy(action => action.Kind).ToArray(),
                    cancellationToken).ConfigureAwait(false))
                {
                    executions.Add(execution);
                }
            }
            finally
            {
                if (subscriptionLocked)
                {
                    subscriptionGate!.Release();
                }
                callGate.Release();
            }
        });
        await Task.WhenAll(tasks).ConfigureAwait(false);
        return executions
            .OrderBy(execution => execution.Action.SeatNumber)
            .ThenBy(execution => execution.Action.Kind)
            .ThenBy(
                execution => execution.Action.RuleOrParameter,
                StringComparer.Ordinal)
            .ToArray();
    }

    private async Task<IReadOnlyList<TickActionExecution>>
        ExecuteSeatGroupAsync(
            ExecutionContext context,
            int seatNumber,
            IReadOnlyList<ReconcileAction> actions,
            CancellationToken cancellationToken)
    {
        var original = context.InputState.Seats.SingleOrDefault(
            seat => seat.SeatNumber == seatNumber);
        var desired = context.Decision.Seats.SingleOrDefault(
            seat => seat.SeatNumber == seatNumber);
        if (original is null || desired is null)
        {
            return [];
        }

        var externalAction = actions
            .Where(IsExternal)
            .ToArray();
        if (externalAction.Length > 1)
        {
            throw new InvalidOperationException(
                $"Seat {seatNumber} emitted more than one external action.");
        }

        var action = externalAction.SingleOrDefault();
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        if (now - context.StartedAtUtc >= options.TickBudget)
        {
            return [];
        }

        if (action is not null
            && !ReservedExamCodeMatches(
                context.InputState,
                desired))
        {
            return actions.Select(item => new TickActionExecution(
                item,
                null,
                false,
                false,
                now,
                "Exam-code reservation does not match the Seat."))
                .ToArray();
        }

        if (action is null
            && desired.Version == original.Version)
        {
            context.CommitEvents(seatNumber);
            return actions.Select(item => new TickActionExecution(
                item,
                null,
                false,
                true,
                now,
                "Event-only action committed without an unchanged Seat claim."))
                .ToArray();
        }

        var useBufferAction = actions.FirstOrDefault(
            item => item.Kind == ReconcileActionKind.UseBuffer);
        if (useBufferAction?.RelatedSeatNumber
            is int bufferNumber)
        {
            var bufferOriginal = context.InputState.Seats
                .SingleOrDefault(seat =>
                    seat.SeatNumber == bufferNumber);
            var bufferDesired = context.Decision.Seats
                .SingleOrDefault(seat =>
                    seat.SeatNumber == bufferNumber);
            if (bufferOriginal is null
                || bufferDesired is null
                || bufferDesired.Version <= bufferOriginal.Version)
            {
                return actions.Select(item => new TickActionExecution(
                    item,
                    SeatClaimStatus.NotFound,
                    false,
                    false,
                    now,
                    "Buffer promotion is missing or unchanged."))
                    .ToArray();
            }

            var bufferClaim = await ClaimAsync(
                context,
                context.Request.ExamId,
                bufferOriginal.Version,
                bufferDesired,
                cancellationToken).ConfigureAwait(false);
            if (!bufferClaim.Succeeded)
            {
                return actions.Select(item => new TickActionExecution(
                    item,
                    bufferClaim.Status,
                    false,
                    false,
                    now,
                    "Buffer promotion claim failed; shortage seat remains failed."))
                    .ToArray();
            }
        }

        // Voorbereid voor de claim: een opgeslagen aanroep die nooit is verstuurd telt later als mislukt.
        AvdRegistrationToken? registrationToken = null;
        if (action?.Kind == ReconcileActionKind.HostCall)
        {
            var prepared = await PrepareHostCallAsync(action, desired, context, now, cancellationToken)
                .ConfigureAwait(false);
            if (prepared.Detail is not null)
            {
                return actions.Select(item => new TickActionExecution(
                    item,
                    null,
                    false,
                    false,
                    now,
                    prepared.Detail))
                    .ToArray();
            }

            registrationToken = prepared.Token;
        }

        var claimDesired = desired;
        if (action?.Kind == ReconcileActionKind.Create)
        {
            claimDesired = SeatStateMachine.WithOperationPhase(
                original,
                original.OperationPhase,
                now,
                original.NextActionAt);
        }

        var claimAttempt = await ClaimAsync(
            context,
            context.Request.ExamId,
            original.Version,
            claimDesired,
            cancellationToken).ConfigureAwait(false);
        var claim = claimAttempt;
        if (!claim.Succeeded)
        {
            return actions.Select(item => new TickActionExecution(
                item,
                claim.Status,
                false,
                false,
                now,
                "Conditional Version claim failed.")).ToArray();
        }

        if (action is null)
        {
            context.CommitEvents(seatNumber);
            return actions.Select(item => new TickActionExecution(
                item,
                claim.Status,
                false,
                true,
                now,
                "Local state transition committed.")).ToArray();
        }

        if (action.Kind != ReconcileActionKind.HostCall)
        {
            var beforeCall = await clock
                .GetUtcNowAsync(cancellationToken)
                .ConfigureAwait(false);
            if (beforeCall - context.StartedAtUtc >= options.TickBudget)
            {
                return actions.Select(item => new TickActionExecution(
                    item,
                    claim.Status,
                    false,
                    false,
                    beforeCall,
                    "Tick budget ended after the conditional claim."))
                    .ToArray();
            }

            var executable = await CanExecuteExternalAsync(
                action,
                claim.CurrentSeat!,
                context,
                beforeCall,
                cancellationToken).ConfigureAwait(false);
            if (!executable.Allowed)
            {
                return actions.Select(item => new TickActionExecution(
                    item,
                    claim.Status,
                    false,
                    false,
                    beforeCall,
                    executable.Detail))
                    .ToArray();
            }
        }

        var gateway = await ExecuteExternalAsync(
            action,
            claim.CurrentSeat!,
            registrationToken,
            context,
            cancellationToken).ConfigureAwait(false);
        context.CommitEvents(seatNumber);
        var completedAt = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        var success = gateway;
        return actions.Select(item => new TickActionExecution(
            item,
            claim.Status,
            ReferenceEquals(item, action),
            ReferenceEquals(item, action) && success
                || !ReferenceEquals(item, action),
            completedAt,
            ReferenceEquals(item, action)
                ? gateway
                    ? "Gateway call completed."
                    : "Gateway call failed or remained uncertain."
                : "Local action committed with the seat claim.")).ToArray();
    }

    private async Task<bool> ExecuteExternalAsync(
        ReconcileAction action,
        Seat claimedSeat,
        AvdRegistrationToken? registrationToken,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        switch (action.Kind)
        {
            case ReconcileActionKind.HostCall:
                return await SendHostCallAsync(
                        action,
                        claimedSeat,
                        registrationToken,
                        context,
                        cancellationToken)
                    .ConfigureAwait(false);
            case ReconcileActionKind.Create:
                {
                    var response = await compute
                        .CreateAsync(
                            new CreateSeatRequest(
                                action.ExamId,
                                claimedSeat),
                            cancellationToken)
                        .ConfigureAwait(false);
                    var completedAt = await clock
                        .GetUtcNowAsync(cancellationToken)
                        .ConfigureAwait(false);
                    await ApplyResponseAsync(
                        response,
                        action.GovernorCalls,
                        claimedSeat.Pool,
                        completedAt,
                        cancellationToken).ConfigureAwait(false);
                    var submitted =
                        SeatStateMachine.RecordCreateResponse(
                            claimedSeat,
                            completedAt,
                            completedAt.Add(
                                context.Request.Parameters.CreateTimeout),
                            response.Succeeded
                                ? null
                                : new FailureSignal(
                                    response.AzureErrorCode,
                                    response.HttpStatus,
                                    response.AzureErrorMessage,
                                    response.RetryAfter,
                                    PrimaryCallKind(
                                        action.GovernorCalls,
                                        GovernorCallKind.ArmWrite)),
                            response.Value?.Operation?.Value);

                    if (!await ReplaceAfterCallAsync(
                        action.ExamId,
                        claimedSeat.Version,
                        submitted,
                        context,
                        cancellationToken).ConfigureAwait(false))
                    {
                        return false;
                    }

                    if (response.Succeeded)
                    {
                        if (response.Value?.Observation is { } observation)
                        {
                            await ApplyObservedOutcomeAsync(
                                action,
                                submitted,
                                observation,
                                context,
                                cancellationToken).ConfigureAwait(false);
                        }

                        return true;
                    }

                    await ApplyCallFailureAsync(
                        action,
                        submitted,
                        response,
                        context,
                        cancellationToken).ConfigureAwait(false);
                    return false;
                }
            case ReconcileActionKind.DeleteCleanup:
                {
                    var resources = action.Resources
                        ?? throw new InvalidOperationException(
                            "DeleteCleanup requires exact resource names.");
                    if (!await RemoveSessionHostBeforeDeleteAsync(
                        action,
                        claimedSeat,
                        resources,
                        context,
                        now,
                        cancellationToken).ConfigureAwait(false))
                    {
                        return false;
                    }

                    var response = await compute
                        .DeleteSeatAsync(
                            new DeleteSeatRequest(
                                action.ExamId,
                                claimedSeat,
                                resources),
                            cancellationToken)
                        .ConfigureAwait(false);
                    await ApplyResponseAsync(
                        response,
                        action.GovernorCalls,
                        resources.Pool ?? claimedSeat.Pool,
                        now,
                        cancellationToken).ConfigureAwait(false);
                    if (response.Succeeded && response.Value)
                    {
                        await ApplyObservedOutcomeAsync(
                            action,
                            claimedSeat,
                            new VmObservation(
                                resources.VmName,
                                deletionConfirmed: true,
                                observedAtUtc: now),
                            context,
                            cancellationToken).ConfigureAwait(false);
                        return true;
                    }

                    await ApplyCleanupFailureAsync(
                        action,
                        claimedSeat,
                        response,
                        resources,
                        context,
                        cancellationToken).ConfigureAwait(false);
                    return false;
                }
            case ReconcileActionKind.DeleteIdentityCleanup:
                {
                    var resources = action.Resources
                        ?? throw new InvalidOperationException(
                            "DeleteIdentityCleanup requires exact resource names.");
                    var cleanup = claimedSeat.CleanupIntents
                        .SingleOrDefault(intent =>
                            intent.Resources.SameResource(
                                resources));
                    var identityObjectId =
                        cleanup?.IdentityObjectId;
                    if (identityObjectId is null)
                    {
                        context.AddEvent(new ReconcileEvent(
                            now,
                            action.ExamId,
                            claimedSeat.SeatNumber,
                            claimedSeat.Version,
                            action.Kind,
                            claimedSeat.State,
                            null,
                            claimedSeat.LadderStep,
                            "Entra delete skipped: no stored object-ID."));
                        return false;
                    }

                    var response = await identity
                        .DeleteAsync(
                            new DeleteIdentityRequest(
                                action.ExamId,
                                claimedSeat,
                                resources,
                                identityObjectId),
                            cancellationToken)
                        .ConfigureAwait(false);
                    await ApplyResponseAsync(
                        response,
                        action.GovernorCalls,
                        claimedSeat.Pool,
                        now,
                        cancellationToken).ConfigureAwait(false);
                    if (response.Succeeded && response.Value)
                    {
                        await ApplyObservedOutcomeAsync(
                            action,
                            claimedSeat,
                            new VmObservation(
                                resources.VmName,
                                identityDeletionConfirmed: true,
                                observedAtUtc: now),
                            context,
                            cancellationToken).ConfigureAwait(false);
                        return true;
                    }

                    await ApplyCleanupFailureAsync(
                        action,
                        claimedSeat,
                        response,
                        resources,
                        context,
                        cancellationToken).ConfigureAwait(false);
                    return false;
                }
            default:
                return false;
        }
    }

    // De session host gaat eerst: na het verwijderen van de VM blijft hij anders in de host pool staan. Een
    // AVD-storing mag de VM en haar quota niet vasthouden, dus na een aantal mislukte pogingen gaat de VM toch weg.
    private async Task<bool> RemoveSessionHostBeforeDeleteAsync(
        ReconcileAction action,
        Seat claimedSeat,
        SeatResourceNames resources,
        ExecutionContext context,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        var sessionHost = claimedSeat.CleanupIntents
            .SingleOrDefault(intent => intent.Resources.SameResource(resources))
            ?.AvdSessionHostObjectId;
        if (hostStepPorts is null
            || sessionHost is null
            || context.Request.Parameters.HostSteps is not { } settings
            || sessionHostRemovalFailures.GetValueOrDefault(sessionHost) >= settings.SessionHostRemovalAttempts)
        {
            return true;
        }

        var pool = resources.Pool ?? claimedSeat.Pool;
        GovernorCallCost[] costs = [new(GovernorCallKind.ArmDelete, 1), new(GovernorCallKind.ArmRead, 1)];
        if (!await ReserveOnlyAsync(costs, pool, nowUtc, cancellationToken).ConfigureAwait(false))
        {
            return false;
        }

        // Force: de VM gaat hierna weg, dus een sessie erop eindigt toch.
        var response = await hostStepPorts.AvdCommands
            .RemoveSessionHostAsync(
                new AvdSessionHostRemovalRequest(action.ExamId, sessionHost, Force: true),
                cancellationToken)
            .ConfigureAwait(false);
        await ApplyAnswerAsync(response, costs, pool, cancellationToken).ConfigureAwait(false);
        if (response.Succeeded && response.Value)
        {
            sessionHostRemovalFailures.TryRemove(sessionHost, out _);
            return true;
        }

        if (sessionHostRemovalFailures.AddOrUpdate(sessionHost, 1, (_, failed) => failed + 1)
            < settings.SessionHostRemovalAttempts)
        {
            await ApplyCleanupFailureAsync(
                action,
                claimedSeat,
                response,
                resources,
                context,
                cancellationToken,
                "Session host removal failed; the VM is kept for now.").ConfigureAwait(false);
            return false;
        }

        context.AddEvent(new ReconcileEvent(
            nowUtc,
            action.ExamId,
            claimedSeat.SeatNumber,
            claimedSeat.Version,
            ReconcileActionKind.NotifyHuman,
            claimedSeat.State,
            null,
            claimedSeat.LadderStep,
            $"The session host of {resources.VmName} stays in the host pool after "
                + $"{settings.SessionHostRemovalAttempts} failed removals; the VM is deleted anyway."));
        return true;
    }

    private async Task<(AvdRegistrationToken? Token, string? Detail)> PrepareHostCallAsync(
        ReconcileAction action,
        Seat desired,
        ExecutionContext context,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        var executable = await CanExecuteExternalAsync(action, desired, context, nowUtc, cancellationToken)
            .ConfigureAwait(false);
        if (!executable.Allowed)
        {
            return (null, executable.Detail);
        }

        if (action.HostRequest?.Kind != HostCallKind.StartGuestStep || desired.Host?.Step != HostStep.Register)
        {
            return (null, null);
        }

        var token = await RegistrationTokenAsync(context, desired.Pool, cancellationToken).ConfigureAwait(false);
        return token is null
            ? (null, "No registration token yet; the call is not stored.")
            : (token, null);
    }

    // Een token van de host pool dient alle plaatsen tot kort voor het afloopt.
    private async Task<AvdRegistrationToken?> RegistrationTokenAsync(
        ExecutionContext context,
        PoolKey pool,
        CancellationToken cancellationToken)
    {
        var examId = context.Request.ExamId;
        await tokenGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var now = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
            if (registrationTokens.TryGetValue(examId, out var known)
                && known.ExpiresAtUtc > now + RegistrationTokenMargin)
            {
                return known;
            }

            if (context.TokenRefused
                || await EnsureExamObjectsAsync(context, pool, cancellationToken).ConfigureAwait(false) is not null)
            {
                return null;
            }

            // Een token aanmaken of vernieuwen is twee schrijfacties.
            GovernorCallCost[] costs = [new(GovernorCallKind.ArmWrite, 2)];
            now = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
            if (!await ReserveOnlyAsync(costs, pool, now, cancellationToken).ConfigureAwait(false))
            {
                return null;
            }

            var response = await hostStepPorts!.AvdCommands
                .IssueRegistrationTokenAsync(
                    new AvdRegistrationTokenRequest(examId, context.Request.Parameters.HostSteps!.HostBudget),
                    cancellationToken)
                .ConfigureAwait(false);
            await ApplyAnswerAsync(response, costs, pool, cancellationToken).ConfigureAwait(false);
            if (!response.Succeeded || response.Value is not { } issued)
            {
                context.TokenRefused = true;
                return null;
            }

            registrationTokens[examId] = issued;
            return issued;
        }
        finally
        {
            tokenGate.Release();
        }
    }

    // Vóór de eerste VM en vóór een token: een ontbrekend recht kost anders VM's en reserves. Null als alles er staat.
    private async Task<string?> EnsureExamObjectsAsync(
        ExecutionContext context,
        PoolKey pool,
        CancellationToken cancellationToken)
    {
        var examId = context.Request.ExamId;
        await examObjectsGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (ensuredExamObjects.Contains(examId))
            {
                return null;
            }

            if (context.ExamObjectsFailure is { } earlier)
            {
                return earlier;
            }

            // Drie objecten lezen en ze de eerste keer aanmaken; wat er meer bij komt, telt de governor achteraf.
            GovernorCallCost[] costs = [new(GovernorCallKind.ArmRead, 3), new(GovernorCallKind.ArmWrite, 3)];
            var now = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
            if (!await ReserveOnlyAsync(costs, pool, now, cancellationToken).ConfigureAwait(false))
            {
                return "No ARM budget yet to check the exam's AVD objects.";
            }

            var response = await hostStepPorts!.ExamObjects
                .EnsureAsync(context.Request.ExamObjects, cancellationToken)
                .ConfigureAwait(false);
            await ApplyAnswerAsync(response, costs, pool, cancellationToken).ConfigureAwait(false);
            if (response.Succeeded)
            {
                ensuredExamObjects.Add(examId);
                reportedExamObjectFailures.Remove(examId);
                return null;
            }

            // Zonder de Azure-fouttekst: die bevat id's en dit kan in een openbaar pijplijnlog komen.
            var failure = "The exam's AVD objects are not in place: "
                + $"{response.AzureErrorCode ?? "no error code"} (HTTP {response.HttpStatus?.ToString() ?? "-"}).";
            context.ExamObjectsFailure = failure;
            if (reportedExamObjectFailures.GetValueOrDefault(examId) != failure)
            {
                reportedExamObjectFailures[examId] = failure;
                context.AddEvent(new ReconcileEvent(
                    now,
                    examId,
                    null,
                    null,
                    ReconcileActionKind.NotifyHuman,
                    null,
                    null,
                    null,
                    failure));
            }

            return failure;
        }
        finally
        {
            examObjectsGate.Release();
        }
    }

    // Ingetrokken zodra geen plaats van het examen zich nog moet registreren; een latere vervanging krijgt een nieuw token.
    private async Task RevokeRegistrationTokenAsync(
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var examId = context.Request.ExamId;
        if (!registrationTokens.ContainsKey(examId)
            || context.Decision.Seats.Any(seat => seat.State is SeatState.Planned or SeatState.Creating
                or SeatState.Provisioned or SeatState.Registering)
            || context.InputState.Plan.Pools.FirstOrDefault()?.Pool.Key is not { } pool)
        {
            return;
        }

        GovernorCallCost[] costs = [new(GovernorCallKind.ArmWrite, 1)];
        var now = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
        if (!HasTickBudget(context.StartedAtUtc, now)
            || !await ReserveOnlyAsync(costs, pool, now, cancellationToken).ConfigureAwait(false))
        {
            return;
        }

        var response = await hostStepPorts!.AvdCommands
            .RevokeRegistrationTokenAsync(examId, cancellationToken)
            .ConfigureAwait(false);
        await ApplyAnswerAsync(response, costs, pool, cancellationToken).ConfigureAwait(false);
        if (response.Succeeded)
        {
            registrationTokens.TryRemove(examId, out _);
        }
    }

    private async Task<bool> SendHostCallAsync(
        ReconcileAction action,
        Seat seat,
        AvdRegistrationToken? registrationToken,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var ports = hostStepPorts!;
        var call = action.HostRequest
            ?? throw new InvalidOperationException("HostCall requires the planned call.");
        var host = seat.Host
            ?? throw new InvalidOperationException("The seat has no host step.");
        var examId = action.ExamId;
        GuestStepRequest Step() => new(examId, seat, GuestStepFor(host.Step), host.BootGeneration, call.Number);
        switch (call.Kind)
        {
            case HostCallKind.AddLoginExtension:
                var extension = await ports.Lifecycle
                    .AddLoginExtensionAsync(new LoginExtensionRequest(examId, seat), cancellationToken)
                    .ConfigureAwait(false);
                return await RecordHostCallAsync(action, seat, call, extension, null, context, cancellationToken)
                    .ConfigureAwait(false);
            case HostCallKind.Restart:
                var restart = await ports.Lifecycle
                    .RestartAsync(new RestartVmRequest(examId, seat, host.BootGeneration), cancellationToken)
                    .ConfigureAwait(false);
                return await RecordHostCallAsync(
                        action,
                        seat,
                        call,
                        restart,
                        restart.Value?.Operation?.Value,
                        context,
                        cancellationToken)
                    .ConfigureAwait(false);
            case HostCallKind.StartGuestStep:
                var start = await ports.Guest
                    .StartAsync(
                        new GuestStartRequest(Step(), RegistrationToken: registrationToken),
                        cancellationToken)
                    .ConfigureAwait(false);
                return await RecordHostCallAsync(action, seat, call, start, null, context, cancellationToken)
                    .ConfigureAwait(false);
            case HostCallKind.RemoveGuestStep:
                var removal = await ports.Guest
                    .RemoveAsync(Step(), cancellationToken)
                    .ConfigureAwait(false);
                return await RecordHostCallAsync(action, seat, call, removal, null, context, cancellationToken)
                    .ConfigureAwait(false);
            case HostCallKind.SetDrainOn or HostCallKind.SetDrainOff:
                var drain = await ports.AvdCommands
                    .SetDrainAsync(
                        new AvdDrainRequest(
                            examId,
                            seat.AvdSessionHostObjectId
                                ?? throw new InvalidOperationException("The seat has no session host."),
                            call.Kind == HostCallKind.SetDrainOn),
                        cancellationToken)
                    .ConfigureAwait(false);
                return await RecordHostCallAsync(action, seat, call, drain, null, context, cancellationToken)
                    .ConfigureAwait(false);
            default:
                throw new InvalidOperationException($"Unknown host call {call.Kind}.");
        }
    }

    private async Task<bool> RecordHostCallAsync<T>(
        ReconcileAction action,
        Seat seat,
        HostCallRequest call,
        PortCallResult<T> response,
        string? operationReference,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var completedAt = await clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);
        await ApplyResponseAsync(response, action.GovernorCalls, seat.Pool, completedAt, cancellationToken)
            .ConfigureAwait(false);
        // Zonder antwoord of na een serverfout kan de aanroep toch zijn uitgevoerd.
        var outcome = response.Succeeded
            ? HostCallState.Accepted
            : response.HttpStatus is null or 408 or >= 500
                ? HostCallState.Uncertain
                : HostCallState.Failed;
        var recorded = SeatStateMachine.RecordHostCall(
            seat,
            call.Kind,
            call.Number,
            outcome,
            completedAt + context.Request.Parameters.HostSteps!.PollInterval,
            operationReference);
        var stored = await ReplaceAfterCallAsync(
                action.ExamId,
                seat.Version,
                recorded,
                context,
                cancellationToken)
            .ConfigureAwait(false);
        return stored && response.Succeeded;
    }

    private async Task<(bool Allowed, string? Detail)>
        CanExecuteExternalAsync(
            ReconcileAction action,
            Seat claimedSeat,
            ExecutionContext context,
            DateTimeOffset nowUtc,
            CancellationToken cancellationToken)
    {
        if (action.Kind == ReconcileActionKind.Create)
        {
            var exam = await store
                .LoadExamAsync(
                    context.Request.ExamId,
                    cancellationToken)
                .ConfigureAwait(false)
                ?? context.Decision.Exams.Single();
            var answer = context.CapacityAnswers.FirstOrDefault(
                pool => pool.Key == claimedSeat.Pool);
            if (answer is null
                || exam.BlockedPools.Contains(claimedSeat.Pool)
                || IsPoolBlockedByLiveFailure(
                    exam,
                    claimedSeat.Pool))
            {
                return (
                    false,
                    "The pool is no longer entitled at PUT execution time.");
            }

            var input = new ReconcileExamInput(
                exam,
                k1Answers: context.CapacityAnswers,
                regionOutages: context.Request.RegionOutages,
                poolDecisions: context.Request.PoolDecisions);
            if (!Reconciler.IsPoolUsableForRelease(
                answer,
                input,
                nowUtc,
                context.Request.Parameters,
                1,
                out _))
            {
                return (
                    false,
                    "Fresh K1 no longer permits this PUT.");
            }

            if (HostMode(context.Request.Parameters)
                && await EnsureExamObjectsAsync(context, claimedSeat.Pool, cancellationToken)
                    .ConfigureAwait(false) is { } missing)
            {
                return (false, missing);
            }
        }

        if (action.GovernorCalls.Count == 0)
        {
            return (true, null);
        }

        var pool = action.Pool ?? claimedSeat.Pool;
        await governorGate.WaitAsync(cancellationToken)
            .ConfigureAwait(false);
        try
        {
            var permit = Governor.EvaluateReserved(
                governorState,
                action.GovernorCalls.Select(call =>
                    new GovernorCall(
                        pool.SubscriptionId,
                        pool.Region,
                        call.Kind,
                        call.Count)),
                nowUtc,
                contextGovernorParameters);
            governorState = permit.State;
            return permit.Granted
                ? (true, null)
                : (
                    false,
                    $"Current governor block lasts until "
                    + $"{permit.RetryAtUtc:O}.");
        }
        finally
        {
            governorGate.Release();
        }
    }

    private static bool IsPoolBlockedByLiveFailure(
        ReconcileExamState exam,
        PoolKey target)
    {
        foreach (var seat in exam.Seats)
        {
            var classification = seat.CurrentFailure
                ?? (seat.PendingCreateFailure is { } pending
                    ? FailureClassifier.Classify(pending)
                    : null);
            if (classification?.BlocksLaterBatches != true)
            {
                continue;
            }

            var source = seat.Pool;
            var matches = classification.Scope switch
            {
                FailureScope.Subscription =>
                    target.SubscriptionId.Equals(
                        source.SubscriptionId,
                        StringComparison.Ordinal),
                FailureScope.Region =>
                    target.SubscriptionId.Equals(
                        source.SubscriptionId,
                        StringComparison.Ordinal)
                    && target.Region.Equals(
                        source.Region,
                        StringComparison.Ordinal)
                    && target.VmSize.Equals(
                        source.VmSize,
                        StringComparison.OrdinalIgnoreCase),
                FailureScope.VmSize =>
                    target.SubscriptionId.Equals(
                        source.SubscriptionId,
                        StringComparison.Ordinal)
                    && target.Region.Equals(
                        source.Region,
                        StringComparison.Ordinal)
                    && target.VmSize.Equals(
                        source.VmSize,
                        StringComparison.OrdinalIgnoreCase),
                FailureScope.Zone =>
                    target == source,
                FailureScope.Pool =>
                    target == source,
                _ => false,
            };
            if (matches)
            {
                return true;
            }
        }

        return false;
    }

    private async Task ApplyCallFailureAsync<T>(
        ReconcileAction action,
        Seat claimedSeat,
        PortCallResult<T> response,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var callKind = PrimaryCallKind(
            action.GovernorCalls,
            ReconcileActionKind.Create == action.Kind
                ? GovernorCallKind.ArmWrite
                : GovernorCallKind.ArmDelete);
        var signal = new FailureSignal(
            response.AzureErrorCode,
            response.HttpStatus,
            response.AzureErrorMessage,
            retryAfter: response.RetryAfter,
            callKind: callKind);
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        await followUpGate
            .WaitAsync(cancellationToken)
            .ConfigureAwait(false);
        try
        {
            var latest = await store
                .LoadExamAsync(
                    action.ExamId,
                    cancellationToken)
                .ConfigureAwait(false)
                ?? context.InputState;
            var scope = new ReconcileExamInput(
                latest,
                [
                    new VmObservation(
                        claimedSeat.Resources.VmName,
                        error: signal,
                        observedAtUtc: now),
                ],
                true,
                context.CapacityAnswers,
                context.Request.RegionOutages,
                context.Request.Risk,
                context.Request.RolloutStartedAtUtc,
                context.Request.PoolDecisions)
            {
                ProcessOnlySeatNumbers = [claimedSeat.SeatNumber],
            };
            await governorGate
                .WaitAsync(cancellationToken)
                .ConfigureAwait(false);
            ReconcileResult failureDecision;
            try
            {
                failureDecision = Reconciler.Decide(
                    new ReconcileInput(
                        [
                            scope,
                        ],
                        governorState,
                        now,
                        context.Request.Parameters));
                governorState = failureDecision.GovernorState;
            }
            finally
            {
                governorGate.Release();
            }

            await CommitFollowUpDecisionAsync(
                action,
                latest,
                failureDecision,
                context,
                cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            followUpGate.Release();
        }
    }

    private async Task ApplyObservedOutcomeAsync(
        ReconcileAction action,
        Seat claimedSeat,
        VmObservation observation,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        await followUpGate
            .WaitAsync(cancellationToken)
            .ConfigureAwait(false);
        try
        {
            var latest = await store
                .LoadExamAsync(
                    action.ExamId,
                    cancellationToken)
                .ConfigureAwait(false)
                ?? context.InputState;
            var scope = new ReconcileExamInput(
                latest,
                [observation],
                true,
                context.CapacityAnswers,
                context.Request.RegionOutages,
                context.Request.Risk,
                context.Request.RolloutStartedAtUtc,
                context.Request.PoolDecisions)
            {
                ProcessOnlySeatNumbers = [claimedSeat.SeatNumber],
            };
            await governorGate
                .WaitAsync(cancellationToken)
                .ConfigureAwait(false);
            ReconcileResult followUp;
            try
            {
                followUp = Reconciler.Decide(
                    new ReconcileInput(
                        [scope],
                        governorState,
                        now,
                        context.Request.Parameters));
                governorState = followUp.GovernorState;
            }
            finally
            {
                governorGate.Release();
            }

            await CommitFollowUpDecisionAsync(
                action,
                latest,
                followUp,
                context,
                cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            followUpGate.Release();
        }
    }

    private async Task<bool> CommitFollowUpDecisionAsync(
        ReconcileAction sourceAction,
        ReconcileExamState latest,
        ReconcileResult decision,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var desiredSeats = decision.Seats
            .Where(desired =>
            {
                var current = latest.Seats.SingleOrDefault(
                    seat => seat.SeatNumber == desired.SeatNumber);
                return current is not null
                    && desired.Version > current.Version;
            })
            .OrderBy(desired =>
                desired.BufferPromotionForSeatNumber
                    == sourceAction.SeatNumber
                    ? 0
                    : 1)
            .ThenBy(desired => desired.SeatNumber)
            .ToArray();
        var committedSeats = new HashSet<int>();
        var success = true;
        foreach (var desired in desiredSeats)
        {
            var current = latest.Seats.Single(
                seat => seat.SeatNumber == desired.SeatNumber);
            var additionalAttempts = Math.Max(
                0,
                desired.HighestAttemptIssued
                - current.HighestAttemptIssued);
            if (additionalAttempts > 0
                && !Reconciler.CanReserveAttempts(
                    latest.Seats.ToArray(),
                    additionalAttempts,
                    context.Request.Parameters.RolloutAttemptFactor,
                    context.Request.Parameters
                        .OperatorApprovedBeyondRolloutLimit))
            {
                success = false;
                break;
            }

            var claim = await store.TryReplaceSeatAsync(
                sourceAction.ExamId,
                current.Version,
                desired,
                cancellationToken).ConfigureAwait(false);
            if (!claim.Succeeded)
            {
                success = false;
                break;
            }

            committedSeats.Add(desired.SeatNumber);
            latest = new ReconcileExamState(
                latest.Plan,
                latest.Seats.Select(seat =>
                    seat.SeatNumber == desired.SeatNumber
                        ? desired
                        : seat),
                latest.BlockedPools,
                batchReleases: latest.BatchReleases,
                examCodeRegistry: latest.ExamCodeRegistry);
        }

        var state = decision.Exams.Single();
        await store.SaveDecisionStateAsync(
            sourceAction.ExamId,
            state.BlockedPools,
            state.BatchReleases,
            cancellationToken).ConfigureAwait(false);
        if (success)
        {
            context.AddEvents(decision.Events.Where(item =>
                item.SeatNumber is null
                || committedSeats.Contains(item.SeatNumber.Value)));
        }

        return success;
    }

    private async Task ApplyCleanupFailureAsync<T>(
        ReconcileAction action,
        Seat claimedSeat,
        PortCallResult<T> response,
        SeatResourceNames resources,
        ExecutionContext context,
        CancellationToken cancellationToken,
        string detail = "Cleanup response failed or is uncertain; intent retained.")
    {
        var retryAfter = response.RetryAfter
            ?? context.Request.Parameters.CleanupRetry;
        var current = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        var updated = action.Kind == ReconcileActionKind.DeleteCleanup
            ? SeatStateMachine.MarkVmDeleteSubmitted(
                claimedSeat,
                resources,
                current,
                current.Add(retryAfter))
            : SeatStateMachine.MarkIdentityDeleteSubmitted(
                claimedSeat,
                resources,
                current,
                current.Add(retryAfter));
        var committed = await ReplaceAfterCallAsync(
            action.ExamId,
            claimedSeat.Version,
            updated,
            context,
            cancellationToken).ConfigureAwait(false);
        if (!committed)
        {
            return;
        }

        context.AddEvent(new ReconcileEvent(
            current,
            action.ExamId,
            claimedSeat.SeatNumber,
            updated.Version,
            action.Kind,
            updated.State,
            FailureClassifier.Classify(
                new FailureSignal(
                    response.AzureErrorCode,
                    response.HttpStatus,
                    response.AzureErrorMessage,
                    retryAfter: response.RetryAfter)),
            updated.LadderStep,
            detail));
    }

    private async Task<bool> ReplaceAfterCallAsync(
        string examId,
        long expectedVersion,
        Seat replacement,
        ExecutionContext context,
        CancellationToken cancellationToken)
    {
        var result = await store
            .TryReplaceSeatAsync(
                examId,
                expectedVersion,
                replacement,
                cancellationToken)
            .ConfigureAwait(false);
        return result.Succeeded;
    }

    private async Task<SeatClaimResult> ClaimAsync(
        ExecutionContext context,
        string examId,
        long expectedVersion,
        Seat desired,
        CancellationToken cancellationToken)
    {
        await followUpGate
            .WaitAsync(cancellationToken)
            .ConfigureAwait(false);
        try
        {
            var latest = await store
                .LoadExamAsync(examId, cancellationToken)
                .ConfigureAwait(false);
            var current = latest?.Seats.SingleOrDefault(
                seat => seat.SeatNumber == desired.SeatNumber);
            if (latest is null || current is null)
            {
                return new SeatClaimResult(SeatClaimStatus.NotFound);
            }

            if (current.Version != expectedVersion)
            {
                return new SeatClaimResult(
                    SeatClaimStatus.VersionConflict,
                    current);
            }

            var additionalAttempts = Math.Max(
                0,
                desired.HighestAttemptIssued
                - current.HighestAttemptIssued);
            if (additionalAttempts > 0
                && !Reconciler.CanReserveAttempts(
                    latest.Seats.ToArray(),
                    additionalAttempts,
                    context.Request.Parameters.RolloutAttemptFactor,
                    context.Request.Parameters
                        .OperatorApprovedBeyondRolloutLimit))
            {
                return new SeatClaimResult(
                    SeatClaimStatus.AttemptLimitReached,
                    current);
            }

            return await store
                .TryReplaceSeatAsync(
                    examId,
                    expectedVersion,
                    desired,
                    cancellationToken)
                .ConfigureAwait(false);
        }
        finally
        {
            followUpGate.Release();
        }
    }

    private GovernorParameters contextGovernorParameters =
        GovernorParameters.Default;

    private async Task<int> ReserveProbeBatchAsync(
        IReadOnlyList<Seat> seats,
        PoolKey pool,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        if (seats.Count == 0)
        {
            return 0;
        }

        await governorGate
            .WaitAsync(cancellationToken)
            .ConfigureAwait(false);
        try
        {
            var low = 1;
            var high = seats.Count;
            var bestCount = 0;
            GovernorSnapshot? deniedState = null;
            while (low <= high)
            {
                var count = low + (high - low) / 2;
                var permit = Governor.Evaluate(
                    governorState,
                    ProbeCosts(count)
                        .Concat(Reconciler.CreateCalls())
                        .GroupBy(cost => cost.Kind)
                        .Select(group => new GovernorCallCost(
                            group.Key,
                            group.Sum(cost => cost.Count)))
                        .Select(cost =>
                        new GovernorCall(
                            pool.SubscriptionId,
                            pool.Region,
                            cost.Kind,
                            cost.Count)),
                    nowUtc,
                    contextGovernorParameters);
                if (permit.Granted)
                {
                    bestCount = count;
                    low = count + 1;
                }
                else
                {
                    high = count - 1;
                    deniedState = permit.State;
                }
            }

            if (bestCount > 0)
            {
                governorState = Governor.Evaluate(
                    governorState,
                    ProbeCosts(bestCount).Select(cost =>
                        new GovernorCall(
                            pool.SubscriptionId,
                            pool.Region,
                            cost.Kind,
                            cost.Count)),
                    nowUtc,
                    contextGovernorParameters).State;
            }
            else if (deniedState is not null)
            {
                governorState = deniedState;
            }

            return bestCount;
        }
        finally
        {
            governorGate.Release();
        }
    }

    private bool HasTickBudget(
        DateTimeOffset startedAt,
        DateTimeOffset nowUtc) =>
        nowUtc - startedAt < options.TickBudget;

    private static GovernorCallCost[] ProbeCosts(int seatCount) =>
    [
        new(GovernorCallKind.ArmRead, 1),
        new(GovernorCallKind.ArmWrite, seatCount),
        new(GovernorCallKind.ComputeUpdateVm, seatCount),
    ];

    private async Task<bool> ReserveOnlyAsync(
        IReadOnlyCollection<GovernorCallCost> costs,
        PoolKey? pool,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        if (costs.Count == 0 || pool is null)
        {
            return true;
        }

        await governorGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var permit = Governor.Evaluate(
                governorState,
                costs.Select(cost => new GovernorCall(
                    pool.SubscriptionId,
                    pool.Region,
                    cost.Kind,
                    cost.Count)),
                nowUtc,
                contextGovernorParameters);
            governorState = permit.State;
            return permit.Granted;
        }
        finally
        {
            governorGate.Release();
        }
    }

    private async Task ApplyResponseAsync<T>(
        PortCallResult<T> response,
        IReadOnlyCollection<GovernorCallCost> reservedCosts,
        PoolKey? pool,
        DateTimeOffset nowUtc,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (pool is null)
        {
            return;
        }

        await governorGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var reserved = reservedCosts
                .GroupBy(cost => cost.Kind)
                .ToDictionary(
                    group => group.Key,
                    group => group.Sum(cost => cost.Count));
            var actual = response.CallCosts
                .GroupBy(cost => cost.Kind)
                .ToDictionary(
                    group => group.Key,
                    group => group.Sum(cost => cost.Count));
            var extra = actual
                .Where(pair =>
                    pair.Value > reserved.GetValueOrDefault(pair.Key))
                .Select(pair => new GovernorCall(
                    pool.SubscriptionId,
                    pool.Region,
                    pair.Key,
                    pair.Value - reserved.GetValueOrDefault(pair.Key)))
                .ToArray();
            if (extra.Length > 0)
            {
                governorState = Governor.Evaluate(
                    governorState,
                    extra,
                    nowUtc,
                    contextGovernorParameters).State;
            }

            if (response.RemainingArmReadCalls is { } reads)
            {
                governorState = Governor.CorrectRemaining(
                    governorState,
                    new GovernorCall(
                        pool.SubscriptionId,
                        pool.Region,
                        GovernorCallKind.ArmRead),
                    nowUtc,
                    reads,
                    contextGovernorParameters);
            }

            if (response.RemainingArmWriteCalls is { } writes)
            {
                governorState = Governor.CorrectRemaining(
                    governorState,
                    new GovernorCall(
                        pool.SubscriptionId,
                        pool.Region,
                        GovernorCallKind.ArmWrite),
                    nowUtc,
                    writes,
                    contextGovernorParameters);
            }

            if (response.RemainingArmDeleteCalls is { } deletes)
            {
                governorState = Governor.CorrectRemaining(
                    governorState,
                    new GovernorCall(
                        pool.SubscriptionId,
                        pool.Region,
                        GovernorCallKind.ArmDelete),
                    nowUtc,
                    deletes,
                    contextGovernorParameters);
            }

            foreach (var remaining in response.RemainingResourceCalls)
            {
                var kind = remaining.Policy switch
                {
                    var policy when policy.Contains(
                        "PutVMSubscriptionMaximum",
                        StringComparison.OrdinalIgnoreCase)
                        => GovernorCallKind.ComputePutVm,
                    var policy when policy.Contains(
                        "UpdateVMSubscriptionMaximum",
                        StringComparison.OrdinalIgnoreCase)
                        => GovernorCallKind.ComputeUpdateVm,
                    var policy when policy.Contains(
                        "DeleteVMSubscriptionMaximum",
                        StringComparison.OrdinalIgnoreCase)
                        => GovernorCallKind.ComputeDeleteVm,
                    _ => (GovernorCallKind?)null,
                };
                if (kind is not null)
                {
                    governorState = Governor.CorrectRemaining(
                        governorState,
                        new GovernorCall(
                            pool.SubscriptionId,
                            pool.Region,
                            kind.Value),
                        nowUtc,
                        remaining.Count,
                        contextGovernorParameters);
                }
            }

            if (response.RetryAfter is { } retryAfter)
            {
                var kind = PrimaryCallKind(
                    response.CallCosts.Count > 0
                        ? response.CallCosts
                        : reservedCosts,
                    GovernorCallKind.ArmWrite);
                governorState = Governor.ApplyRetryAfter(
                    governorState,
                    new GovernorCall(
                        pool.SubscriptionId,
                        pool.Region,
                        kind),
                    nowUtc,
                    retryAfter,
                    contextGovernorParameters);
            }
        }
        finally
        {
            governorGate.Release();
        }
    }

    private static bool IsExternal(ReconcileAction action) =>
        action.Kind is ReconcileActionKind.Create
            or ReconcileActionKind.DeleteCleanup
            or ReconcileActionKind.DeleteIdentityCleanup
            or ReconcileActionKind.HostCall;

    private static bool ReservedExamCodeMatches(
        ReconcileExamState state,
        Seat seat)
    {
        try
        {
            return state.ExamCodeRegistry
                .Get(state.ExamId, seat.NamingRole)
                .Code
                .Equals(
                    seat.AllocatedExamCode,
                    StringComparison.Ordinal);
        }
        catch (KeyNotFoundException)
        {
            return false;
        }
    }

    private static GovernorCallKind PrimaryCallKind(
        IReadOnlyCollection<GovernorCallCost> costs,
        GovernorCallKind fallback) =>
        costs
            .OrderBy(cost => cost.Kind)
            .Select(cost => cost.Kind)
            .FirstOrDefault(fallback);

    private static VmObservation EmptyObservation(string vmName) =>
        new(vmName);

    private static VmObservation Merge(
        VmObservation current,
        bool? sessionHostReady = null,
        bool? probeSucceeded = null,
        bool? drainConfirmed = null,
        bool? identityDeletionConfirmed = null,
        bool? identityReady = null,
        bool? drainModeEnabled = null,
        DateTimeOffset? observedAtUtc = null,
        DateTimeOffset? avdObservedAtUtc = null,
        DateTimeOffset? probeObservedAtUtc = null,
        DateTimeOffset? identityObservedAtUtc = null,
        bool? sessionHostUsable = null,
        int? sessions = null) =>
        new(
            current.VmName,
            current.ProvisioningState,
            current.PowerState,
            sessionHostReady ?? current.SessionHostReady,
            probeSucceeded ?? current.ProbeSucceeded,
            current.Error,
            drainConfirmed ?? current.DrainConfirmed,
            current.DeletionConfirmed,
            identityDeletionConfirmed
                ?? current.IdentityDeletionConfirmed,
            observedAtUtc ?? current.ObservedAtUtc,
            identityReady ?? current.IdentityReady,
            drainModeEnabled ?? current.DrainModeEnabled,
            avdObservedAtUtc ?? current.AvdObservedAtUtc,
            probeObservedAtUtc ?? current.ProbeObservedAtUtc,
            identityObservedAtUtc ?? current.IdentityObservedAtUtc,
            sessionHostUsable ?? current.SessionHostUsable,
            sessions ?? current.Sessions);

    private void SetGovernorState(GovernorSnapshot snapshot)
    {
        governorState = snapshot;
    }

    private static IReadOnlyList<ReconcileEvent>
        CollectCommittedEvents(
            IReadOnlyList<ReconcileEvent> events,
            ExecutionContext context,
            IReadOnlyList<TickActionExecution> executions)
    {
        var all = events
            .Where(item =>
                item.SeatNumber is null
                || context.CommittedSeats.Contains(
                    item.SeatNumber.Value)
                && !executions.Any(execution =>
                    execution.Action.SeatNumber == item.SeatNumber
                    && execution.ClaimStatus
                        is SeatClaimStatus.VersionConflict
                        or SeatClaimStatus.NotFound))
            .ToList();
        all.AddRange(context.ExtraEvents);
        return all
            .OrderBy(item => item.AtUtc)
            .ThenBy(item => item.ExamId, StringComparer.Ordinal)
            .ThenBy(item => item.SeatNumber ?? 0)
            .ThenBy(item => item.Action)
            .ThenBy(item => item.SeatVersion ?? 0)
            .ThenBy(
                item => item.RuleOrParameter,
                StringComparer.Ordinal)
            .ToArray();
    }

    private sealed record ObservationBatch(
        IReadOnlyList<PoolCapacityAnswer> CapacityAnswers,
        IReadOnlyList<VmObservation> Observations,
        bool Complete,
        IReadOnlyDictionary<string, string> AvdObjectIds,
        IReadOnlyDictionary<string, string> IdentityObjectIds,
        IReadOnlyCollection<string> UnobservedVmNames,
        IReadOnlyDictionary<int, HostEvidence> HostEvidence);

    private sealed class ExecutionContext
    {
        public ExecutionContext(
            TickRequest request,
            ReconcileExamState inputState,
            ReconcileResult decision,
            IReadOnlyList<PoolCapacityAnswer> capacityAnswers,
            DateTimeOffset startedAtUtc)
        {
            Request = request;
            InputState = inputState;
            Decision = decision;
            CapacityAnswers = capacityAnswers;
            StartedAtUtc = startedAtUtc;
        }

        public TickRequest Request { get; }

        public ReconcileExamState InputState { get; }

        public ReconcileResult Decision { get; }

        public IReadOnlyList<PoolCapacityAnswer> CapacityAnswers { get; }

        public DateTimeOffset StartedAtUtc { get; }

        public HashSet<int> CommittedSeats { get; } = [];

        public List<ReconcileEvent> ExtraEvents { get; } = [];

        // Onder de tokenpoort gezet: na een weigering vraagt de rest van de tick niet opnieuw.
        public bool TokenRefused { get; set; }

        // Onder de examenobjectpoort gezet, met hetzelfde doel.
        public string? ExamObjectsFailure { get; set; }

        public void CommitEvents(int seatNumber)
        {
            lock (CommittedSeats)
            {
                CommittedSeats.Add(seatNumber);
            }
        }

        public void AddEvent(ReconcileEvent @event)
        {
            lock (ExtraEvents)
            {
                ExtraEvents.Add(@event);
            }
        }

        public void AddEvents(IEnumerable<ReconcileEvent> events)
        {
            lock (ExtraEvents)
            {
                ExtraEvents.AddRange(events);
            }
        }
    }
}
