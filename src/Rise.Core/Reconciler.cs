using System.Diagnostics.CodeAnalysis;

namespace Rise.Core;

public enum ReconcileActionKind
{
    Observe,
    ReleaseBatch,
    ClaimCreate,
    Create,
    Adopt,
    Transition,
    MarkFailed,
    Replace,
    DeleteCleanup,
    DeleteIdentityCleanup,
    UseBuffer,
    ReplanBatch,
    ShiftRegion,
    RefreshK1,
    NotifyHuman,
    RequestOperatorDecision,
    DeferRetry,
    HostCall,
}

public sealed record GovernorCallCost(
    GovernorCallKind Kind,
    int Count)
{
    public int Total => Count;
}

public sealed record ReconcileAction
{
    public ReconcileAction(
        ReconcileActionKind kind,
        string examId,
        int? seatNumber,
        PoolKey? pool,
        SeatResourceNames? resources,
        long? seatVersion,
        IEnumerable<GovernorCallCost>? governorCalls,
        string ruleOrParameter,
        int? batchSequence = null,
        int? ladderStep = null,
        long? batchVmCount = null,
        TimeSpan? estimatedDuration = null,
        HumanNotification? humanNotification = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (seatNumber is < 1 or > NamingPolicy.MaximumEncodedSeatNumber)
        {
            throw new ArgumentOutOfRangeException(nameof(seatNumber));
        }

        if (seatVersion <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(seatVersion));
        }

        if (batchSequence <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(batchSequence));
        }

        if (batchVmCount <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(batchVmCount));
        }

        if (estimatedDuration < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(
                nameof(estimatedDuration));
        }

        Kind = kind;
        ExamId = examId.Trim();
        SeatNumber = seatNumber;
        Pool = pool;
        Resources = resources;
        SeatVersion = seatVersion;
        GovernorCalls = RecordLists.Copy(
            (governorCalls ?? Array.Empty<GovernorCallCost>())
                .Select(call =>
                {
                    ArgumentNullException.ThrowIfNull(call);
                    if (call.Count <= 0)
                    {
                        throw new ArgumentException(
                            "Governor call costs must be positive.",
                            nameof(governorCalls));
                    }

                    return call;
                })
                .OrderBy(call => call.Kind)
                .ThenBy(call => call.Count));
        RuleOrParameter = ruleOrParameter
            ?? throw new ArgumentNullException(nameof(ruleOrParameter));
        BatchSequence = batchSequence;
        LadderStep = ladderStep;
        BatchVmCount = batchVmCount;
        EstimatedDuration = estimatedDuration
            ?? ActionTimingParameters.DefaultFor(kind);
        HumanNotification = humanNotification;
    }

    public ReconcileActionKind Kind { get; }

    public string ExamId { get; }

    public int? SeatNumber { get; }

    public PoolKey? Pool { get; }

    public SeatResourceNames? Resources { get; }

    public long? SeatVersion { get; }

    public IReadOnlyList<GovernorCallCost> GovernorCalls { get; }

    public int GovernorCallCount =>
        GovernorCalls.Sum(call => call.Count);

    public string RuleOrParameter { get; }

    public int? BatchSequence { get; }

    public int? LadderStep { get; }

    public long? BatchVmCount { get; }

    public TimeSpan EstimatedDuration { get; }

    public HumanNotification? HumanNotification { get; }

    /// <summary>The guest, VM or AVD call of a <see cref="ReconcileActionKind.HostCall"/> action.</summary>
    public HostCallRequest? HostRequest { get; init; }

    internal int? RelatedSeatNumber { get; init; }
}

public sealed record ReconcileEvent(
    DateTimeOffset AtUtc,
    string ExamId,
    int? SeatNumber,
    long? SeatVersion,
    ReconcileActionKind Action,
    SeatState? State,
    FailureClassification? Failure,
    int? LadderStep,
    string RuleOrParameter);

public sealed record VmObservation
{
    public VmObservation(
        string vmName,
        string? provisioningState = null,
        string? powerState = null,
        bool? sessionHostReady = null,
        bool? probeSucceeded = null,
        FailureSignal? error = null,
        bool? drainConfirmed = null,
        bool? deletionConfirmed = null,
        bool? identityDeletionConfirmed = null,
        DateTimeOffset? observedAtUtc = null,
        bool? identityReady = null,
        bool? drainModeEnabled = null,
        DateTimeOffset? avdObservedAtUtc = null,
        DateTimeOffset? probeObservedAtUtc = null,
        DateTimeOffset? identityObservedAtUtc = null,
        bool? sessionHostUsable = null,
        int? sessions = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(vmName);
        if (observedAtUtc is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException(
                "The observation time must be in UTC.",
                nameof(observedAtUtc));
        }

        VmName = vmName.Trim();
        ProvisioningState = provisioningState?.Trim();
        PowerState = powerState?.Trim();
        SessionHostReady = sessionHostReady;
        SessionHostUsable = sessionHostUsable;
        Sessions = sessions;
        ProbeSucceeded = probeSucceeded;
        Error = error;
        DrainConfirmed = drainConfirmed;
        DeletionConfirmed = deletionConfirmed;
        IdentityDeletionConfirmed = identityDeletionConfirmed;
        ObservedAtUtc = observedAtUtc;
        IdentityReady = identityReady;
        DrainModeEnabled = drainModeEnabled;
        AvdObservedAtUtc = avdObservedAtUtc
            ?? (
                sessionHostReady is not null
                || drainConfirmed is not null
                    ? observedAtUtc
                    : null);
        ProbeObservedAtUtc = probeObservedAtUtc
            ?? (
                probeSucceeded is not null
                    ? observedAtUtc
                    : null);
        IdentityObservedAtUtc = identityObservedAtUtc
            ?? (
                identityReady is not null
                    ? observedAtUtc
                    : null);
    }

    public string VmName { get; }

    public string? ProvisioningState { get; }

    public string? PowerState { get; }

    public bool? SessionHostReady { get; }

    /// <summary>Users can connect: only non-fatal health checks may have failed.</summary>
    public bool? SessionHostUsable { get; }

    /// <summary>User sessions on the session host as AVD counts them, disconnected ones included.</summary>
    public int? Sessions { get; }

    public bool? ProbeSucceeded { get; }

    public FailureSignal? Error { get; }

    public bool? DrainConfirmed { get; }

    public bool? DeletionConfirmed { get; }

    public bool? IdentityDeletionConfirmed { get; }

    public DateTimeOffset? ObservedAtUtc { get; }

    public bool? IdentityReady { get; }

    /// <summary>
    /// Actual read-back of AVD drain mode: true means new sessions are blocked.
    /// </summary>
    public bool? DrainModeEnabled { get; }

    public DateTimeOffset? AvdObservedAtUtc { get; }

    public DateTimeOffset? ProbeObservedAtUtc { get; }

    public DateTimeOffset? IdentityObservedAtUtc { get; }

    public bool IsProvisioningSucceeded =>
        ProvisioningState?.Equals(
            "Succeeded",
            StringComparison.OrdinalIgnoreCase) == true;

    public bool IsRunning =>
        PowerState?.Equals(
            "Running",
            StringComparison.OrdinalIgnoreCase) == true
        || PowerState?.Equals(
            "VM running",
            StringComparison.OrdinalIgnoreCase) == true;

    public bool IsOperational =>
        IsRunning || IsProvisioningSucceeded && PowerState is null;

    /// <summary>The VM list still has the VM and it is not being deleted.</summary>
    public bool Exists =>
        ProvisioningState is { } state
        && !state.Equals("Deleting", StringComparison.OrdinalIgnoreCase);

    public bool IsTerminalFailure =>
        Error is not null
        || ProvisioningState?.Equals(
            "Failed",
            StringComparison.OrdinalIgnoreCase) == true
        || ProvisioningState?.Equals(
            "Canceled",
            StringComparison.OrdinalIgnoreCase) == true;

    /// <summary>Mislukt zonder bekende reden.</summary>
    public bool IsUncodedFailure =>
        IsTerminalFailure
        && (Error?.Code is null
            || Error.Code == FailureSignal.UncodedProvisioningFailure);

    public bool HasCurrentReadyEvidence =>
        SessionHostReady == true
        && ProbeSucceeded == true
        && DrainConfirmed == true
        && DrainModeEnabled == false
        && IdentityReady == true;

    public bool HasReadyEvidenceAt(
        DateTimeOffset nowUtc,
        TimeSpan maximumAge)
    {
        if (!HasCurrentReadyEvidence)
        {
            return false;
        }

        return IsCurrent(
                AvdObservedAtUtc,
                nowUtc,
                maximumAge)
            && IsCurrent(
                ProbeObservedAtUtc,
                nowUtc,
                maximumAge)
            && IsCurrent(
                IdentityObservedAtUtc,
                nowUtc,
                maximumAge);
    }

    public bool HasSessionHostEvidenceAt(
        DateTimeOffset nowUtc,
        TimeSpan maximumAge)
    {
        if (SessionHostReady != true
            || DrainConfirmed != true
            || DrainModeEnabled != true
            || IdentityReady != true)
        {
            return false;
        }

        return IsCurrent(
                AvdObservedAtUtc,
                nowUtc,
                maximumAge)
            && IsCurrent(
                IdentityObservedAtUtc,
                nowUtc,
                maximumAge);
    }

    public bool HasProbeEvidenceAt(
        DateTimeOffset nowUtc,
        TimeSpan maximumAge) =>
        ProbeSucceeded == true
        && IsCurrent(
            ProbeObservedAtUtc,
            nowUtc,
            maximumAge);

    // With host steps the probe runs in the guest, so a Ready host stays Ready on AVD evidence alone.
    public bool HasAvdReadyEvidenceAt(
        DateTimeOffset nowUtc,
        TimeSpan maximumAge,
        bool acceptNonFatalFailures = false) =>
        (SessionHostReady == true || acceptNonFatalFailures && SessionHostUsable == true)
        && DrainConfirmed == true
        && DrainModeEnabled == false
        && IsCurrent(
            AvdObservedAtUtc,
            nowUtc,
            maximumAge);

    private static bool IsCurrent(
        DateTimeOffset? observedAt,
        DateTimeOffset nowUtc,
        TimeSpan maximumAge) =>
        observedAt is not null
        && observedAt <= nowUtc
        && nowUtc - observedAt <= maximumAge;
}

public enum ReconcileBatchDisposition
{
    Released,
    Skipped,
}

public sealed record ReconcileBatchRelease(
    int BatchSequence,
    DateTimeOffset ReleasedAtUtc,
    DateTimeOffset? K1AssessedAtUtc = null,
    ReconcileBatchDisposition Disposition = ReconcileBatchDisposition.Released);

public sealed record ReconcileExamState
{
    public ReconcileExamState(
        ExaminationPlan plan,
        IEnumerable<Seat>? seats = null,
        IEnumerable<PoolKey>? blockedPools = null,
        IEnumerable<int>? releasedBatches = null,
        IEnumerable<ReconcileBatchRelease>? batchReleases = null,
        ExamCodeRegistry? examCodeRegistry = null)
    {
        ArgumentNullException.ThrowIfNull(plan);
        Plan = plan;
        var seatCopy = RecordLists.Copy(
            (seats ?? Array.Empty<Seat>())
                .Select(seat =>
                    seat ?? throw new ArgumentException(
                        "Seats cannot contain null.",
                        nameof(seats)))
                .OrderBy(seat => seat.SeatNumber)
                .ThenBy(seat => seat.HighestAttemptIssued)
                .ThenBy(seat => seat.Attempt));
        if (seatCopy.Select(seat => seat.SeatNumber)
            .Distinct()
            .Count() != seatCopy.Count)
        {
            throw new ArgumentException(
                "Seat numbers must be unique in one exam.",
                nameof(seats));
        }

        if (seatCopy.Any(seat =>
            !seat.ExamId.Equals(
                plan.ExamId,
                StringComparison.Ordinal)))
        {
            throw new ArgumentException(
                "All seats must belong to the plan exam.",
                nameof(seats));
        }

        Seats = seatCopy;
        BlockedPools = RecordLists.Copy(
            (blockedPools ?? Array.Empty<PoolKey>())
                .Distinct()
                .OrderBy(pool => pool.StableId, StringComparer.Ordinal));
        var releaseList = (batchReleases ?? []).Select(release =>
            release ?? throw new ArgumentException(
                "Batch releases cannot contain null.",
                nameof(batchReleases)))
            .ToList();
        releaseList.AddRange(
            (releasedBatches ?? []).Where(sequence =>
                !releaseList.Any(release =>
                    release.BatchSequence == sequence))
                .Select(sequence => new ReconcileBatchRelease(
                    sequence,
                    DateTimeOffset.UnixEpoch)));
        if (releaseList.Any(release =>
            release.BatchSequence <= 0
            || release.ReleasedAtUtc.Offset != TimeSpan.Zero
            || release.K1AssessedAtUtc is { Offset: not { Ticks: 0 } }))
        {
            throw new ArgumentException(
                "Batch release sequence and UTC timestamps must be valid.",
                nameof(batchReleases));
        }

        if (releaseList.GroupBy(release => release.BatchSequence)
            .Any(group => group.Count() > 1))
        {
            throw new ArgumentException(
                "A batch can have only one release record.",
                nameof(batchReleases));
        }

        BatchReleases = RecordLists.Copy(
            releaseList
                .OrderBy(release => release.BatchSequence)
                .ThenBy(release => release.ReleasedAtUtc));
        ReleasedBatches = RecordLists.Copy(
            BatchReleases
                .Where(release =>
                    release.Disposition
                        == ReconcileBatchDisposition.Released)
                .Select(release => release.BatchSequence));
        ExamCodeRegistry = examCodeRegistry
            ?? ExamCodeRegistryFromSeats(
                plan.ExamId,
                seatCopy);
    }

    public string ExamId => Plan.ExamId;

    public ExaminationPlan Plan { get; }

    public IReadOnlyList<Seat> Seats { get; }

    public IReadOnlyList<PoolKey> BlockedPools { get; }

    public IReadOnlyList<int> ReleasedBatches { get; }

    public IReadOnlyList<ReconcileBatchRelease> BatchReleases { get; }

    /// <summary>
    /// Durable input snapshot of the exam-code reservation used by every
    /// attempt in this exam state.
    /// </summary>
    public ExamCodeRegistry ExamCodeRegistry { get; }

    public static ReconcileExamState FromPlan(
        ExaminationPlan plan,
        NamingPolicy? naming = null,
        string? allocatedExamCode = null,
        ExamCodeRegistry? examCodeRegistry = null)
    {
        ArgumentNullException.ThrowIfNull(plan);
        var seats = new List<Seat>();
        var registry = examCodeRegistry ?? ExamCodeRegistry.Empty;
        var codes = new Dictionary<SeatRole, string>();
        foreach (var role in Enum.GetValues<SeatRole>())
        {
            if (allocatedExamCode is not null
                && role == SeatRole.Exam)
            {
                registry = AddExplicitAssignment(
                    registry,
                    plan.ExamId,
                    role,
                    allocatedExamCode);
            }

            ExamCodeAssignment assignment;
            try
            {
                assignment = registry.Get(plan.ExamId, role);
            }
            catch (KeyNotFoundException)
            {
                var allocation = registry.Allocate(
                    plan.ExamId,
                    role,
                    naming);
                registry = allocation.Registry;
                assignment = allocation.Assignment;
            }

            codes[role] = assignment.Code;
        }
        var seatNumber = 1;
        foreach (var pool in plan.Pools.OrderBy(
            item => item.Pool.Key.StableId,
            StringComparer.Ordinal))
        {
            var batchCounts = pool.Batches
                .OrderBy(batch => batch.Sequence)
                .Select(batch => (
                    Sequence: batch.Sequence,
                    Remaining: batch.AttemptVms))
                .ToList();
            var batchIndex = 0;
            for (long index = 0; index < pool.RequiredVms; index++)
            {
                seats.Add(Seat.Planned(
                    plan.ExamId,
                    seatNumber++,
                    SeatRole.Exam,
                    pool.Pool.Key,
                    naming,
                    ConsumeBatch(batchCounts, ref batchIndex),
                    equivalenceClass: pool.Pool.EquivalenceClass,
                    allocatedExamCode: codes[SeatRole.Exam]));
            }

            for (long index = 0; index < pool.ExtraVms; index++)
            {
                seats.Add(Seat.Planned(
                    plan.ExamId,
                    seatNumber++,
                    SeatRole.Buffer,
                    pool.Pool.Key,
                    naming,
                    ConsumeBatch(batchCounts, ref batchIndex),
                    equivalenceClass: pool.Pool.EquivalenceClass,
                    allocatedExamCode: codes[SeatRole.Buffer]));
            }
        }

        return new ReconcileExamState(
            plan,
            seats,
            examCodeRegistry: registry);
    }

    private static ExamCodeRegistry AddExplicitAssignment(
        ExamCodeRegistry registry,
        string examId,
        SeatRole role,
        string code)
    {
        try
        {
            var existing = registry.Get(examId, role);
            return existing.Code.Equals(
                code,
                StringComparison.Ordinal)
                ? registry
                : throw new ArgumentException(
                    "The explicit exam code conflicts with the registry.");
        }
        catch (KeyNotFoundException)
        {
            return new ExamCodeRegistry(
                registry.Assignments.Append(
                    new ExamCodeAssignment(
                        examId,
                        role,
                        code)));
        }
    }

    private static ExamCodeRegistry ExamCodeRegistryFromSeats(
        string examId,
        IReadOnlyList<Seat> seats)
    {
        var assignments = seats
            .GroupBy(seat => seat.NamingRole)
            .OrderBy(group => group.Key)
            .Select(group =>
            {
                var codes = group
                    .Select(seat => seat.AllocatedExamCode)
                    .Distinct(StringComparer.Ordinal)
                    .ToArray();
                if (codes.Length != 1)
                {
                    throw new ArgumentException(
                        $"Seats in role {group.Key} do not share one exam code.");
                }

                return new ExamCodeAssignment(
                    examId,
                    group.Key,
                    codes[0]);
            })
            .ToArray();
        return new ExamCodeRegistry(assignments);
    }

    private static int? ConsumeBatch(
        IList<(int Sequence, long Remaining)> batches,
        ref int index)
    {
        while (index < batches.Count
            && batches[index].Remaining <= 0)
        {
            index++;
        }

        if (index >= batches.Count)
        {
            return null;
        }

        var current = batches[index];
        batches[index] = (
            current.Sequence,
            checked(current.Remaining - 1));
        return current.Sequence;
    }
}

public sealed record RegionOutageSignal
{
    public RegionOutageSignal(
        string region,
        DateTimeOffset detectedAtUtc,
        bool active = true)
    {
        if (detectedAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The outage detection time must be in UTC.",
                nameof(detectedAtUtc));
        }

        Region = Normalization.Region(region, nameof(region));
        DetectedAtUtc = detectedAtUtc;
        Active = active;
    }

    public string Region { get; }

    public DateTimeOffset DetectedAtUtc { get; }

    public bool Active { get; }
}

public sealed record ReconcilePoolDecision
{
    public ReconcilePoolDecision(
        PoolKey pool,
        bool blocked,
        DateTimeOffset decidedAtUtc,
        string ruleOrParameter)
    {
        ArgumentNullException.ThrowIfNull(pool);
        if (decidedAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The K6 decision time must be in UTC.",
                nameof(decidedAtUtc));
        }

        ArgumentException.ThrowIfNullOrWhiteSpace(ruleOrParameter);
        Pool = pool;
        Blocked = blocked;
        DecidedAtUtc = decidedAtUtc;
        RuleOrParameter = ruleOrParameter.Trim();
    }

    public PoolKey Pool { get; }

    public bool Blocked { get; }

    public DateTimeOffset DecidedAtUtc { get; }

    public string RuleOrParameter { get; }
}

public sealed record HumanRecoveryOption(
    string Code,
    string Description,
    decimal? EstimatedAdditionalCostUsd = null);

public sealed record HumanNotification(
    string ReasonCode,
    IReadOnlyList<HumanRecoveryOption> Options,
    decimal? EstimatedAdditionalCostUsd,
    TimeSpan RemainingTime,
    double? CurrentSuccessProbability,
    double? ThresholdProbability);

public sealed record ReconcileRiskSignal
{
    public ReconcileRiskSignal(
        double successProbabilityByDeadline,
        double humanNotificationThreshold,
        decimal? estimatedAdditionalCostUsd = null,
        IEnumerable<HumanRecoveryOption>? options = null)
    {
        if (!double.IsFinite(successProbabilityByDeadline)
            || successProbabilityByDeadline is < 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(successProbabilityByDeadline));
        }

        if (!double.IsFinite(humanNotificationThreshold)
            || humanNotificationThreshold is < 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(humanNotificationThreshold));
        }

        SuccessProbabilityByDeadline = successProbabilityByDeadline;
        HumanNotificationThreshold = humanNotificationThreshold;
        EstimatedAdditionalCostUsd = estimatedAdditionalCostUsd;
        Options = RecordLists.Copy(options);
    }

    public double SuccessProbabilityByDeadline { get; }

    public double HumanNotificationThreshold { get; }

    public decimal? EstimatedAdditionalCostUsd { get; }

    public IReadOnlyList<HumanRecoveryOption> Options { get; }
}

public sealed record ReconcileExamInput
{
    public ReconcileExamInput(
        ReconcileExamState state,
        IEnumerable<VmObservation>? observations = null,
        bool observationComplete = true,
        IEnumerable<PoolCapacityAnswer>? k1Answers = null,
        IEnumerable<RegionOutageSignal>? regionOutages = null,
        ReconcileRiskSignal? risk = null,
        DateTimeOffset? rolloutStartedAtUtc = null,
        IEnumerable<ReconcilePoolDecision>? poolDecisions = null,
        IEnumerable<string>? unobservedVmNames = null)
    {
        ArgumentNullException.ThrowIfNull(state);
        if (rolloutStartedAtUtc is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException(
                "The rollout start must be in UTC.",
                nameof(rolloutStartedAtUtc));
        }

        State = state;
        Observations = RecordLists.Copy(
            (observations ?? [])
                .Select(observation =>
                    observation ?? throw new ArgumentException(
                        "Observations cannot contain null.",
                        nameof(observations)))
                .OrderBy(observation => observation.VmName, StringComparer.Ordinal));
        if (Observations
            .GroupBy(observation => observation.VmName, StringComparer.Ordinal)
            .Any(group => group.Count() > 1))
        {
            throw new ArgumentException(
                "VM observation names must be unique.",
                nameof(observations));
        }

        ObservationComplete = observationComplete;
        K1Answers = RecordLists.Copy(
            (k1Answers ?? [])
                .OrderBy(answer => answer.Key.StableId, StringComparer.Ordinal));
        RegionOutages = RecordLists.Copy(
            (regionOutages ?? [])
                .OrderBy(outage => outage.Region, StringComparer.Ordinal));
        PoolDecisions = RecordLists.Copy(
            (poolDecisions ?? [])
                .OrderBy(
                    decision => decision.Pool.StableId,
                    StringComparer.Ordinal));
        if (PoolDecisions
            .GroupBy(decision => decision.Pool.StableId, StringComparer.Ordinal)
            .Any(group => group.Count() > 1))
        {
            throw new ArgumentException(
                "A pool can have only one K6 decision per tick.",
                nameof(poolDecisions));
        }
        Risk = risk;
        RolloutStartedAtUtc = rolloutStartedAtUtc;
        UnobservedVmNames = RecordLists.Copy(
            (unobservedVmNames ?? [])
                .Select(name =>
                {
                    ArgumentException.ThrowIfNullOrWhiteSpace(
                        name,
                        nameof(unobservedVmNames));
                    return name.Trim();
                })
                .Distinct(StringComparer.Ordinal)
                .Order(StringComparer.Ordinal));
    }

    public ReconcileExamState State { get; }

    public IReadOnlyList<VmObservation> Observations { get; }

    public bool ObservationComplete { get; }

    public IReadOnlyList<PoolCapacityAnswer> K1Answers { get; }

    public IReadOnlyList<RegionOutageSignal> RegionOutages { get; }

    public IReadOnlyList<ReconcilePoolDecision> PoolDecisions { get; }

    public ReconcileRiskSignal? Risk { get; }

    public DateTimeOffset? RolloutStartedAtUtc { get; }

    public IReadOnlyList<string> UnobservedVmNames { get; }

    /// <summary>What was read for the current host step of the seats that are due, by seat number.</summary>
    public IReadOnlyDictionary<int, HostEvidence> HostEvidenceBySeat
    { get; init; } = new Dictionary<int, HostEvidence>();

    internal IReadOnlyList<int> ProcessOnlySeatNumbers
    { get; init; } = Array.Empty<int>();
}

public sealed record ActionTimingParameters
{
    public ActionTimingParameters(
        double localActionSeconds = 0.01,
        double observeSeconds = 1,
        double createSeconds = 2,
        double deleteSeconds = 2,
        double identityDeleteSeconds = 0.25,
        double refreshK1Seconds = 1,
        double humanNotificationSeconds = 0.01)
    {
        Validate(localActionSeconds, nameof(localActionSeconds));
        Validate(observeSeconds, nameof(observeSeconds));
        Validate(createSeconds, nameof(createSeconds));
        Validate(deleteSeconds, nameof(deleteSeconds));
        Validate(identityDeleteSeconds, nameof(identityDeleteSeconds));
        Validate(refreshK1Seconds, nameof(refreshK1Seconds));
        Validate(humanNotificationSeconds, nameof(humanNotificationSeconds));
        LocalActionSeconds = localActionSeconds;
        ObserveSeconds = observeSeconds;
        CreateSeconds = createSeconds;
        DeleteSeconds = deleteSeconds;
        IdentityDeleteSeconds = identityDeleteSeconds;
        RefreshK1Seconds = refreshK1Seconds;
        HumanNotificationSeconds = humanNotificationSeconds;
    }

    public double LocalActionSeconds { get; }

    public double ObserveSeconds { get; }

    public double CreateSeconds { get; }

    public double DeleteSeconds { get; }

    public double IdentityDeleteSeconds { get; }

    public double RefreshK1Seconds { get; }

    public double HumanNotificationSeconds { get; }

    public static ActionTimingParameters Default { get; } = new();

    internal TimeSpan For(ReconcileActionKind kind) =>
        TimeSpan.FromSeconds(
            kind switch
            {
                ReconcileActionKind.Observe => ObserveSeconds,
                ReconcileActionKind.Create
                    or ReconcileActionKind.HostCall => CreateSeconds,
                ReconcileActionKind.DeleteCleanup => DeleteSeconds,
                ReconcileActionKind.DeleteIdentityCleanup =>
                    IdentityDeleteSeconds,
                ReconcileActionKind.RefreshK1 => RefreshK1Seconds,
                ReconcileActionKind.NotifyHuman
                    or ReconcileActionKind.RequestOperatorDecision =>
                    HumanNotificationSeconds,
                _ => LocalActionSeconds,
            });

    internal static TimeSpan DefaultFor(
        ReconcileActionKind kind) =>
        Default.For(kind);

    private static void Validate(double value, string parameterName)
    {
        if (!double.IsFinite(value) || value < 0)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}

public sealed record ReconcileParameters
{
    public ReconcileParameters(
        bool avdEnabled = true,
        int maxActionsPerTick = 32,
        long createTimeoutSeconds = 1_200,
        long registerTimeoutSeconds = 900,
        long probeTimeoutSeconds = 600,
        long degradedWindowSeconds = 120,
        int maxRetries = 3,
        BackoffParameters? backoff = null,
        long jitterSeed = 0,
        bool mixingAllowed = false,
        GovernorParameters? governor = null,
        double tickBudgetSeconds = 25,
        ActionTimingParameters? actionTiming = null,
        long cleanupRetrySeconds = 60,
        decimal rolloutAttemptFactor = 1.25m,
        bool requireFreshK1 = true,
        bool operatorApprovedBeyondRolloutLimit = false,
        long readinessEvidenceMaxAgeSeconds = 60,
        long hostReplacementSeconds = 1_800)
    {
        if (maxActionsPerTick < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxActionsPerTick));
        }

        ValidatePositive(createTimeoutSeconds, nameof(createTimeoutSeconds));
        ValidatePositive(registerTimeoutSeconds, nameof(registerTimeoutSeconds));
        ValidatePositive(probeTimeoutSeconds, nameof(probeTimeoutSeconds));
        ValidatePositive(degradedWindowSeconds, nameof(degradedWindowSeconds));
        ValidatePositive(cleanupRetrySeconds, nameof(cleanupRetrySeconds));
        ValidatePositive(
            readinessEvidenceMaxAgeSeconds,
            nameof(readinessEvidenceMaxAgeSeconds));
        ValidatePositive(
            hostReplacementSeconds,
            nameof(hostReplacementSeconds));
        if (maxRetries < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxRetries));
        }

        if (!double.IsFinite(tickBudgetSeconds) || tickBudgetSeconds < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(tickBudgetSeconds));
        }

        if (rolloutAttemptFactor < 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(rolloutAttemptFactor));
        }

        AvdEnabled = avdEnabled;
        MaxActionsPerTick = maxActionsPerTick;
        CreateTimeout = TimeSpan.FromSeconds(createTimeoutSeconds);
        RegisterTimeout = TimeSpan.FromSeconds(registerTimeoutSeconds);
        ProbeTimeout = TimeSpan.FromSeconds(probeTimeoutSeconds);
        DegradedWindow = TimeSpan.FromSeconds(degradedWindowSeconds);
        MaxRetries = maxRetries;
        Backoff = backoff ?? BackoffParameters.Default;
        JitterSeed = jitterSeed;
        MixingAllowed = mixingAllowed;
        Governor = governor ?? GovernorParameters.Default;
        TickBudget = TimeSpan.FromSeconds(tickBudgetSeconds);
        ActionTiming = actionTiming ?? ActionTimingParameters.Default;
        CleanupRetry = TimeSpan.FromSeconds(cleanupRetrySeconds);
        RolloutAttemptFactor = rolloutAttemptFactor;
        RequireFreshK1 = requireFreshK1;
        OperatorApprovedBeyondRolloutLimit =
            operatorApprovedBeyondRolloutLimit;
        ReadinessEvidenceMaxAge = TimeSpan.FromSeconds(
            readinessEvidenceMaxAgeSeconds);
        HostReplacementTime = TimeSpan.FromSeconds(hostReplacementSeconds);
    }

    public bool AvdEnabled { get; }

    /// <summary>
    /// The identity gateway deletes nothing: a seat finishes after its VM is
    /// gone and its Entra device, if any, is left for a person.
    /// </summary>
    public bool EntraDevicesRemovedByPerson { get; init; }

    /// <summary>
    /// A Degraded host whose evidence returns goes back to Ready. Without it a
    /// Degraded host is replaced once the degraded window has passed.
    /// </summary>
    public bool RecoverDegradedHosts { get; init; } = true;

    /// <summary>
    /// A Degraded host AVD reports user sessions on is not removed: a person is
    /// asked to sign the users out. Without it sessions do not count.
    /// </summary>
    public bool KeepHostsWithSessions { get; init; } = true;

    /// <summary>
    /// A host AVD reports ready stays Ready while its VM exists, even if a VM
    /// operation failed or still runs. Without it such a VM counts against it.
    /// </summary>
    public bool KeepAvailableHosts { get; init; } = true;

    /// <summary>
    /// A failure Azure gives no known reason for is replaced through the ladder
    /// and reported to a person. Without it such a seat waits for a person.
    /// </summary>
    public bool ReplaceUnknownFailures { get; init; } = true;

    /// <summary>
    /// Set to have running VMs go through the host steps (guest scripts,
    /// restart, AVD registration and probe) before they are Ready.
    /// </summary>
    public HostStepSettings? HostSteps { get; init; }

    /// <summary>
    /// When hosts of one exam fail in the guest for the same reason, stop
    /// creating new attempts and ask a person (engine design 3.4).
    /// </summary>
    public WaveStopSettings WaveStop { get; init; } = new();

    public int MaxActionsPerTick { get; }

    public TimeSpan CreateTimeout { get; }

    public TimeSpan RegisterTimeout { get; }

    public TimeSpan ProbeTimeout { get; }

    public TimeSpan DegradedWindow { get; }

    public int MaxRetries { get; }

    public BackoffParameters Backoff { get; }

    public long JitterSeed { get; }

    public bool MixingAllowed { get; }

    public GovernorParameters Governor { get; }

    public TimeSpan TickBudget { get; }

    public ActionTimingParameters ActionTiming { get; }

    public TimeSpan CleanupRetry { get; }

    public decimal RolloutAttemptFactor { get; }

    public bool RequireFreshK1 { get; }

    public bool OperatorApprovedBeyondRolloutLimit { get; }

    public TimeSpan ReadinessEvidenceMaxAge { get; }

    /// <summary>
    /// The time a replacement host needs from VM create to Ready (engine
    /// design 3.3). With less time left, a guest failure without a reserve
    /// gets no new attempt.
    /// </summary>
    public TimeSpan HostReplacementTime { get; }

    public static ReconcileParameters Default { get; } = new();

    private static void ValidatePositive(
        long value,
        string parameterName)
    {
        if (value <= 0)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}

public sealed record ReconcileInput
{
    public ReconcileInput(
        IEnumerable<ReconcileExamInput> exams,
        GovernorSnapshot governorState,
        DateTimeOffset nowUtc,
        ReconcileParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(exams);
        ArgumentNullException.ThrowIfNull(governorState);
        if (nowUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The reconciliation time must be in UTC.",
                nameof(nowUtc));
        }

        Exams = RecordLists.Copy(
            exams.Select(exam =>
                exam ?? throw new ArgumentException(
                    "Exams cannot contain null.",
                    nameof(exams)))
                .OrderBy(exam =>
                    exam.State.Plan.Specification.DeadlineUtc)
                .ThenBy(
                    exam => exam.State.ExamId,
                    StringComparer.Ordinal));
        if (Exams.Select(exam => exam.State.ExamId)
            .Distinct(StringComparer.Ordinal)
            .Count() != Exams.Count)
        {
            throw new ArgumentException(
                "Exam inputs must be unique.",
                nameof(exams));
        }

        GovernorState = governorState;
        NowUtc = nowUtc;
        Parameters = parameters ?? ReconcileParameters.Default;
    }

    public IReadOnlyList<ReconcileExamInput> Exams { get; }

    public GovernorSnapshot GovernorState { get; }

    public DateTimeOffset NowUtc { get; }

    public ReconcileParameters Parameters { get; }
}

public sealed record ReconcileResult
{
    public ReconcileResult(
        IEnumerable<ReconcileAction> actions,
        IEnumerable<Seat> seats,
        IEnumerable<ReconcileEvent> events,
        GovernorSnapshot governorState,
        IEnumerable<ReconcileExamState>? exams = null,
        TimeSpan? usedTickDuration = null,
        TimeSpan? tickBudget = null)
    {
        ArgumentNullException.ThrowIfNull(actions);
        ArgumentNullException.ThrowIfNull(seats);
        ArgumentNullException.ThrowIfNull(events);
        ArgumentNullException.ThrowIfNull(governorState);
        if (usedTickDuration < TimeSpan.Zero
            || tickBudget < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(
                nameof(usedTickDuration));
        }

        Actions = RecordLists.Copy(actions);
        Seats = RecordLists.Copy(seats);
        Events = RecordLists.Copy(events);
        GovernorState = governorState;
        Exams = RecordLists.Copy(exams);
        UsedTickDuration = usedTickDuration ?? TimeSpan.Zero;
        TickBudget = tickBudget ?? TimeSpan.Zero;
    }

    public IReadOnlyList<ReconcileAction> Actions { get; }

    public IReadOnlyList<Seat> Seats { get; }

    public IReadOnlyList<ReconcileEvent> Events { get; }

    public GovernorSnapshot GovernorState { get; }

    public IReadOnlyList<ReconcileExamState> Exams { get; }

    public TimeSpan UsedTickDuration { get; }

    public TimeSpan TickBudget { get; }
}

public static class Reconciler
{
    public static ReconcileResult Decide(ReconcileInput input)
    {
        ArgumentNullException.ThrowIfNull(input);
        var context = new WorkingReconcile(
            input.GovernorState,
            input.Parameters);
        foreach (var examInput in input.Exams)
        {
            ProcessExam(examInput, input.NowUtc, context);
            if (context.IsFull)
            {
                break;
            }
        }

        var processed = context.UpdatedExams
            .Select(exam => exam.ExamId)
            .ToHashSet(StringComparer.Ordinal);
        context.UpdatedExams.AddRange(
            input.Exams
                .Where(exam => !processed.Contains(exam.State.ExamId))
                .Select(exam => exam.State));
        context.UpdatedExams.Sort(
            (left, right) => StringComparer.Ordinal.Compare(
                left.ExamId,
                right.ExamId));
        return new ReconcileResult(
            context.Actions,
            context.UpdatedExams
                .SelectMany(exam => exam.Seats)
                .OrderBy(seat => seat.ExamId, StringComparer.Ordinal)
                .ThenBy(seat => seat.SeatNumber),
            context.Events,
            context.GovernorState,
            context.UpdatedExams,
            context.UsedDuration,
            input.Parameters.TickBudget);
    }

    public static ReconcileResult Decide(
        ReconcileExamState state,
        IEnumerable<VmObservation>? observations,
        GovernorSnapshot governorState,
        DateTimeOffset nowUtc,
        ReconcileParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(state);
        ArgumentNullException.ThrowIfNull(governorState);
        return Decide(new ReconcileInput(
            [new ReconcileExamInput(state, observations)],
            governorState,
            nowUtc,
            parameters));
    }

    private static void ProcessExam(
        ReconcileExamInput input,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var state = input.State;
        var processOnly = input.ProcessOnlySeatNumbers
            .ToHashSet();
        var seats = state.Seats.Count == 0
            ? ReconcileExamState.FromPlan(state.Plan).Seats.ToList()
            : state.Seats.ToList();
        var blocked = state.BlockedPools.ToHashSet();
        var batchReleases = state.BatchReleases.ToList();
        var observations = input.Observations.ToDictionary(
            observation => observation.VmName,
            StringComparer.Ordinal);
        var pools = ResolvePoolCatalog(input, nowUtc);
        BlockFailedPools(
            seats,
            observations,
            pools,
            blocked);
        foreach (var decision in input.PoolDecisions)
        {
            if (decision.Blocked)
            {
                blocked.Add(decision.Pool);
            }
            else
            {
                blocked.Remove(decision.Pool);
            }

            context.Events.Add(new ReconcileEvent(
                nowUtc,
                state.ExamId,
                null,
                null,
                ReconcileActionKind.ReplanBatch,
                null,
                null,
                null,
                decision.RuleOrParameter));
        }

        foreach (var outage in input.RegionOutages)
        {
            foreach (var pool in pools.Where(answer =>
                answer.Key.Region == outage.Region))
            {
                if (outage.Active)
                {
                    blocked.Add(pool.Key);
                }
                else
                {
                    blocked.Remove(pool.Key);
                }
            }
        }

        // A wave stop follows from the seats alone, so it is reported even when observations are incomplete.
        if (processOnly.Count == 0)
        {
            foreach (var stop in context.WaveStopsFor(state, seats))
            {
                var notification = WaveStopNotification(state, stop, nowUtc);
                AddAction(
                    new ReconcileAction(
                        ReconcileActionKind.NotifyHuman,
                        state.ExamId,
                        null,
                        stop.Pool,
                        null,
                        null,
                        null,
                        notification.ReasonCode,
                        humanNotification: notification),
                    nowUtc,
                    context);
            }
        }

        if (!input.ObservationComplete)
        {
            EmitObserveActions(
                state,
                pools,
                nowUtc,
                context);
            EscalatePastDeadlinePlannedSeats(
                input,
                seats,
                nowUtc,
                context);
            foreach (var seatNumber in seats
                .OrderBy(item => item.SeatNumber)
                .Select(item => item.SeatNumber)
                .ToArray())
            {
                if (context.IsFull || !context.CanAddLocal)
                {
                    break;
                }

                ProcessSeat(
                    input,
                    seats.Single(
                        item => item.SeatNumber == seatNumber),
                    seats,
                    pools,
                    observations,
                    blocked,
                    batchReleases,
                    nowUtc,
                    context);
            }

            AddUpdatedExam(
                context,
                state,
                seats,
                blocked,
                batchReleases);
            return;
        }

        if (processOnly.Count == 0
            && input.Risk is not null
            && input.Risk.SuccessProbabilityByDeadline
                < input.Risk.HumanNotificationThreshold)
        {
            var notification = BuildHumanNotification(
                state,
                input.Risk,
                "FR-K6-05 / live probability below threshold",
                nowUtc);
            AddAction(
                new ReconcileAction(
                    ReconcileActionKind.NotifyHuman,
                    state.ExamId,
                    null,
                    null,
                    null,
                    null,
                    null,
                    notification.ReasonCode,
                    humanNotification: notification),
                nowUtc,
                context);
        }

        if (context.IsFull)
        {
            AddUpdatedExam(
                context,
                state,
                seats,
                blocked,
                batchReleases);
            return;
        }

        if (processOnly.Count == 0)
        {
            ShiftOutOfFailedRegions(
                state,
                seats,
                pools,
                blocked,
                input.RegionOutages
                    .Where(outage => outage.Active)
                    .Select(outage => outage.Region)
                    .ToHashSet(StringComparer.Ordinal),
                batchReleases,
                nowUtc,
                context);
            EscalatePastDeadlinePlannedSeats(
                input,
                seats,
                nowUtc,
                context);
            ResolveBlockedPlannedSeats(
                input,
                seats,
                pools,
                blocked,
                batchReleases,
                nowUtc,
                context);
            ReleaseEligibleBatches(
                input,
                seats,
                pools,
                blocked,
                batchReleases,
                nowUtc,
                context);
        }

        foreach (var seatNumber in seats
            .Where(item =>
                processOnly.Count == 0
                || processOnly.Contains(item.SeatNumber))
            .OrderBy(item => item.SeatNumber)
            .Select(item => item.SeatNumber)
            .ToArray())
        {
            if (context.IsFull)
            {
                break;
            }

            if (!context.CanAddLocal)
            {
                break;
            }

            var seat = seats.Single(
                item => item.SeatNumber == seatNumber);
            ProcessSeat(
                input,
                seat,
                seats,
                pools,
                observations,
                blocked,
                batchReleases,
                nowUtc,
                context);
        }

        AddUpdatedExam(
            context,
            state,
            seats,
            blocked,
            batchReleases);
    }

    private static void EmitObserveActions(
        ReconcileExamState state,
        IReadOnlyList<PoolCapacityAnswer> pools,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        foreach (var subscription in pools
            .OrderBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .GroupBy(pool => pool.Key.SubscriptionId, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            if (context.IsFull)
            {
                break;
            }

            var pool = subscription.First().Key;
            var action = Action(
                ReconcileActionKind.Observe,
                state.ExamId,
                pool: pool,
                governorCalls:
                [
                    new(GovernorCallKind.ArmRead, 1),
                    new(GovernorCallKind.ComputeHighCostGet, 1),
                ],
                rule: "§5.3 step 4b / list VM observations",
                context: context);
            TryExternal(
                action,
                pool,
                nowUtc,
                context);
        }
    }

    private static void ShiftOutOfFailedRegions(
        ReconcileExamState state,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        IReadOnlySet<string> outageRegions,
        List<ReconcileBatchRelease> batchReleases,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var regions = outageRegions;
        if (regions.Count == 0)
        {
            return;
        }

        foreach (var seat in seats
            .Where(seat => seat.State == SeatState.Planned
                && regions.Contains(seat.Pool.Region))
            .OrderBy(seat => seat.SeatNumber)
            .ToArray())
        {
            if (context.IsFull)
            {
                break;
            }

            if (!context.CanAddLocal)
            {
                break;
            }

            if (HeldByWaveStop(state, seat, seats, context))
            {
                continue;
            }

            var target = EligiblePools(
                pools,
                state,
                seat,
                WithoutStoppedPools(blocked, context.WaveStopsFor(state, seats)),
                nowUtc,
                context.Parameters)
                .FirstOrDefault(pool =>
                    pool.Key.Region != seat.Pool.Region);
            if (target is null)
            {
                var notification = Human(
                    "FR-K6-06/05 / no permitted region fallback",
                    state.Plan.Specification.DeadlineUtc - nowUtc,
                    null,
                    [
                        new("accept-shortage", "Accept fewer ready places", null),
                        new("extend-deadline", "Request a deadline change", null),
                        new("add-entitlement", "Add an eligible region", null),
                    ]);
                AddAction(
                    new ReconcileAction(
                        ReconcileActionKind.NotifyHuman,
                        state.ExamId,
                        seat.SeatNumber,
                        seat.Pool,
                        seat.Resources,
                        seat.Version,
                        null,
                        notification.ReasonCode,
                        humanNotification: notification),
                    nowUtc,
                    context);
                continue;
            }

            var shifted = SeatStateMachine.RelocatePlanned(
                seat,
                target.Key,
                nowUtc);
            ReplaceSeat(seats, shifted);
            var action = Action(
                ReconcileActionKind.ShiftRegion,
                state.ExamId,
                shifted.SeatNumber,
                target.Key,
                shifted.Resources,
                shifted.Version,
                rule: "FR-K6-06 / move unreleased work to another permitted region",
                context: context);
            AddAction(action, nowUtc, context, shifted.State, shifted.CurrentFailure);
        }
    }

    private static void EscalatePastDeadlinePlannedSeats(
        ReconcileExamInput input,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var specification = input.State.Plan.Specification;
        if (nowUtc < specification.DeadlineUtc)
        {
            return;
        }

        var notification = Human(
            "FR-K6-05 / deadline reached before planned work was started",
            specification.DeadlineUtc - nowUtc,
            input.Risk?.SuccessProbabilityByDeadline,
            [
                new("extend-deadline", "Extend or reschedule the examination", null),
                new("accept-shortage", "Accept fewer ready places", null),
                new("add-capacity", "Add an eligible pool and rerun", null),
            ]);
        var classification = FailureClassifier.Classify(
            "OperationTimeout",
            408,
            "The examination deadline was reached before this seat was started.");
        foreach (var original in seats
            .Where(seat =>
                seat.Role == SeatRole.Exam
                && seat.State == SeatState.Planned)
            .OrderBy(seat => seat.SeatNumber)
            .ToArray())
        {
            if (context.IsFull || !context.CanAddLocal)
            {
                break;
            }

            var creating = SeatStateMachine.Transition(
                original,
                SeatState.Creating,
                nowUtc);
            var failed = SeatStateMachine.Transition(
                creating,
                SeatState.Failed,
                nowUtc,
                FailureReason.OperationTimeout,
                failureClassification: classification);
            var abandoned = SeatStateMachine.Transition(
                failed,
                SeatState.Abandoned,
                nowUtc,
                FailureReason.OperationTimeout,
                ladderStep: 8,
                failureClassification: classification);
            ReplaceSeat(seats, abandoned);
            AddAction(
                Action(
                    ReconcileActionKind.NotifyHuman,
                    input.State.ExamId,
                    abandoned.SeatNumber,
                    abandoned.Pool,
                    abandoned.Resources,
                    abandoned.Version,
                    ladderStep: 8,
                    rule: notification.ReasonCode,
                    context: context,
                    humanNotification: notification),
                nowUtc,
                context,
                abandoned.State,
                classification);
        }
    }

    private static void ResolveBlockedPlannedSeats(
        ReconcileExamInput input,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        List<ReconcileBatchRelease> batchReleases,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        foreach (var original in seats
            .Where(seat =>
                seat.Role == SeatRole.Exam
                && seat.State == SeatState.Planned)
            .OrderBy(seat => seat.SeatNumber)
            .ToArray())
        {
            if (context.IsFull || !context.CanAddLocal)
            {
                break;
            }

            if (HeldByWaveStop(input.State, original, seats, context))
            {
                continue;
            }

            var answer = pools.FirstOrDefault(
                pool => pool.Key == original.Pool);
            FailureClassification? failure = null;
            if (blocked.Contains(original.Pool))
            {
                var regionOutage = input.RegionOutages.Any(outage =>
                    outage.Active
                    && outage.Region.Equals(
                        original.Pool.Region,
                        StringComparison.Ordinal));
                failure = FailureClassifier.Classify(
                    regionOutage ? "AllocationFailed"
                        : "RequestDisallowedByPolicy",
                    regionOutage ? 503 : 403,
                    regionOutage
                        ? $"Region '{original.Pool.Region}' is blocked before release."
                        : "Pool is blocked before release.");
            }
            else if (answer is null)
            {
                failure = FailureClassifier.Classify(
                    "RequestDisallowedByPolicy",
                    403,
                    "No current K1 answer permits the planned pool.");
            }
            else
            {
                IsPoolUsableForRelease(
                    answer,
                    input,
                    nowUtc,
                    context.Parameters,
                    1,
                    out failure);
            }

            if (failure is null)
            {
                continue;
            }

            if (failure.Reason == FailureReason.OperationTimeout)
            {
                AddAction(
                    Action(
                        ReconcileActionKind.RefreshK1,
                        input.State.ExamId,
                        original.SeatNumber,
                        original.Pool,
                        original.Resources,
                        original.Version,
                        rule: "FR-K1-06 / blocked Planned seat requires fresh K1",
                        context: context),
                    nowUtc,
                    context);
                continue;
            }

            var eligible = EligiblePools(
                    pools,
                    input.State,
                    original,
                    WithoutStoppedPools(
                        blocked,
                        context.WaveStopsFor(input.State, seats)),
                    nowUtc,
                    context.Parameters)
                .Where(pool => pool.Key != original.Pool)
                .ToArray();
            var (target, step) = SelectPlannedFallback(
                original,
                eligible);
            if (target is not null)
            {
                var shifted = SeatStateMachine.RelocatePlanned(
                    original,
                    target.Key,
                    nowUtc);
                ReplaceSeat(seats, shifted);
                AddAction(
                    Action(
                        ReconcileActionKind.Replace,
                        input.State.ExamId,
                        shifted.SeatNumber,
                        shifted.Pool,
                        shifted.Resources,
                        shifted.Version,
                        ladderStep: step,
                        rule: $"FR-K6-01 step {step} / blocked Planned seat relocated before PUT",
                        context: context),
                    nowUtc,
                    context,
                    shifted.State,
                    failure);
                continue;
            }

            var creating = SeatStateMachine.Transition(
                original,
                SeatState.Creating,
                nowUtc);
            var failed = SeatStateMachine.Transition(
                creating,
                SeatState.Failed,
                nowUtc,
                failure.Reason
                    ?? FailureReason.UnknownFailure,
                failureClassification: failure);
            ReplaceSeat(seats, failed);
            if (!AddAction(
                Action(
                    ReconcileActionKind.MarkFailed,
                    input.State.ExamId,
                    failed.SeatNumber,
                    failed.Pool,
                    failed.Resources,
                    failed.Version,
                    rule: failure.RuleOrParameter,
                    context: context),
                nowUtc,
                context,
                failed.State,
                failure))
            {
                return;
            }

            ProcessClassifiedFailure(
                input,
                failed,
                failure,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
        }
    }

    private static (
        PoolCapacityAnswer? Pool,
        int Step) SelectPlannedFallback(
        Seat seat,
        IReadOnlyList<PoolCapacityAnswer> eligible)
    {
        var sameSubscriptionAndRegion = eligible
            .Where(pool =>
                pool.Key.SubscriptionId.Equals(
                    seat.Pool.SubscriptionId,
                    StringComparison.Ordinal)
                && pool.Key.Region.Equals(
                    seat.Pool.Region,
                    StringComparison.Ordinal))
            .OrderBy(pool => pool.PricePerHourUsd)
            .ThenBy(
                pool => pool.Key.StableId,
                StringComparer.Ordinal)
            .ToArray();
        var otherZone = sameSubscriptionAndRegion.FirstOrDefault(pool =>
            pool.Key.VmSize.Equals(
                seat.Pool.VmSize,
                StringComparison.OrdinalIgnoreCase)
            && pool.Key.Zone != seat.Pool.Zone);
        if (otherZone is not null)
        {
            return (otherZone, 2);
        }

        var otherSize = sameSubscriptionAndRegion.FirstOrDefault(pool =>
            !pool.Key.VmSize.Equals(
                seat.Pool.VmSize,
                StringComparison.OrdinalIgnoreCase));
        if (otherSize is not null)
        {
            return (otherSize, 3);
        }

        var otherRegion = eligible.FirstOrDefault(pool =>
            pool.Key.SubscriptionId.Equals(
                seat.Pool.SubscriptionId,
                StringComparison.Ordinal)
            && !pool.Key.Region.Equals(
                seat.Pool.Region,
                StringComparison.Ordinal));
        if (otherRegion is not null)
        {
            return (otherRegion, 4);
        }

        var otherSubscription = eligible.FirstOrDefault(pool =>
            !pool.Key.SubscriptionId.Equals(
                seat.Pool.SubscriptionId,
                StringComparison.Ordinal));
        return otherSubscription is null
            ? (null, 8)
            : (otherSubscription, 5);
    }

    private static void ReleaseEligibleBatches(
        ReconcileExamInput input,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        List<ReconcileBatchRelease> batchReleases,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var released = batchReleases
            .Where(release =>
                release.Disposition
                    == ReconcileBatchDisposition.Released)
            .Select(release => release.BatchSequence)
            .ToHashSet();
        var tranches = input.State.Plan.Batches
            .GroupBy(batch => batch.Tranche)
            .OrderBy(group => group.Key)
            .ToArray();
        // Without host steps a VM is only done once Ready, so every tranche waits for all of them.
        var proving = context.Parameters is { AvdEnabled: true, HostSteps: { } hostSteps } ? hostSteps : null;
        var provingTranches = proving?.ProvingTranches ?? int.MaxValue;
        var provingReadyFraction = proving?.ProvingReadyFraction ?? 1;
        foreach (var tranche in tranches)
        {
            if (context.IsFull)
            {
                break;
            }

            if (tranche.All(batch =>
                released.Contains(batch.Sequence)
                || batchReleases.Any(release =>
                    release.BatchSequence == batch.Sequence
                    && release.Disposition
                        == ReconcileBatchDisposition.Skipped)
                    && !ShouldReevaluateSkippedBatch(
                        input,
                        batch,
                        seats,
                        pools,
                        blocked,
                        nowUtc,
                        context.Parameters)))
            {
                foreach (var skipped in tranche
                    .Where(batch => batchReleases.Any(release =>
                        release.BatchSequence == batch.Sequence
                        && release.Disposition
                            == ReconcileBatchDisposition.Skipped))
                    .OrderBy(batch => batch.Sequence))
                {
                    if (context.IsFull)
                    {
                        break;
                    }

                    AddSkippedBatchNotification(
                        input,
                        skipped,
                        nowUtc,
                        context);
                }

                continue;
            }

            var previousTranche = tranches
                .TakeWhile(item => item.Key < tranche.Key)
                .LastOrDefault();
            if (previousTranche is not null)
            {
                var previousSequences = previousTranche
                    .Select(batch => batch.Sequence)
                    .ToHashSet();
                if (previousSequences.Any(
                    sequence => !batchReleases.Any(release =>
                        release.BatchSequence == sequence))
                    || !PreviousTrancheEvaluated(
                        input.State.Plan,
                        seats,
                        previousSequences,
                        batchReleases,
                        readyFraction: tranches.Count(item => item.Key < tranche.Key) <= provingTranches
                            ? provingReadyFraction
                            : null))
                {
                    break;
                }
            }

            if (!BatchIsDue(
                tranche,
                previousTranche,
                batchReleases,
                input.RolloutStartedAtUtc,
                nowUtc))
            {
                break;
            }

            foreach (var planBatch in tranche
                .OrderBy(batch => batch.Sequence))
            {
                var existingSkip = batchReleases
                    .FirstOrDefault(release =>
                        release.BatchSequence == planBatch.Sequence
                        && release.Disposition
                            == ReconcileBatchDisposition.Skipped);
                if (released.Contains(planBatch.Sequence)
                    || existingSkip is not null
                        && !ShouldReevaluateSkippedBatch(
                            input,
                            planBatch,
                            seats,
                            pools,
                            blocked,
                            nowUtc,
                            context.Parameters)
                    || context.IsFull)
                {
                    if (existingSkip is not null
                        && !context.IsFull)
                    {
                        AddSkippedBatchNotification(
                            input,
                            planBatch,
                            nowUtc,
                            context);
                    }

                    continue;
                }

                var targetGroups = seats
                    .Where(seat =>
                        seat.BatchSequence == planBatch.Sequence)
                    .GroupBy(seat => seat.Pool)
                    .OrderBy(group =>
                        group.Key.StableId,
                        StringComparer.Ordinal)
                    .ToArray();
                if (targetGroups.Length == 0)
                {
                    targetGroups =
                    [
                        new StaticGroup<PoolKey, Seat>(
                            planBatch.Pool,
                            Array.Empty<Seat>()),
                    ];
                }

                var releases = new List<(
                    PoolCapacityAnswer Answer,
                    ReconcileAction Action)>();
                var allTargetsEligible = true;
                foreach (var target in targetGroups)
                {
                    var count = target.Any()
                        ? target.LongCount()
                        : planBatch.AttemptVms;
                    var answer = pools.FirstOrDefault(pool =>
                        pool.Key == target.Key);
                    if (answer is null
                        || blocked.Contains(target.Key))
                    {
                        allTargetsEligible = false;
                        if (AddAction(
                            Action(
                                ReconcileActionKind.ReplanBatch,
                                input.State.ExamId,
                                pool: target.Key,
                                batchSequence: planBatch.Sequence,
                                rule: "FR-K2-03 / pool batch explicitly excluded",
                                context: context,
                                humanNotification:
                                    SkippedBatchNotification(
                                        input,
                                        nowUtc)),
                            nowUtc,
                            context))
                        {
                            released.Add(planBatch.Sequence);
                            SetBatchRelease(
                                batchReleases,
                                new ReconcileBatchRelease(
                                    planBatch.Sequence,
                                    SameTrancheReleaseAnchor(
                                        input,
                                        tranche,
                                        batchReleases,
                                        input.RolloutStartedAtUtc,
                                        nowUtc),
                                    Disposition:
                                        ReconcileBatchDisposition.Skipped));
                        }

                        continue;
                    }

                    if (target.Any(seat =>
                        seat.EquivalenceClass is not null
                        && !seat.EquivalenceClass.Equals(
                            answer.EquivalenceClass,
                            StringComparison.OrdinalIgnoreCase)))
                    {
                        allTargetsEligible = false;
                        blocked.Add(target.Key);
                        AddAction(
                            Action(
                                ReconcileActionKind.ReplanBatch,
                                input.State.ExamId,
                                pool: target.Key,
                                batchSequence: planBatch.Sequence,
                                rule: "FR-K6-02 / pool equivalence class no longer matches the seat",
                                context: context),
                            nowUtc,
                            context);
                        continue;
                    }

                    if (!IsPoolUsableForRelease(
                        answer,
                        input,
                        nowUtc,
                        context.Parameters,
                        count,
                        out var poolFailure))
                    {
                        allTargetsEligible = false;
                        if (poolFailure?.Reason == FailureReason.OperationTimeout)
                        {
                            var refresh = Action(
                                ReconcileActionKind.RefreshK1,
                                input.State.ExamId,
                                pool: target.Key,
                                rule: "FR-K1-06 / stale or incomplete K1 answer; no tranche release",
                                context: context);
                            AddAction(refresh, nowUtc, context);
                        }
                        else
                        {
                            blocked.Add(target.Key);
                            if (AddAction(
                                Action(
                                    ReconcileActionKind.ReplanBatch,
                                    input.State.ExamId,
                                    pool: target.Key,
                                    batchSequence: planBatch.Sequence,
                                    rule: $"FR-K1-04 / {poolFailure?.RuleOrParameter ?? "pool is not eligible"}",
                                    context: context,
                                    humanNotification:
                                        SkippedBatchNotification(
                                            input,
                                            nowUtc)),
                                nowUtc,
                                context))
                            {
                                released.Add(planBatch.Sequence);
                                SetBatchRelease(
                                    batchReleases,
                                    new ReconcileBatchRelease(
                                        planBatch.Sequence,
                                        SameTrancheReleaseAnchor(
                                            input,
                                            tranche,
                                            batchReleases,
                                            input.RolloutStartedAtUtc,
                                            nowUtc),
                                        answer.AssessedAtUtc,
                                        ReconcileBatchDisposition.Skipped));
                            }
                        }

                        continue;
                    }

                    if (context.Parameters.RequireFreshK1
                        && !answer.IsFreshAt(nowUtc))
                    {
                        var refresh = Action(
                            ReconcileActionKind.RefreshK1,
                            input.State.ExamId,
                            pool: target.Key,
                            rule: "FR-K1-06 / stale K1 answer; no tranche release",
                            context: context);
                        AddAction(refresh, nowUtc, context);
                        allTargetsEligible = false;
                        continue;
                    }

                    var action = Action(
                        ReconcileActionKind.ReleaseBatch,
                        input.State.ExamId,
                        pool: target.Key,
                        batchSequence: planBatch.Sequence,
                        batchVmCount: count,
                        rule: "FR-K2-03 / previous tranche evaluated and K1 fresh",
                        context: context);
                    releases.Add((answer, action));
                }

                if (!allTargetsEligible
                    || !context.CanAddAll(
                        releases.Select(item => item.Action)))
                {
                    continue;
                }

                foreach (var release in releases)
                {
                    AddAction(release.Action, nowUtc, context);
                }

                if (releases.Count > 0)
                {
                    released.Add(planBatch.Sequence);
                    SetBatchRelease(
                        batchReleases,
                        new ReconcileBatchRelease(
                            planBatch.Sequence,
                            nowUtc,
                            releases.Min(item =>
                                item.Answer.AssessedAtUtc)));
                }
            }

            break;
        }
    }

    private static void AddSkippedBatchNotification(
        ReconcileExamInput input,
        PlannedBatch batch,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var notification = SkippedBatchNotification(input, nowUtc);
        AddAction(
            Action(
                ReconcileActionKind.NotifyHuman,
                input.State.ExamId,
                pool: batch.Pool,
                batchSequence: batch.Sequence,
                rule: notification.ReasonCode,
                context: context,
                humanNotification: notification),
            nowUtc,
            context);
    }

    private static HumanNotification SkippedBatchNotification(
        ReconcileExamInput input,
        DateTimeOffset nowUtc) =>
        Human(
            "FR-K6-05 / skipped batch has no currently permitted pool",
            input.State.Plan.Specification.DeadlineUtc - nowUtc,
            input.Risk?.SuccessProbabilityByDeadline,
            [
                new(
                    "restore-capacity",
                    "Restore entitlement, quota, policy or K1 eligibility",
                    null),
                new(
                    "add-pool",
                    "Approve an equivalent pool in an allowed region",
                    null),
                new(
                    "accept-shortage",
                    "Accept fewer ready places",
                    0m),
                new(
                    "extend-deadline",
                    "Move or extend the examination deadline",
                    input.Risk?.EstimatedAdditionalCostUsd),
            ],
            input.Risk?.HumanNotificationThreshold,
            input.Risk?.EstimatedAdditionalCostUsd);

    private static bool ShouldReevaluateSkippedBatch(
        ReconcileExamInput input,
        PlannedBatch batch,
        IReadOnlyList<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        IReadOnlySet<PoolKey> blocked,
        DateTimeOffset nowUtc,
        ReconcileParameters parameters)
    {
        var targets = seats
            .Where(seat => seat.BatchSequence == batch.Sequence)
            .GroupBy(seat => seat.Pool)
            .Select(group => (
                Pool: group.Key,
                Count: group.LongCount()))
            .ToArray();
        if (targets.Length == 0)
        {
            targets =
            [
                (batch.Pool, batch.AttemptVms),
            ];
        }

        foreach (var target in targets)
        {
            if (blocked.Contains(target.Pool))
            {
                return false;
            }

            var answer = pools.FirstOrDefault(
                pool => pool.Key == target.Pool);
            if (answer is null
                || !IsPoolUsableForRelease(
                    answer,
                    input,
                    nowUtc,
                    parameters,
                    target.Count,
                    out _))
            {
                return false;
            }

            var equivalent = seats
                .Where(seat =>
                    seat.BatchSequence == batch.Sequence
                    && seat.Pool == target.Pool)
                .All(seat =>
                    seat.EquivalenceClass is null
                    || seat.EquivalenceClass.Equals(
                        answer.EquivalenceClass,
                        StringComparison.OrdinalIgnoreCase));
            if (!equivalent)
            {
                return false;
            }
        }

        return true;
    }

    private static void ProcessSeat(
        ReconcileExamInput input,
        Seat original,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        IReadOnlyDictionary<string, VmObservation> observations,
        HashSet<PoolKey> blocked,
        List<ReconcileBatchRelease> batchReleases,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        if (original.State is SeatState.Released
            or SeatState.Cancelled)
        {
            return;
        }

        if (!context.CanAddLocal)
        {
            return;
        }

        observations.TryGetValue(
            original.Resources.VmName,
            out var observation);
        // A host users are on is not removed: a person decides. After an
        // incomplete read nobody knows whether they are.
        var keptForUsers = original.State == SeatState.Degraded
            && context.Parameters.KeepHostsWithSessions
            && (!input.ObservationComplete
                || observation is { Sessions: > 0, Exists: true });
        var lateSuccess = original.Host is null
            && !keptForUsers
            && original.State is not SeatState.Ready
                and not SeatState.Abandoned
                and not SeatState.Releasing
                and not SeatState.Released
                and not SeatState.Cancelled
            ? original.CleanupIntents
                .Where(intent => intent.Phase
                    is CleanupPhase.UncertainOutcome
                    or CleanupPhase.VmDeletePending)
                .Where(intent => !DiscardedAsHost(
                    original,
                    intent.Resources.Attempt))
                .OrderBy(intent => intent.Resources.Attempt)
                .Select(intent => (
                    Resources: intent.Resources,
                    Observation:
                        observations.GetValueOrDefault(
                            intent.Resources.VmName)))
                .FirstOrDefault(item =>
                    item.Observation is { IsOperational: true }
                    && !item.Observation.IsTerminalFailure
                    && (
                        context.Parameters.AvdEnabled
                        || item.Observation.HasProbeEvidenceAt(
                            nowUtc,
                            context.Parameters.ReadinessEvidenceMaxAge)))
            : default;
        if (lateSuccess.Resources is not null
            && lateSuccess.Observation is not null)
        {
            var adopted = SeatStateMachine.AdoptPreviousAttempt(
                original,
                lateSuccess.Resources,
                context.Parameters.AvdEnabled
                    ? SeatState.Provisioned
                    : SeatState.Ready,
                nowUtc);
            ReplaceSeat(seats, adopted);
            var action = Action(
                ReconcileActionKind.Adopt,
                input.State.ExamId,
                adopted.SeatNumber,
                adopted.Pool,
                adopted.Resources,
                adopted.Version,
                rule: "FR-K2-06 / explicit adopt of prior late success",
                context: context);
            AddAction(
                action,
                nowUtc,
                context,
                adopted.State,
                null);
            return;
        }

        if (TryProcessCleanup(
            input.State,
            original,
            seats,
            observations,
            nowUtc,
            context))
        {
            return;
        }

        if (original.State == SeatState.Abandoned
            && original.CleanupIntents.All(intent =>
                !intent.Resources.SameResource(
                    original.Resources)))
        {
            var releasing = SeatStateMachine.Transition(
                original,
                SeatState.Releasing,
                nowUtc);
            releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
                releasing,
                nowUtc);
            ReplaceSeat(seats, releasing);
            AddAction(
                Action(
                    ReconcileActionKind.Transition,
                    input.State.ExamId,
                    releasing.SeatNumber,
                    releasing.Pool,
                    releasing.Resources,
                    releasing.Version,
                    rule: "§5.9 / abandoned attempt cleanup intent",
                    context: context),
                nowUtc,
                context,
                releasing.State,
                releasing.CurrentFailure);
            return;
        }

        if (original.State == SeatState.Failed)
        {
            var observationIsCurrent =
                observation?.ObservedAtUtc is null
                || observation.ObservedAtUtc <= nowUtc;
            // A guest failure also marks the VM as failed; the host keeps the guest classification.
            var failure = original.CurrentFailure?.LifecycleClass is null
                && observation is not null
                && observation.IsTerminalFailure
                && !(observation.IsUncodedFailure && original.CurrentFailure is not null)
                && observationIsCurrent
                ? observation.Error is { } error
                    ? FailureClassifier.Classify(error)
                    : FailureClassifier.Classify(
                        observation.ProvisioningState)
                : original.CurrentFailure
                    ?? FailureClassifier.Classify(
                        original.FailureReason?.ToString());
            ProcessClassifiedFailure(
                input,
                original,
                failure,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (context.Parameters is { AvdEnabled: true, HostSteps: { } hostSteps }
            && original.State is SeatState.Provisioned
                or SeatState.Registering
                or SeatState.Probing)
        {
            ProcessHostSteps(
                input,
                original,
                observation,
                hostSteps,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (!input.ObservationComplete)
        {
            return;
        }

        if (observation is { } current
            && current.ObservedAtUtc > nowUtc)
        {
            return;
        }

        if (input.UnobservedVmNames.Contains(
            original.Resources.VmName,
            StringComparer.Ordinal)
            && original.PendingCreateFailure is null)
        {
            return;
        }

        if (original.State == SeatState.Ready)
        {
            if (!HasReadyHostEvidence(observation, nowUtc, context.Parameters))
            {
                var reason = observation is null
                    || !observation.IsOperational
                    || observation.DrainConfirmed != true
                    || context.Parameters.HostSteps is not null
                        ? FailureReason.HealthCheckFailed
                        : FailureReason.ProbeFailed;
                var classification = FailureClassifier.Classify(
                    reason.ToString());
                ProcessReadyLoss(
                    input.State,
                    original,
                    classification,
                    seats,
                    nowUtc,
                    context);
            }

            return;
        }

        var stillReady = original.State == SeatState.Degraded
            && HasReadyHostEvidence(observation, nowUtc, context.Parameters);

        if (original.PendingCreateFailure is { } pendingCreateFailure
            && observation?.IsOperational != true)
        {
            ProcessFailureObservation(
                input,
                original,
                new VmObservation(
                    original.Resources.VmName,
                    error: pendingCreateFailure,
                    observedAtUtc: nowUtc),
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (!keptForUsers && !stillReady && observation?.IsTerminalFailure == true)
        {
            ProcessFailureObservation(
                input,
                original,
                observation,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (original.State == SeatState.Creating
            && original.OperationPhase
                == SeatOperationPhase.CreateSubmitted
            && original.NextActionAt <= nowUtc)
        {
            ProcessTimeout(
                input,
                original,
                FailureClassifier.Classify("OperationTimeout"),
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        // A short loss of evidence (a missed heartbeat, an agent update) does not
        // break a host, so it returns to Ready instead of being replaced.
        if (stillReady && context.Parameters.RecoverDegradedHosts)
        {
            var recovered = SeatStateMachine.Transition(
                original,
                SeatState.Ready,
                nowUtc);
            ReplaceSeat(seats, recovered);
            AddAction(
                Action(
                    ReconcileActionKind.Transition,
                    input.State.ExamId,
                    recovered.SeatNumber,
                    recovered.Pool,
                    recovered.Resources,
                    recovered.Version,
                    rule: "§5.4 Degraded -> Ready / current evidence restored",
                    context: context),
                nowUtc,
                context,
                recovered.State,
                null);
            return;
        }

        if (keptForUsers)
        {
            if (original.NextActionAt <= nowUtc)
            {
                KeepForUsers(input, original, seats, nowUtc, context);
            }

            return;
        }

        if (original.State == SeatState.Degraded
            && original.NextActionAt <= nowUtc)
        {
            ProcessClassifiedFailure(
                input,
                original,
                original.CurrentFailure
                    ?? FailureClassifier.Classify(
                        original.FailureReason?.ToString()),
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (original.State is SeatState.Registering
            && original.NextActionAt <= nowUtc)
        {
            ProcessClassifiedFailure(
                input,
                original,
                FailureClassifier.Classify(
                    "AgentNotRegistered"),
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (original.State is SeatState.Probing
            && original.NextActionAt <= nowUtc)
        {
            ProcessClassifiedFailure(
                input,
                original,
                FailureClassifier.Classify("ProbeFailed"),
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (observation is not null
            && observation.IsOperational)
        {
            ProcessOperationalObservation(
                input.State,
                original,
                observation,
                seats,
                nowUtc,
                context);
            return;
        }

        if (original.State == SeatState.Planned)
        {
            if (!batchReleases.Any(release =>
                release.BatchSequence == original.BatchSequence
                && release.Disposition
                    == ReconcileBatchDisposition.Released)
                || original.NextActionAt > nowUtc)
            {
                return;
            }

            // A wave stop also holds hosts that have not started yet.
            if (HeldByWaveStop(input.State, original, seats, context))
            {
                return;
            }

            if (!TryValidatePoolBeforePut(
                input,
                original,
                pools,
                blocked,
                seats,
                nowUtc,
                context))
            {
                return;
            }

            var claim = SeatStateMachine.Transition(
                original,
                SeatState.Creating,
                nowUtc);
            ReplaceSeat(seats, claim);
            var action = Action(
                ReconcileActionKind.ClaimCreate,
                input.State.ExamId,
                claim.SeatNumber,
                claim.Pool,
                claim.Resources,
                claim.Version,
                rule: "§5.3 / persist BeforeCreate claim before PUT",
                context: context);
            AddAction(
                action,
                nowUtc,
                context,
                claim.State,
                null);
            return;
        }

        if (original.State == SeatState.Creating)
        {
            if (original.OperationPhase
                is SeatOperationPhase.BeforeCreate
                    or SeatOperationPhase.None
                || original.OperationPhase
                    == SeatOperationPhase.RetryScheduled
                    && original.NextActionAt <= nowUtc
                || original.OperationPhase
                    == SeatOperationPhase.CreateSubmitted
                    && original.NextActionAt > nowUtc)
            {
                var isRetry = original.OperationPhase
                    == SeatOperationPhase.RetryScheduled;
                if (!isRetry
                    && original.OperationPhase
                        == SeatOperationPhase.CreateSubmitted)
                {
                    return;
                }

                if (!TryValidatePoolBeforePut(
                    input,
                    original,
                    pools,
                    blocked,
                    seats,
                    nowUtc,
                    context))
                {
                    return;
                }

                ProcessCreatePut(
                    input.State,
                    original,
                    seats,
                    nowUtc,
                    context,
                    isRetry);
                return;
            }

            if (original.OperationPhase
                    is SeatOperationPhase.CreateSubmitted
                && original.NextActionAt <= nowUtc)
            {
                ProcessTimeout(
                    input,
                    original,
                    FailureClassifier.Classify(
                        "OperationTimeout"),
                    seats,
                    pools,
                    blocked,
                    nowUtc,
                    context);
            }

            return;
        }

        if (original.State == SeatState.Releasing
            && original.CleanupIntents.Count == 0)
        {
            return;
        }
    }

    // Engine design 3.6: a host discarded after a guest step or a lost health check
    // stays discarded, also while its VM still runs.
    private static bool DiscardedAsHost(Seat seat, int attempt) =>
        seat.AttemptHistory.Any(record =>
            record.Attempt == attempt
            && (record.Classification?.LifecycleClass is not null
                || record.Reason is FailureReason.JoinFailed
                    or FailureReason.AgentNotRegistered
                    or FailureReason.HealthCheckFailed
                    or FailureReason.ProbeFailed
                    or FailureReason.FirstStartFailed
                    or FailureReason.RestartFailed
                    or FailureReason.EnforcementNotProven));

    // A running VM goes through the host steps on what was read for its current step. The next step is stored
    // before its call is sent, so a tick that stops halfway does not send it twice.
    private static void ProcessHostSteps(
        ReconcileExamInput input,
        Seat original,
        VmObservation? observation,
        HostStepSettings settings,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        // A failed login extension also marks the VM as failed; the extension step reads that itself.
        if (observation is { IsTerminalFailure: true }
            && original.Host?.Step != HostStep.LoginExtension)
        {
            ProcessFailureObservation(
                input,
                original,
                observation,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        if (!input.HostEvidenceBySeat.TryGetValue(original.SeatNumber, out var evidence))
        {
            return;
        }

        if (original.Host is null
            && (observation is not { IsOperational: true }
                || observation.ObservedAtUtc > nowUtc))
        {
            return;
        }

        var decision = HostDecider.Decide(original, evidence, nowUtc, settings);
        var seat = decision.Seat;
        if (decision.Failure is { } failure)
        {
            ReplaceSeat(seats, seat);
            ProcessClassifiedFailure(
                input,
                seat,
                failure,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        var rule = seat.Host is { } progress
            ? $"engine design 3 / host step {progress.Step}"
            : $"engine design 3 / host is {seat.State}";
        if (decision.Call is not { } request)
        {
            if (seat.Version == original.Version)
            {
                return;
            }

            ReplaceSeat(seats, seat);
            AddAction(
                Action(
                    ReconcileActionKind.Transition,
                    input.State.ExamId,
                    seat.SeatNumber,
                    seat.Pool,
                    seat.Resources,
                    seat.Version,
                    rule: rule,
                    context: context),
                nowUtc,
                context,
                seat.State,
                null);
            return;
        }

        var action = Action(
            ReconcileActionKind.HostCall,
            input.State.ExamId,
            seat.SeatNumber,
            seat.Pool,
            seat.Resources,
            seat.Version,
            HostCallCosts(request.Kind),
            $"{rule}: {request.Kind} {request.Number}",
            context: context) with
        {
            HostRequest = request,
        };
        if (!TryExternal(action, seat.Pool, nowUtc, context))
        {
            return;
        }

        ReplaceSeat(seats, seat);
        AddEvent(
            context,
            nowUtc,
            input.State.ExamId,
            seat.SeatNumber,
            seat.Version,
            action.Kind,
            seat.State,
            null,
            seat.LadderStep,
            action.RuleOrParameter);
    }

    // What one call costs, as the Azure adapters report it.
    private static GovernorCallCost[] HostCallCosts(HostCallKind kind) => kind switch
    {
        HostCallKind.AddLoginExtension or HostCallKind.StartGuestStep =>
        [
            new(GovernorCallKind.ArmRead, 1),
            new(GovernorCallKind.ArmWrite, 1),
            new(GovernorCallKind.ComputeUpdateVm, 1),
        ],
        HostCallKind.Restart =>
        [
            new(GovernorCallKind.ArmWrite, 1),
            new(GovernorCallKind.ComputeUpdateVm, 1),
        ],
        HostCallKind.RemoveGuestStep => [new(GovernorCallKind.ArmDelete, 1)],
        HostCallKind.SetDrainOn or HostCallKind.SetDrainOff =>
        [
            new(GovernorCallKind.ArmRead, 1),
            new(GovernorCallKind.ArmWrite, 1),
        ],
        _ => throw new ArgumentOutOfRangeException(nameof(kind)),
    };

    private static void ProcessOperationalObservation(
        ReconcileExamState exam,
        Seat seat,
        VmObservation observation,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        Seat updated;
        ReconcileActionKind kind;
        string rule;
        if (!context.Parameters.AvdEnabled)
        {
            if (seat.State == SeatState.Ready)
            {
                return;
            }

            if (!observation.HasProbeEvidenceAt(
                nowUtc,
                context.Parameters.ReadinessEvidenceMaxAge))
            {
                return;
            }

            updated = SeatStateMachine.Adopt(
                seat,
                SeatState.Ready,
                nowUtc);
            kind = ReconcileActionKind.Adopt;
            rule = "avd.enabled=false / running VM is Ready";
        }
        else if (seat.State is SeatState.Planned
            or SeatState.Creating
            or SeatState.Failed)
        {
            updated = SeatStateMachine.Adopt(
                seat,
                SeatState.Provisioned,
                nowUtc);
            kind = ReconcileActionKind.Adopt;
            rule = "§5.3 / explicit adopt after observing deterministic name";
        }
        else if (seat.State == SeatState.Provisioned)
        {
            updated = SeatStateMachine.Transition(
                seat,
                SeatState.Registering,
                nowUtc,
                nextActionAtUtc:
                    nowUtc.Add(context.Parameters.RegisterTimeout));
            kind = ReconcileActionKind.Transition;
            rule = "§5.4 Provisioned -> Registering";
        }
        else if (seat.State == SeatState.Registering
            && observation.HasSessionHostEvidenceAt(
                nowUtc,
                context.Parameters.ReadinessEvidenceMaxAge))
        {
            updated = SeatStateMachine.Transition(
                seat,
                SeatState.Probing,
                nowUtc,
                nextActionAtUtc:
                    nowUtc.Add(context.Parameters.ProbeTimeout));
            kind = ReconcileActionKind.Transition;
            rule = "§5.4 Registering -> Probing with confirmed drain";
        }
        else if (seat.State == SeatState.Probing
            && observation.HasReadyEvidenceAt(
                nowUtc,
                context.Parameters.ReadinessEvidenceMaxAge))
        {
            updated = SeatStateMachine.Transition(
                seat,
                SeatState.Ready,
                nowUtc);
            kind = ReconcileActionKind.Transition;
            rule = "§5.4 Probing -> Ready with current readiness evidence";
        }
        else
        {
            return;
        }

        ReplaceSeat(seats, updated);
        AddAction(
            Action(
                kind,
                exam.ExamId,
                updated.SeatNumber,
                updated.Pool,
                updated.Resources,
                updated.Version,
                rule: rule,
                context: context),
            nowUtc,
            context,
            updated.State,
            null);
    }

    private static void ProcessFailureObservation(
        ReconcileExamInput input,
        Seat seat,
        VmObservation observation,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var classification = observation.Error is { } error
            ? FailureClassifier.Classify(error)
            : FailureClassifier.Classify(
                observation.ProvisioningState);
        ApplyThrottleBackoff(
            classification,
            seat,
            nowUtc,
            context);
        if (seat.OperationPhase == SeatOperationPhase.RetryScheduled)
        {
            if (!classification.IsSameAttemptRetryAllowed)
            {
                ProcessClassifiedFailure(
                    input,
                    seat,
                    classification,
                    seats,
                    pools,
                    blocked,
                    nowUtc,
                    context);
                return;
            }

            if (seat.NextActionAt <= nowUtc
                && seat.RetriesExecuted
                    < context.Parameters.MaxRetries)
            {
                if (!TryValidatePoolBeforePut(
                    input,
                    seat,
                    pools,
                    blocked,
                    seats,
                    nowUtc,
                    context))
                {
                    return;
                }

                ProcessCreatePut(
                    input.State,
                    seat,
                    seats,
                    nowUtc,
                    context,
                    isRetry: true);
            }

            return;
        }

        if (seat.State == SeatState.Creating
            && classification.IsSameAttemptRetryAllowed
            && seat.RetriesExecuted < context.Parameters.MaxRetries)
        {
            ProcessTimeout(
                input,
                seat,
                classification,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return;
        }

        ProcessClassifiedFailure(
            input,
            seat,
            classification,
            seats,
            pools,
            blocked,
            nowUtc,
            context);
    }

    private static void ApplyThrottleBackoff(
        FailureClassification classification,
        Seat seat,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        if (classification.Signal?.HttpStatus != 429
            || classification.RetryAfter is not { } retryAfter)
        {
            return;
        }

        context.ApplyRetryAfter(
            new GovernorCall(
                seat.Pool.SubscriptionId,
                seat.Pool.Region,
                classification.Signal.CallKind
                    ?? GovernorCallKind.ArmWrite),
            nowUtc,
            retryAfter);
    }

    private static void ProcessTimeout(
        ReconcileExamInput input,
        Seat seat,
        FailureClassification classification,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        if (classification.IsSameAttemptRetryAllowed
            && seat.RetriesExecuted < context.Parameters.MaxRetries)
        {
            var retryIndex = seat.RetriesExecuted;
            var delay = Ladder.CalculateBackoff(
                retryIndex,
                context.Parameters.Backoff,
                context.Parameters.JitterSeed ^ seat.SeatNumber,
                classification.RetryAfter);
            var remaining = input.State.Plan.Specification.DeadlineUtc
                - nowUtc;
            if (delay > remaining)
            {
                ProcessClassifiedFailure(
                    input,
                    seat,
                    classification,
                    seats,
                    pools,
                    blocked,
                    nowUtc,
                    context);
                return;
            }

            var nextActionAt = nowUtc.Add(delay);
            var updated = SeatStateMachine.ScheduleRetry(
                seat,
                classification,
                nowUtc,
                nextActionAt);
            ReplaceSeat(seats, updated);
            AddAction(
                Action(
                    ReconcileActionKind.DeferRetry,
                    input.State.ExamId,
                    updated.SeatNumber,
                    updated.Pool,
                    updated.Resources,
                    updated.Version,
                    ladderStep: 1,
                    rule: $"{classification.RuleOrParameter}; same name, retry index {retryIndex}",
                    context: context),
                nowUtc,
                context,
                updated.State,
                classification);
            return;
        }

        ProcessClassifiedFailure(
            input,
            seat,
            classification,
            seats,
            pools,
            blocked,
            nowUtc,
            context);
    }

    private static void ProcessCreatePut(
        ReconcileExamState state,
        Seat seat,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context,
        bool isRetry)
    {
        var submitted = isRetry
            ? SeatStateMachine.MarkRetryExecuted(
                seat,
                nowUtc,
                nowUtc.Add(context.Parameters.CreateTimeout))
            : SeatStateMachine.WithOperationPhase(
                seat,
                SeatOperationPhase.CreateSubmitted,
                nowUtc,
                nowUtc.Add(context.Parameters.CreateTimeout));
        var action = Action(
            ReconcileActionKind.Create,
            state.ExamId,
            submitted.SeatNumber,
            submitted.Pool,
            submitted.Resources,
            submitted.Version,
            CreateCalls(),
            isRetry
                ? "§5.3 / repeat idempotent PUT on the same deterministic name"
                : "§5.3 / first PUT after BeforeCreate claim",
            context: context);
        if (!TryExternal(
            action,
            seat.Pool,
            nowUtc,
            context))
        {
            return;
        }

        ReplaceSeat(seats, submitted);
        AddEvent(
            context,
            nowUtc,
            state.ExamId,
            submitted.SeatNumber,
            submitted.Version,
            ReconcileActionKind.Create,
            submitted.State,
            null,
            submitted.LadderStep,
            action.RuleOrParameter);
    }

    // What a host needs to stay Ready, and to return to Ready from Degraded.
    private static bool HasReadyHostEvidence(
        [NotNullWhen(true)] VmObservation? observation,
        DateTimeOffset nowUtc,
        ReconcileParameters parameters) =>
        observation is not null
        && (observation is { IsTerminalFailure: false, IsOperational: true }
            || parameters is { AvdEnabled: true, KeepAvailableHosts: true }
                && observation.Exists)
        && (!parameters.AvdEnabled
            || (parameters.HostSteps is { } hostSteps
                ? observation.HasAvdReadyEvidenceAt(
                    nowUtc,
                    parameters.ReadinessEvidenceMaxAge,
                    hostSteps.AcceptNonFatalFailures)
                : observation.HasReadyEvidenceAt(
                    nowUtc,
                    parameters.ReadinessEvidenceMaxAge)));

    private static void ProcessReadyLoss(
        ReconcileExamState exam,
        Seat seat,
        FailureClassification classification,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var degraded = SeatStateMachine.Transition(
            seat,
            SeatState.Degraded,
            nowUtc,
            classification.Reason
                ?? FailureReason.HealthCheckFailed,
            nowUtc.Add(context.Parameters.DegradedWindow),
            failureClassification: classification);
        ReplaceSeat(seats, degraded);
        AddAction(
            Action(
                ReconcileActionKind.Transition,
                exam.ExamId,
                degraded.SeatNumber,
                degraded.Pool,
                degraded.Resources,
                degraded.Version,
                rule: "§5.4 Ready -> Degraded / current evidence lost",
                context: context),
            nowUtc,
            context,
            degraded.State,
            classification);
    }

    // The next look, and the next question to a person, is a degraded window later.
    private static void KeepForUsers(
        ReconcileExamInput input,
        Seat seat,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        const string reason = "§5.4 Degraded host with user sessions is not removed";
        var kept = SeatStateMachine.PostponeReplacement(
            seat,
            nowUtc.Add(context.Parameters.DegradedWindow));
        ReplaceSeat(seats, kept);
        AddAction(
            Action(
                ReconcileActionKind.NotifyHuman,
                input.State.ExamId,
                kept.SeatNumber,
                kept.Pool,
                kept.Resources,
                kept.Version,
                rule: reason,
                context: context,
                humanNotification: Human(
                    reason,
                    input.State.Plan.Specification.DeadlineUtc - nowUtc,
                    input.Risk?.SuccessProbabilityByDeadline,
                    [new("sign-out-users", "Sign the users out; the host is then replaced", null)])),
            nowUtc,
            context,
            kept.State,
            kept.CurrentFailure);
    }

    // A wave stop (engine design 3.4) gives this host no new attempt and no
    // reserve; a person decides.
    private static void AbandonForWaveStop(
        ReconcileExamInput input,
        Seat failed,
        FailureClassification classification,
        WaveStopFinding stop,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var abandoned = SeatStateMachine.Transition(
            failed,
            SeatState.Abandoned,
            nowUtc,
            classification.Reason
                ?? FailureReason.UnknownFailure,
            ladderStep: 8,
            failureClassification: classification);
        ReplaceSeat(seats, abandoned);
        var notification = WaveStopNotification(input.State, stop, nowUtc);
        AddAction(
            Action(
                ReconcileActionKind.NotifyHuman,
                input.State.ExamId,
                abandoned.SeatNumber,
                abandoned.Pool,
                abandoned.Resources,
                abandoned.Version,
                ladderStep: 8,
                rule: notification.ReasonCode,
                context: context,
                humanNotification: notification),
            nowUtc,
            context,
            abandoned.State,
            classification);
    }

    private static HumanNotification WaveStopNotification(
        ReconcileExamState state,
        WaveStopFinding stop,
        DateTimeOffset nowUtc)
    {
        var scope = stop.Pool is null ? "" : $" in pool {stop.Pool}";
        var reason = stop.Reason is { } failed ? $" ({failed})" : "";
        return Human(
            $"§3.4 wave stop / {stop.HostCount} hosts failed with "
                + $"'{stop.ReasonCode}'{reason} on image {stop.Image.Name} "
                + $"{stop.Image.GalleryVersion}{scope}; no new attempts",
            state.Plan.Specification.DeadlineUtc - nowUtc,
            null,
            [
                new(
                    "resume-after-fix",
                    "Fix the cause and count only later failures",
                    null),
                new("accept-shortage", "Accept fewer ready places", null),
                new("reschedule", "Move or cancel the examination", null),
            ]);
    }

    // A wave stop holds planned hosts: no start and no move until a person acts.
    private static bool HeldByWaveStop(
        ReconcileExamState state,
        Seat seat,
        IReadOnlyList<Seat> seats,
        WorkingReconcile context) =>
        context.WaveStopsFor(state, seats)
            .Any(finding => finding.Covers(seat.Pool));

    // Pools with their own wave stop get no new hosts. An exam-wide stop holds
    // every pool, so it does not rule out a move.
    private static HashSet<PoolKey> WithoutStoppedPools(
        IReadOnlySet<PoolKey> blocked,
        IReadOnlyList<WaveStopFinding> stops)
    {
        var unavailable = new HashSet<PoolKey>(blocked);
        foreach (var stop in stops)
        {
            if (stop.Pool is not null)
            {
                unavailable.Add(stop.Pool);
            }
        }

        return unavailable;
    }

    private static void ProcessClassifiedFailure(
        ReconcileExamInput input,
        Seat seat,
        FailureClassification classification,
        List<Seat> seats,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var failed = seat.State == SeatState.Failed
            ? seat
            : SeatStateMachine.Transition(
                seat,
                SeatState.Failed,
                nowUtc,
                classification.Reason
                    ?? FailureReason.UnknownFailure,
                failureClassification: classification);
        if (seat.State != SeatState.Failed)
        {
            ReplaceSeat(seats, failed);
        }

        if (classification.LifecycleClass is not null)
        {
            context.ForgetWaveStops(input.State.ExamId);
        }

        if (seat.State != SeatState.Failed)
        {
            AddAction(
                Action(
                    ReconcileActionKind.MarkFailed,
                    input.State.ExamId,
                    failed.SeatNumber,
                    failed.Pool,
                    failed.Resources,
                    failed.Version,
                    rule: classification.RuleOrParameter,
                    context: context),
                nowUtc,
                context,
                failed.State,
                classification);
            if (context.IsFull)
            {
                return;
            }
        }

        if (!context.CanAddLocal)
        {
            return;
        }

        var explicitlyUnblocked = input.PoolDecisions.Any(
            decision => decision.Pool == failed.Pool
                && !decision.Blocked);
        if (classification.BlocksLaterBatches
            && !explicitlyUnblocked)
        {
            BlockScope(
                failed.Pool,
                classification,
                pools,
                blocked);
        }

        var projectedExamPlaces = seats
            .Where(item =>
                item.Role == SeatRole.Exam
                && item.State is SeatState.Ready
                    or SeatState.Creating
                    or SeatState.Provisioned
                    or SeatState.Registering
                    or SeatState.Probing)
            .LongCount()
            * input.State.Plan.Specification.PlacesPerHost;
        var shortage = Math.Max(
            0,
            input.State.Plan.Specification.RequiredPlaces
                - projectedExamPlaces);
        var readyBuffer = seats.LongCount(item =>
            item.Role == SeatRole.Buffer
            && item.State == SeatState.Ready);
        var resumedPromotion = seats.FirstOrDefault(item =>
            item.Role == SeatRole.Exam
            && item.BufferPromotionForSeatNumber
                == failed.SeatNumber
            && item.State == SeatState.Ready);
        if (resumedPromotion is not null)
        {
            var abandoned = SeatStateMachine.Transition(
                failed,
                SeatState.Abandoned,
                nowUtc,
                classification.Reason
                    ?? FailureReason.UnknownFailure,
                ladderStep: 6,
                failureClassification: classification);
            ReplaceSeat(seats, abandoned);
            AddAction(
                Action(
                    ReconcileActionKind.UseBuffer,
                    input.State.ExamId,
                    abandoned.SeatNumber,
                    ladderStep: 6,
                    resources: abandoned.Resources,
                    version: abandoned.Version,
                    rule: "FR-K6-01 step 6 / resume completed buffer promotion",
                    context: context),
                nowUtc,
                context,
                abandoned.State,
                classification);
            return;
        }

        var stops = context.WaveStopsFor(input.State, seats);
        if (classification.LifecycleClass is not null
            && stops.FirstOrDefault(finding => finding.Covers(failed.Pool))
                is { } ownStop)
        {
            AbandonForWaveStop(
                input,
                failed,
                classification,
                ownStop,
                seats,
                nowUtc,
                context);
            return;
        }

        var ladder = Ladder.Decide(new LadderInput(
            failed,
            classification,
            pools,
            input.State.Plan.Specification.EquivalenceClasses,
            failed.AttemptHistory,
            context.Parameters.MaxRetries,
            context.Parameters.Backoff,
            nowUtc,
            input.State.Plan.Specification.DeadlineUtc,
            context.Parameters.JitterSeed ^ failed.SeatNumber,
            shortage,
            readyBuffer,
            context.Parameters.MixingAllowed,
            WithoutStoppedPools(blocked, stops),
            context.Parameters.RequireFreshK1,
            input.State.Plan.Specification.AllowedRegions,
            context.Parameters.HostReplacementTime,
            context.Parameters.ReplaceUnknownFailures));
        var kind = ladder.Action switch
        {
            LadderAction.NotifyHuman =>
                ReconcileActionKind.NotifyHuman,
            LadderAction.UseBuffer =>
                ReconcileActionKind.UseBuffer,
            LadderAction.ReplanBatch =>
                ReconcileActionKind.ReplanBatch,
            _ => ReconcileActionKind.Replace,
        };

        if (ladder.CreatesNewAttempt
            && ladder.TargetPool is not null
            && stops.FirstOrDefault(finding => finding.Covers(ladder.TargetPool))
                is { } targetStop)
        {
            AbandonForWaveStop(
                input,
                failed,
                classification,
                targetStop,
                seats,
                nowUtc,
                context);
            return;
        }

        if (ladder.CreatesNewAttempt
            && ladder.TargetPool is not null
            && !CanIssueAttempt(
                input,
                seats,
                failed,
                context))
        {
            var notification = Human(
                "FR-K6-05 / PI-14 rollout-attempt boundary",
                input.State.Plan.Specification.DeadlineUtc - nowUtc,
                null,
                [
                    new(
                        "approve-extra-attempt",
                        "Approve an attempt above the rollout limit",
                        null),
                    new("stop", "Stop creating replacement attempts", null),
                ]);
            AddAction(
                new ReconcileAction(
                    ReconcileActionKind.RequestOperatorDecision,
                    input.State.ExamId,
                    failed.SeatNumber,
                    ladder.TargetPool,
                    failed.Resources,
                    failed.Version,
                    null,
                    notification.ReasonCode,
                    ladderStep: ladder.Step,
                    humanNotification: notification),
                nowUtc,
                context);
            return;
        }

        Seat output = failed;
        int? promotedSeatNumber = null;
        if (ladder.CreatesNewAttempt
            && ladder.TargetPool is not null)
        {
            output = SeatStateMachine.BeginNextAttempt(
                failed,
                ladder.TargetPool,
                ladder.Step,
                nowUtc,
                ladder.NextActionAt);
            ReplaceSeat(seats, output);
        }
        else if (ladder.Action == LadderAction.UseBuffer)
        {
            var buffer = seats
                .Where(candidate =>
                    candidate.Role == SeatRole.Buffer
                    && candidate.State == SeatState.Ready)
                .OrderBy(candidate => candidate.SeatNumber)
                .FirstOrDefault();
            if (buffer is not null)
            {
                var promoted = PromoteBuffer(
                    buffer,
                    failed.SeatNumber,
                    nowUtc);
                ReplaceSeat(seats, promoted);
                promotedSeatNumber = promoted.SeatNumber;
                var abandoned = SeatStateMachine.Transition(
                    failed,
                    SeatState.Abandoned,
                    nowUtc,
                    classification.Reason
                        ?? FailureReason.UnknownFailure,
                    ladderStep: ladder.Step,
                    failureClassification: classification);
                ReplaceSeat(seats, abandoned);
                output = abandoned;
            }
        }
        else
        {
            output = SeatStateMachine.Transition(
                failed,
                SeatState.Abandoned,
                nowUtc,
                classification.Reason
                    ?? FailureReason.UnknownFailure,
                ladderStep: ladder.Step,
                failureClassification: classification);
            ReplaceSeat(seats, output);
        }

        HumanNotification? notificationAction = null;
        if (kind == ReconcileActionKind.NotifyHuman)
        {
            notificationAction = Human(
                ladder.RuleOrParameter,
                input.State.Plan.Specification.DeadlineUtc - nowUtc,
                input.Risk?.SuccessProbabilityByDeadline,
                [
                    new(
                        "operator-retry",
                        "Authorize a bounded retry beyond the current plan",
                        null),
                    new(
                        "accept-shortage",
                        "Accept fewer ready places",
                        null),
                    new(
                        "reschedule",
                        "Move or cancel the examination",
                        null),
                ]);
        }

        var finalAction = Action(
            kind,
            input.State.ExamId,
            failed.SeatNumber,
            ladder.TargetPool,
            output.Resources,
            output.Version,
            ladderStep: ladder.Step,
            rule: ladder.RuleOrParameter,
            context: context,
            humanNotification: notificationAction);
        finalAction = finalAction with
        {
            RelatedSeatNumber = promotedSeatNumber,
        };
        AddAction(
            finalAction,
            nowUtc,
            context,
            output.State,
            classification);

        if (ladder.CreatesNewAttempt
            && classification.Kind == FailureKind.Unknown
            && context.CanAddLocal)
        {
            const string reason = "FR-K6-05 / unknown failure: replaced automatically, check the cause";
            AddAction(
                Action(
                    ReconcileActionKind.NotifyHuman,
                    input.State.ExamId,
                    failed.SeatNumber,
                    failed.Pool,
                    output.Resources,
                    output.Version,
                    rule: reason,
                    context: context,
                    humanNotification: Human(
                        reason,
                        input.State.Plan.Specification.DeadlineUtc - nowUtc,
                        input.Risk?.SuccessProbabilityByDeadline,
                        [new("check-cause", "Check why this create failed", null)])),
                nowUtc,
                context,
                output.State,
                classification);
        }
    }

    private static bool TryProcessCleanup(
        ReconcileExamState exam,
        Seat original,
        List<Seat> seats,
        IReadOnlyDictionary<string, VmObservation> observations,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var intent = original.CleanupIntents
            .OrderBy(item => item.Resources.Attempt)
            .FirstOrDefault(item =>
                item.Phase != CleanupPhase.UncertainOutcome
                || IsActionableCleanupObservation(
                    observations.GetValueOrDefault(
                        item.Resources.VmName)));
        if (intent is null)
        {
            return false;
        }

        observations.TryGetValue(
            intent.Resources.VmName,
            out var observation);
        Seat updated;
        ReconcileActionKind actionKind;
        string rule;
        GovernorCallCost[] costs = [];
        switch (intent.Phase)
        {
            case CleanupPhase.UncertainOutcome
                when observation?.DeletionConfirmed == true:
                updated = SeatStateMachine.ConfirmVmDeleted(
                    original,
                    intent.Resources,
                    nowUtc);
                actionKind = ReconcileActionKind.Transition;
                rule = "§5.9 / uncertain VM outcome now has deletion confirmation";
                break;
            case CleanupPhase.UncertainOutcome
                when observation?.IsTerminalFailure == true:
            case CleanupPhase.UncertainOutcome
                when observation is { IsOperational: true }:
                updated = SeatStateMachine.ConfirmCleanupOutcome(
                    original,
                    intent.Resources,
                    nowUtc);
                actionKind = ReconcileActionKind.Transition;
                rule = "§5.3 / uncertain outcome now confirmed; cleanup may proceed";
                break;
            case CleanupPhase.UncertainOutcome:
                return false;
            case CleanupPhase.VmDeletePending
                or CleanupPhase.VmDeleteSubmitted
                when observation?.DeletionConfirmed == true:
                updated = SeatStateMachine.ConfirmVmDeleted(
                    original,
                    intent.Resources,
                    nowUtc);
                actionKind = ReconcileActionKind.Transition;
                rule = "§5.9 / VM deletion explicitly confirmed";
                break;
            case CleanupPhase.IdentityDeletePending
                or CleanupPhase.IdentityDeleteSubmitted
                when context.Parameters.EntraDevicesRemovedByPerson:
                updated = SeatStateMachine.LeaveIdentityCleanupToPerson(
                    original,
                    intent.Resources,
                    nowUtc);
                actionKind = ReconcileActionKind.Transition;
                rule = "§5.9 / Entra device of "
                    + $"{intent.Resources.VmName}, if any, left for a "
                    + "person; RISE did not delete it";
                break;
            case CleanupPhase.IdentityDeletePending:
                updated = SeatStateMachine.MarkIdentityDeleteSubmitted(
                    original,
                    intent.Resources,
                    nowUtc,
                    nowUtc.Add(context.Parameters.CleanupRetry));
                actionKind = ReconcileActionKind.DeleteIdentityCleanup;
                rule = "§5.9 / identity cleanup follows confirmed VM deletion";
                break;
            case CleanupPhase.IdentityDeletePending
                or CleanupPhase.IdentityDeleteSubmitted
                when observation?.IdentityDeletionConfirmed == true:
                updated = SeatStateMachine.ConfirmIdentityDeleted(
                    original,
                    intent.Resources,
                    nowUtc);
                actionKind = ReconcileActionKind.Transition;
                rule = "§5.9 / identity deletion explicitly confirmed";
                break;
            case CleanupPhase.VmDeletePending:
            case CleanupPhase.VmDeleteSubmitted
                when intent.NextActionAtUtc <= nowUtc
                    || intent.NextActionAtUtc is null:
                updated = SeatStateMachine.MarkVmDeleteSubmitted(
                    original,
                    intent.Resources,
                    nowUtc,
                    nowUtc.Add(context.Parameters.CleanupRetry));
                actionKind = ReconcileActionKind.DeleteCleanup;
                costs = CleanupCalls();
                rule = "§5.9 / DELETE submitted; intent remains until explicit confirmation";
                break;
            case CleanupPhase.IdentityDeleteSubmitted:
                if (intent.NextActionAtUtc <= nowUtc)
                {
                    updated = SeatStateMachine.MarkIdentityDeleteSubmitted(
                        original,
                        intent.Resources,
                        nowUtc,
                        nowUtc.Add(context.Parameters.CleanupRetry));
                    actionKind =
                        ReconcileActionKind.DeleteIdentityCleanup;
                    rule = "§5.9 / repeat identity deletion by object ID";
                    break;
                }

                return true;
            default:
                return true;
        }

        var action = Action(
            actionKind,
            exam.ExamId,
            updated.SeatNumber,
            intent.Resources.Pool ?? updated.Pool,
            intent.Resources,
            updated.Version,
            costs,
            rule,
            context: context);
        var applied = actionKind == ReconcileActionKind.DeleteCleanup
            ? TryExternal(
                action,
                intent.Resources.Pool ?? updated.Pool,
                nowUtc,
                context)
            : AddAction(
                action,
                nowUtc,
                context,
                updated.State,
                updated.CurrentFailure);
        if (!applied)
        {
            return true;
        }

        ReplaceSeat(seats, updated);
        if (actionKind == ReconcileActionKind.DeleteCleanup)
        {
            AddEvent(
                context,
                nowUtc,
                exam.ExamId,
                updated.SeatNumber,
                updated.Version,
                actionKind,
                updated.State,
                updated.CurrentFailure,
                updated.LadderStep,
                rule);
        }

        return true;
    }

    private static bool IsActionableCleanupObservation(
        VmObservation? observation) =>
        observation?.IsOperational == true
        || observation?.IsTerminalFailure == true
        || observation?.DeletionConfirmed == true;

    private static IReadOnlyList<PoolCapacityAnswer> ResolvePoolCatalog(
        ReconcileExamInput input,
        DateTimeOffset nowUtc)
    {
        var list = input.K1Answers.Count > 0
            ? input.K1Answers.ToArray()
            : input.State.Plan.Pools
                .Select(pool => pool.Pool)
                .Concat(
                    input.State.Plan.PoolDispositions
                        .Select(disposition => disposition.Pool))
                .ToArray();
        var grouped = list
            .GroupBy(answer => answer.Key.StableId, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .ToArray();
        foreach (var group in grouped)
        {
            if (group.Distinct().Count() > 1)
            {
                throw new ArgumentException(
                    $"Conflicting K1 answers for pool '{group.Key}'.",
                    nameof(input));
            }
        }

        return grouped.Select(group => group.First()).ToArray();
    }

    private static void BlockFailedPools(
        IReadOnlyList<Seat> seats,
        IReadOnlyDictionary<string, VmObservation> observations,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked)
    {
        foreach (var seat in seats)
        {
            var classification = seat.CurrentFailure
                ?? (seat.PendingCreateFailure is { } pending
                    ? FailureClassifier.Classify(pending)
                    : null);
            if (classification?.BlocksLaterBatches == true)
            {
                BlockScope(
                    seat.Pool,
                    classification,
                    pools,
                    blocked);
            }

            // A guest failure can leave the VM failed; that says nothing about capacity.
            if (!FailedInGuest(seat)
                && observations.TryGetValue(
                    seat.Resources.VmName,
                    out var observation)
                && observation.IsTerminalFailure)
            {
                var observed = observation.Error is { } error
                    ? FailureClassifier.Classify(error)
                    : FailureClassifier.Classify(
                        observation.ProvisioningState);
                if (observed.BlocksLaterBatches)
                {
                    BlockScope(
                        seat.Pool,
                        observed,
                        pools,
                        blocked);
                }
            }
        }
    }

    private static bool FailedInGuest(Seat seat) =>
        seat.CurrentFailure?.LifecycleClass is not null
        || seat.AttemptHistory.Any(record =>
            record.Attempt == seat.Attempt
            && record.Pool == seat.Pool
            && record.Classification?.LifecycleClass is not null);

    private static void BlockScope(
        PoolKey source,
        FailureClassification classification,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked)
    {
        foreach (var pool in pools)
        {
            var matches = classification.Scope switch
            {
                FailureScope.Subscription =>
                    pool.Key.SubscriptionId == source.SubscriptionId,
                FailureScope.Region =>
                    pool.Key.SubscriptionId == source.SubscriptionId
                    && pool.Key.Region == source.Region
                    && pool.Key.VmSize.Equals(
                        source.VmSize,
                        StringComparison.OrdinalIgnoreCase),
                FailureScope.Zone =>
                    pool.Key == source,
                _ => pool.Key == source,
            };
            if (matches)
            {
                blocked.Add(pool.Key);
            }
        }
    }

    private static PoolCapacityAnswer[] EligiblePools(
        IReadOnlyList<PoolCapacityAnswer> pools,
        ReconcileExamState state,
        Seat seat,
        IReadOnlySet<PoolKey> blocked,
        DateTimeOffset nowUtc,
        ReconcileParameters parameters)
    {
        var sourceClass = seat.EquivalenceClass
            ?? pools.FirstOrDefault(pool => pool.Key == seat.Pool)
                ?.EquivalenceClass;
        return pools
            .Where(pool =>
                !blocked.Contains(pool.Key)
                && pool.HasEntitlement
                && !pool.Restricted
                && pool.PolicyAllowed
                && pool.ImageReplicaReady
                && pool.SubnetProven
                && pool.ResidencyAllowed
                && pool.MaximumHostsByQuota > 0
                && state.Plan.Specification.AllowedRegions.Contains(
                    pool.Key.Region,
                    StringComparer.Ordinal)
                && (!parameters.RequireFreshK1
                    || pool.IsFreshAt(nowUtc))
                && state.Plan.Specification.EquivalenceClasses.Contains(
                    pool.EquivalenceClass,
                    StringComparer.OrdinalIgnoreCase)
                && (parameters.MixingAllowed
                    || sourceClass is null
                    || pool.EquivalenceClass.Equals(
                        sourceClass,
                        StringComparison.OrdinalIgnoreCase)))
            .OrderBy(pool => pool.PricePerHourUsd)
            .ThenBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .ToArray();
    }

    private static bool TryValidatePoolBeforePut(
        ReconcileExamInput input,
        Seat seat,
        IReadOnlyList<PoolCapacityAnswer> pools,
        HashSet<PoolKey> blocked,
        List<Seat> seats,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        var answer = pools.FirstOrDefault(pool =>
            pool.Key == seat.Pool);
        if (blocked.Contains(seat.Pool))
        {
            var regionOutage = input.RegionOutages.Any(outage =>
                outage.Active
                && outage.Region.Equals(
                    seat.Pool.Region,
                    StringComparison.Ordinal));
            var classification = regionOutage
                ? FailureClassifier.Classify(
                    "AllocationFailed",
                    503,
                    $"Region '{seat.Pool.Region}' is blocked by an active outage.")
                : FailureClassifier.Classify(
                    "RequestDisallowedByPolicy",
                    403,
                    "Pool is blocked before PUT.");
            var failed = seat.State == SeatState.Creating
                ? seat
                : SeatStateMachine.Transition(
                    seat,
                    SeatState.Creating,
                    nowUtc);
            ReplaceSeat(seats, failed);
            ProcessClassifiedFailure(
                input,
                failed,
                classification,
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return false;
        }

        if (answer is null)
        {
            return false;
        }

        if (!IsPoolUsableForRelease(
            answer,
            input,
            nowUtc,
            context.Parameters,
            1,
            out var failure))
        {
            if (failure?.Reason == FailureReason.OperationTimeout)
            {
                AddAction(
                    Action(
                        ReconcileActionKind.RefreshK1,
                        input.State.ExamId,
                        seat.SeatNumber,
                        seat.Pool,
                        seat.Resources,
                        seat.Version,
                        rule: "FR-K1-06 / fresh K1 required immediately before PUT",
                        context: context),
                    nowUtc,
                    context);
                return false;
            }

            var failed = seat.State == SeatState.Creating
                ? seat
                : SeatStateMachine.Transition(
                    seat,
                    SeatState.Creating,
                    nowUtc);
            ReplaceSeat(seats, failed);
            ProcessClassifiedFailure(
                input,
                failed,
                failure
                    ?? FailureClassifier.Classify(
                        "AuthorizationFailed"),
                blocked: blocked,
                seats: seats,
                pools: pools,
                nowUtc: nowUtc,
                context: context);
            return false;
        }

        if (seat.EquivalenceClass is not null
            && !answer.EquivalenceClass.Equals(
                seat.EquivalenceClass,
                StringComparison.OrdinalIgnoreCase))
        {
            ProcessClassifiedFailure(
                input,
                seat,
                FailureClassifier.Classify(
                    "RequestDisallowedByPolicy",
                    403,
                    "Pool is not in the seat equivalence class."),
                seats,
                pools,
                blocked,
                nowUtc,
                context);
            return false;
        }

        return true;
    }

    internal static bool IsPoolUsableForRelease(
        PoolCapacityAnswer answer,
        ReconcileExamInput input,
        DateTimeOffset nowUtc,
        ReconcileParameters parameters,
        long requiredHosts,
        out FailureClassification? failure)
    {
        failure = null;
        var specification = input.State.Plan.Specification;
        if (answer.MaximumHostsByQuota < requiredHosts)
        {
            failure = FailureClassifier.Classify(
                "OperationNotAllowed",
                409,
                "Operation could not be completed as it results in exceeding approved Total Regional Cores quota.");
            return false;
        }

        if (!answer.HasEntitlement)
        {
            failure = FailureClassifier.Classify("AuthorizationFailed");
            return false;
        }

        if (!answer.PolicyAllowed)
        {
            failure = FailureClassifier.Classify(
                "RequestDisallowedByPolicy");
            return false;
        }

        if (answer.Restricted)
        {
            failure = FailureClassifier.Classify("SkuNotAvailable");
            return false;
        }

        if (!answer.ImageReplicaReady
            || !answer.SubnetProven
            || !answer.ResidencyAllowed)
        {
            failure = FailureClassifier.Classify(
                "PolicyDenied",
                403,
                "Pool preflight evidence is incomplete.");
            return false;
        }

        if (!specification.AllowedRegions.Contains(
            answer.Key.Region,
            StringComparer.Ordinal)
            || !specification.EquivalenceClasses.Contains(
                answer.EquivalenceClass,
                StringComparer.OrdinalIgnoreCase))
        {
            failure = FailureClassifier.Classify(
                "RequestDisallowedByPolicy");
            return false;
        }

        if (parameters.RequireFreshK1
            && !answer.IsFreshAt(nowUtc))
        {
            failure = FailureClassifier.Classify(
                "OperationTimeout",
                408,
                "K1 capacity answer expired before release or create.");
            return false;
        }

        return true;
    }

    private static bool PreviousTrancheEvaluated(
        ExaminationPlan plan,
        IReadOnlyList<Seat> seats,
        IReadOnlySet<int> previousSequences,
        IReadOnlyList<ReconcileBatchRelease> releases,
        double? readyFraction)
    {
        var skipped = releases
            .Where(release =>
                release.Disposition
                    == ReconcileBatchDisposition.Skipped
                && previousSequences.Contains(
                    release.BatchSequence))
            .Select(release => release.BatchSequence)
            .ToHashSet();
        var evaluatedSequences = previousSequences
            .Where(sequence => !skipped.Contains(sequence))
            .ToHashSet();
        var relevant = seats
            .Where(seat =>
                seat.BatchSequence is int sequence
                && evaluatedSequences.Contains(sequence))
            .ToArray();
        var expected = plan.Batches
            .Where(batch => evaluatedSequences.Contains(batch.Sequence))
            .Sum(batch => batch.AttemptVms);
        if (relevant.Length != expected)
        {
            return false;
        }

        if (readyFraction is not { } fraction)
        {
            return relevant.All(seat => seat.State is not (SeatState.Planned or SeatState.Creating));
        }

        // A Degraded host reached Ready once and recovers or is replaced, so it
        // does not hold back the next batch.
        var ready = relevant.Count(seat => seat.State is SeatState.Ready or SeatState.Degraded);
        return ready >= Math.Ceiling(relevant.Length * (decimal)fraction)
            || relevant.All(seat => seat.State is SeatState.Ready
                or SeatState.Degraded
                or SeatState.Failed
                or SeatState.Abandoned
                or SeatState.Releasing
                or SeatState.Released
                or SeatState.Cancelled);
    }

    private static bool BatchIsDue(
        IGrouping<int, PlannedBatch> tranche,
        IGrouping<int, PlannedBatch>? previous,
        IReadOnlyList<ReconcileBatchRelease> releases,
        DateTimeOffset? rolloutStart,
        DateTimeOffset nowUtc)
    {
        var explicitRelease = tranche
            .Select(batch => batch.ReleaseAtUtc)
            .Where(time => time is not null)
            .OrderBy(time => time!.Value.UtcTicks)
            .FirstOrDefault();
        if (explicitRelease is not null)
        {
            return explicitRelease <= nowUtc;
        }

        if (previous is null)
        {
            return rolloutStart is null || rolloutStart <= nowUtc;
        }

        var previousRelease = releases
            .Where(release => previous.Any(
                batch => batch.Sequence == release.BatchSequence))
            .Select(release => release.ReleasedAtUtc)
            .DefaultIfEmpty(DateTimeOffset.MinValue)
            .Max();
        var previousOffset = previous.Max(
            batch => batch.ReleaseOffsetSeconds);
        var currentOffset = tranche.Max(
            batch => batch.ReleaseOffsetSeconds);
        var delay = Math.Max(0, currentOffset - previousOffset);
        return previousRelease.AddSeconds(delay) <= nowUtc;
    }

    private static DateTimeOffset SameTrancheReleaseAnchor(
        ReconcileExamInput input,
        IGrouping<int, PlannedBatch> tranche,
        IReadOnlyList<ReconcileBatchRelease> releases,
        DateTimeOffset? rolloutStart,
        DateTimeOffset nowUtc)
    {
        var trancheSequences = tranche
            .Select(batch => batch.Sequence)
            .ToHashSet();
        var existing = releases
            .Where(release =>
                trancheSequences.Contains(
                    release.BatchSequence))
            .Select(release => release.ReleasedAtUtc)
            .DefaultIfEmpty(DateTimeOffset.MaxValue)
            .Min();
        if (existing != DateTimeOffset.MaxValue)
        {
            return existing;
        }

        var explicitRelease = tranche
            .Select(batch => batch.ReleaseAtUtc)
            .Where(release => release is not null)
            .Select(release => release!.Value)
            .DefaultIfEmpty(
                rolloutStart ?? DateTimeOffset.MinValue)
            .Min();
        return explicitRelease == DateTimeOffset.MinValue
            ? nowUtc
            : explicitRelease;
    }

    private static void SetBatchRelease(
        List<ReconcileBatchRelease> releases,
        ReconcileBatchRelease release)
    {
        releases.RemoveAll(item =>
            item.BatchSequence == release.BatchSequence);
        releases.Add(release);
    }

    private static bool CanIssueAttempt(
        ReconcileExamInput input,
        IReadOnlyList<Seat> seats,
        Seat failed,
        WorkingReconcile context)
    {
        if (context.Parameters.OperatorApprovedBeyondRolloutLimit)
        {
            return true;
        }

        return CanReserveAttempts(
                seats,
                1,
                context.Parameters.RolloutAttemptFactor,
                false)
            || failed.HighestAttemptIssued
                < failed.Attempt;
    }

    internal static bool CanReserveAttempts(
        IReadOnlyList<Seat> seats,
        int additionalAttempts,
        decimal rolloutAttemptFactor,
        bool operatorApprovedBeyondRolloutLimit)
    {
        if (operatorApprovedBeyondRolloutLimit)
        {
            return true;
        }

        if (additionalAttempts < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(additionalAttempts));
        }

        var planned = Math.Max(1, seats.LongCount());
        var maximum = (long)Math.Ceiling(
            (decimal)planned * rolloutAttemptFactor);
        var issued = seats.Sum(seat =>
            (long)seat.HighestAttemptIssued);
        return issued + additionalAttempts <= maximum;
    }

    private static Seat PromoteBuffer(
        Seat buffer,
        int replacesSeatNumber,
        DateTimeOffset nowUtc) =>
        new(
            buffer.ExamId,
            buffer.SeatNumber,
            SeatRole.Exam,
            buffer.State,
            checked(buffer.Version + 1),
            buffer.Attempt,
            buffer.Pool,
            buffer.Resources,
            buffer.NextActionAt,
            buffer.LadderStep,
            buffer.FailureReason,
            buffer.BatchSequence,
            nowUtc,
            cleanupIntents: buffer.CleanupIntents,
            attemptHistory: buffer.AttemptHistory,
            highestAttemptIssued: buffer.HighestAttemptIssued,
            operationPhase: buffer.OperationPhase,
            retriesExecuted: buffer.RetriesExecuted,
            failureClassification: buffer.CurrentFailure,
            equivalenceClass: buffer.EquivalenceClass,
            operationReference: buffer.OperationReference,
            avdSessionHostObjectId: buffer.AvdSessionHostObjectId,
            identityObjectId: buffer.IdentityObjectId,
            allocatedExamCode: buffer.AllocatedExamCode,
            namingRole: buffer.NamingRole,
            bufferPromotionForSeatNumber:
                replacesSeatNumber);

    private static HumanNotification BuildHumanNotification(
        ReconcileExamState state,
        ReconcileRiskSignal risk,
        string reason,
        DateTimeOffset nowUtc) =>
        Human(
            reason,
            state.Plan.Specification.DeadlineUtc - nowUtc,
            risk.SuccessProbabilityByDeadline,
            risk.Options.Count == 0
                ?
                [
                    new("approve", "Approve extra bounded attempts", risk.EstimatedAdditionalCostUsd),
                    new("accept-shortage", "Accept fewer places", null),
                    new("extend", "Extend or reschedule the examination", null),
                ]
                : risk.Options,
            risk.HumanNotificationThreshold,
            risk.EstimatedAdditionalCostUsd);

    private static HumanNotification Human(
        string reason,
        TimeSpan remaining,
        double? probability,
        IEnumerable<HumanRecoveryOption> options,
        double? threshold = null,
        decimal? cost = null) =>
        new(
            reason,
            RecordLists.Copy(options),
            cost ?? options.Sum(option =>
                option.EstimatedAdditionalCostUsd ?? 0),
            remaining < TimeSpan.Zero
                ? TimeSpan.Zero
                : remaining,
            probability,
            threshold);

    private static void AddUpdatedExam(
        WorkingReconcile context,
        ReconcileExamState prior,
        IReadOnlyList<Seat> seats,
        IReadOnlySet<PoolKey> blocked,
        IReadOnlyList<ReconcileBatchRelease> releases)
    {
        context.UpdatedExams.Add(new ReconcileExamState(
            prior.Plan,
            seats,
            blocked,
            batchReleases: releases,
            examCodeRegistry: prior.ExamCodeRegistry));
    }

    internal static GovernorCallCost[] CreateCalls() =>
    [
        new(GovernorCallKind.ArmRead, 2),
        new(GovernorCallKind.ArmWrite, 7),
        new(GovernorCallKind.ArmDelete, 1),
        new(GovernorCallKind.NetworkWriteOrDelete, 1),
        new(GovernorCallKind.ComputePutVm, 1),
        new(GovernorCallKind.ComputeUpdateVm, 4),
    ];

    private static GovernorCallCost[] CleanupCalls() =>
    [
        new(GovernorCallKind.ArmDelete, 1),
        new(GovernorCallKind.NetworkWriteOrDelete, 1),
        new(GovernorCallKind.ComputeDeleteVm, 1),
    ];

    private static ReconcileAction Action(
        ReconcileActionKind kind,
        string examId,
        int? seatNumber = null,
        PoolKey? pool = null,
        SeatResourceNames? resources = null,
        long? version = null,
        IEnumerable<GovernorCallCost>? governorCalls = null,
        string? rule = null,
        int? batchSequence = null,
        int? ladderStep = null,
        long? batchVmCount = null,
        WorkingReconcile? context = null,
        HumanNotification? humanNotification = null) =>
        new(
            kind,
            examId,
            seatNumber,
            pool,
            resources,
            version,
            governorCalls,
            rule ?? "§5.3 reconcile action",
            batchSequence,
            ladderStep,
            batchVmCount,
            context?.Parameters.ActionTiming.For(kind),
            humanNotification);

    private static bool AddAction(
        ReconcileAction action,
        DateTimeOffset nowUtc,
        WorkingReconcile context,
        SeatState? state = null,
        FailureClassification? failure = null)
    {
        if (!context.TryAdd(action))
        {
            return false;
        }

        AddEvent(
            context,
            nowUtc,
            action.ExamId,
            action.SeatNumber,
            action.SeatVersion,
            action.Kind,
            state,
            failure,
            action.LadderStep,
            action.RuleOrParameter);
        return true;
    }

    private static bool TryExternal(
        ReconcileAction action,
        PoolKey pool,
        DateTimeOffset nowUtc,
        WorkingReconcile context)
    {
        if (!context.CanAdd(action))
        {
            return false;
        }

        var permit = Governor.Evaluate(
            context.GovernorState,
            action.GovernorCalls.Select(call => new GovernorCall(
                pool.SubscriptionId,
                pool.Region,
                call.Kind,
                call.Count)),
            nowUtc,
            context.Parameters.Governor);
        context.GovernorState = permit.State;
        if (permit.Denied)
        {
            return false;
        }

        return context.TryAdd(action);
    }

    private static void AddEvent(
        WorkingReconcile context,
        DateTimeOffset nowUtc,
        string examId,
        int? seatNumber,
        long? version,
        ReconcileActionKind action,
        SeatState? state,
        FailureClassification? failure,
        int? ladderStep,
        string rule)
    {
        context.Events.Add(new ReconcileEvent(
            nowUtc,
            examId,
            seatNumber,
            version,
            action,
            state,
            failure,
            ladderStep,
            rule));
    }

    private static void ReplaceSeat(
        List<Seat> seats,
        Seat seat)
    {
        var index = seats.FindIndex(item =>
            item.SeatNumber == seat.SeatNumber);
        if (index < 0)
        {
            throw new InvalidOperationException(
                $"Seat {seat.SeatNumber} is missing.");
        }

        seats[index] = seat;
    }

    private sealed class WorkingReconcile
    {
        public WorkingReconcile(
            GovernorSnapshot governorState,
            ReconcileParameters parameters)
        {
            GovernorState = governorState;
            Parameters = parameters;
        }

        public GovernorSnapshot GovernorState { get; set; }

        public ReconcileParameters Parameters { get; }

        public List<ReconcileAction> Actions { get; } = [];

        public List<ReconcileEvent> Events { get; } = [];

        public List<ReconcileExamState> UpdatedExams { get; } = [];

        private readonly Dictionary<string, IReadOnlyList<WaveStopFinding>>
            waveStops = new(StringComparer.Ordinal);

        public IReadOnlyList<WaveStopFinding> WaveStopsFor(
            ReconcileExamState state,
            IReadOnlyList<Seat> seats)
        {
            if (!waveStops.TryGetValue(state.ExamId, out var findings))
            {
                findings = WaveStop.Find(
                    state.Plan,
                    seats,
                    state.BatchReleases,
                    Parameters.WaveStop);
                waveStops[state.ExamId] = findings;
            }

            return findings;
        }

        public void ForgetWaveStops(string examId) =>
            waveStops.Remove(examId);

        public TimeSpan UsedDuration { get; private set; }

        public bool IsFull =>
            Actions.Count >= Parameters.MaxActionsPerTick
            || UsedDuration >= Parameters.TickBudget;

        public bool CanAddLocal =>
            Actions.Count < Parameters.MaxActionsPerTick
            && UsedDuration
                + Parameters.ActionTiming.For(
                    ReconcileActionKind.Transition)
                <= Parameters.TickBudget;

        public bool CanAdd(ReconcileAction action) =>
            Actions.Count < Parameters.MaxActionsPerTick
            && UsedDuration + action.EstimatedDuration
                <= Parameters.TickBudget;

        public bool CanAddAll(IEnumerable<ReconcileAction> actions)
        {
            var list = actions.ToArray();
            return Actions.Count + list.Length
                    <= Parameters.MaxActionsPerTick
                && UsedDuration
                    + list.Aggregate(
                        TimeSpan.Zero,
                        (sum, action) =>
                            sum + action.EstimatedDuration)
                    <= Parameters.TickBudget;
        }

        public bool TryAdd(ReconcileAction action)
        {
            if (!CanAdd(action))
            {
                return false;
            }

            Actions.Add(action);
            UsedDuration += action.EstimatedDuration;
            return true;
        }

        public void ApplyRetryAfter(
            GovernorCall call,
            DateTimeOffset nowUtc,
            TimeSpan retryAfter)
        {
            GovernorState = Governor.ApplyRetryAfter(
                GovernorState,
                call,
                nowUtc,
                retryAfter,
                Parameters.Governor);
        }
    }

    private sealed class StaticGroup<TKey, TElement>
        : IGrouping<TKey, TElement>
        where TKey : notnull
    {
        private readonly IReadOnlyList<TElement> items;

        public StaticGroup(
            TKey key,
            IEnumerable<TElement> items)
        {
            Key = key;
            this.items = items.ToArray();
        }

        public TKey Key { get; }

        public IEnumerator<TElement> GetEnumerator() =>
            items.GetEnumerator();

        System.Collections.IEnumerator
            System.Collections.IEnumerable.GetEnumerator() =>
            items.GetEnumerator();
    }
}
