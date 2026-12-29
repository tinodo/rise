using System.Collections.ObjectModel;

namespace Rise.Core;

public enum SeatState
{
    Planned,
    Creating,
    Provisioned,
    Registering,
    Probing,
    Ready,
    Degraded,
    Failed,
    Abandoned,
    Releasing,
    Released,
    Cancelled,
}

public enum SeatRole
{
    Exam,
    Buffer,
    Canary,
}

public enum FailureReason
{
    AllocationFailed,
    ZonalAllocationFailed,
    SkuNotAvailable,
    QuotaExceeded,
    PolicyDenied,
    AuthorizationFailed,
    OperationTimeout,
    JoinFailed,
    AgentNotRegistered,
    HealthCheckFailed,
    ProbeFailed,
    ThrottledGiveUp,
    LateSuccessOrphan,
    UnknownFailure,
    Cancelled,
    OperatorAction,
    FirstStartFailed,
    RestartFailed,
    EnforcementNotProven,
}

// The steps a host goes through after its VM runs, in order.
public enum HostStep
{
    LoginExtension,
    FirstStart,
    Restart,
    Enforcement,
    Register,
    SessionHost,
    Probe,
}

public enum SeatOperationPhase
{
    None,
    BeforeCreate,
    CreateSubmitted,
    RetryScheduled,
    DeleteSubmitted,
    IdentityDeleteSubmitted,
}

public enum CleanupPhase
{
    UncertainOutcome,
    VmDeletePending,
    VmDeleteSubmitted,
    IdentityDeletePending,
    IdentityDeleteSubmitted,
}

public sealed record SeatResourceNames
{
    public SeatResourceNames(
        string vmName,
        string nicName,
        string osDiskName,
        string computerName,
        int attempt,
        PoolKey? pool = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(vmName);
        ArgumentException.ThrowIfNullOrWhiteSpace(nicName);
        ArgumentException.ThrowIfNullOrWhiteSpace(osDiskName);
        ArgumentException.ThrowIfNullOrWhiteSpace(computerName);
        if (attempt is < 1 or > 9)
        {
            throw new ArgumentOutOfRangeException(nameof(attempt));
        }

        VmName = vmName.Trim();
        NicName = nicName.Trim();
        OsDiskName = osDiskName.Trim();
        ComputerName = computerName.Trim();
        Attempt = attempt;
        Pool = pool;
    }

    public string VmName { get; }

    public string NicName { get; }

    public string OsDiskName { get; }

    public string ComputerName { get; }

    public int Attempt { get; }

    public PoolKey? Pool { get; }

    /// <summary>
    /// Stable identity for matching one deterministic resource set even if a
    /// legacy record omitted its pool.
    /// </summary>
    public string CanonicalId =>
        $"{VmName}|{NicName}|{OsDiskName}|{ComputerName}|{Attempt}";

    public bool SameResource(SeatResourceNames other)
    {
        ArgumentNullException.ThrowIfNull(other);
        return CanonicalId.Equals(
            other.CanonicalId,
            StringComparison.Ordinal);
    }

    public SeatResourceNames InPool(PoolKey pool) =>
        new(
            VmName,
            NicName,
            OsDiskName,
            ComputerName,
            Attempt,
            pool ?? throw new ArgumentNullException(nameof(pool)));
}

public sealed record SeatCleanupIntent
{
    public SeatCleanupIntent(
        SeatResourceNames resources,
        CleanupPhase phase = CleanupPhase.VmDeletePending,
        DateTimeOffset? nextActionAtUtc = null)
        : this(
            resources,
            phase,
            nextActionAtUtc,
            null,
            null,
            null)
    {
    }

    public SeatCleanupIntent(
        SeatResourceNames resources,
        CleanupPhase phase,
        DateTimeOffset? nextActionAtUtc,
        string? identityObjectId)
        : this(
            resources,
            phase,
            nextActionAtUtc,
            identityObjectId,
            null,
            null)
    {
    }

    public SeatCleanupIntent(
        SeatResourceNames resources,
        CleanupPhase phase,
        DateTimeOffset? nextActionAtUtc,
        string? identityObjectId,
        string? avdSessionHostObjectId,
        string? operationReference)
    {
        ArgumentNullException.ThrowIfNull(resources);
        if (resources.Pool is null)
        {
            throw new ArgumentException(
                "Cleanup resources must retain their pool.",
                nameof(resources));
        }

        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        Resources = resources;
        Phase = phase;
        NextActionAtUtc = nextActionAtUtc;
        IdentityObjectId = NormalizeOptional(
            identityObjectId,
            nameof(identityObjectId));
        AvdSessionHostObjectId = NormalizeOptional(
            avdSessionHostObjectId,
            nameof(avdSessionHostObjectId));
        OperationReference = NormalizeOptional(
            operationReference,
            nameof(operationReference));
    }

    public SeatResourceNames Resources { get; }

    public CleanupPhase Phase { get; }

    public DateTimeOffset? NextActionAtUtc { get; }

    /// <summary>
    /// Exact Entra object-ID captured for this attempt.
    /// </summary>
    public string? IdentityObjectId { get; }

    /// <summary>
    /// AVD session-host object-ID captured for this attempt.
    /// </summary>
    public string? AvdSessionHostObjectId { get; }

    /// <summary>
    /// Opaque operation reference captured for this attempt.
    /// </summary>
    public string? OperationReference { get; }

    private static string? NormalizeOptional(
        string? value,
        string parameterName)
    {
        if (value is null)
        {
            return null;
        }

        if (string.IsNullOrWhiteSpace(value))
        {
            throw new ArgumentException(
                "Optional identifiers cannot be whitespace.",
                parameterName);
        }

        return value.Trim();
    }

    private static void RequireUtc(
        DateTimeOffset? value,
        string parameterName)
    {
        if (value is { } time && time.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The time must be in UTC.",
                parameterName);
        }
    }
}

public sealed record Seat
{
    public Seat(
        string examId,
        int seatNumber,
        SeatRole role,
        SeatState state,
        long version,
        int attempt,
        PoolKey pool,
        SeatResourceNames resources,
        DateTimeOffset? nextActionAt = null,
        int ladderStep = 0,
        FailureReason? failureReason = null,
        int? batchSequence = null,
        DateTimeOffset? stateEnteredAtUtc = null,
        IEnumerable<SeatResourceNames>? pendingCleanup = null,
        IEnumerable<SeatAttemptRecord>? attemptHistory = null,
        int? highestAttemptIssued = null,
        SeatOperationPhase operationPhase = SeatOperationPhase.None,
        int retriesExecuted = 0,
        FailureClassification? failureClassification = null,
        IEnumerable<SeatCleanupIntent>? cleanupIntents = null,
        string? equivalenceClass = null,
        string? operationReference = null,
        string? avdSessionHostObjectId = null,
        string? identityObjectId = null,
        string? allocatedExamCode = null,
        FailureSignal? pendingCreateFailure = null,
        SeatRole? namingRole = null,
        int? bufferPromotionForSeatNumber = null,
        HostProgress? host = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (seatNumber is < 1 or > NamingPolicy.MaximumEncodedSeatNumber)
        {
            throw new ArgumentOutOfRangeException(nameof(seatNumber));
        }

        if (version <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(version));
        }

        if (attempt is < 1 or > 9)
        {
            throw new ArgumentOutOfRangeException(nameof(attempt));
        }

        if (retriesExecuted < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(retriesExecuted));
        }

        ArgumentNullException.ThrowIfNull(pool);
        ArgumentNullException.ThrowIfNull(resources);
        if (resources.Attempt != attempt)
        {
            throw new ArgumentException(
                "The resource names must belong to the active attempt.",
                nameof(resources));
        }

        ValidateUtc(nextActionAt, nameof(nextActionAt));
        ValidateUtc(stateEnteredAtUtc, nameof(stateEnteredAtUtc));
        if (ladderStep is < 0 or > 8)
        {
            throw new ArgumentOutOfRangeException(nameof(ladderStep));
        }

        if (batchSequence <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(batchSequence));
        }

        if (RequiresFailureReason(state) && failureReason is null)
        {
            throw new ArgumentException(
                $"State {state} requires a failure reason.",
                nameof(failureReason));
        }

        if (!RequiresFailureReason(state) && failureReason is not null)
        {
            throw new ArgumentException(
                $"State {state} cannot carry a failure reason.",
                nameof(failureReason));
        }

        if (pendingCreateFailure is not null
            && state != SeatState.Creating)
        {
            throw new ArgumentException(
                "A pending create failure can only exist on Creating seats.",
                nameof(pendingCreateFailure));
        }

        if (bufferPromotionForSeatNumber is < 1
                or > NamingPolicy.MaximumEncodedSeatNumber)
        {
            throw new ArgumentOutOfRangeException(
                nameof(bufferPromotionForSeatNumber));
        }

        if (host is not null && !HostSteps.Fits(host.Step, state))
        {
            throw new ArgumentException(
                $"Host step {host.Step} does not belong to state {state}.",
                nameof(host));
        }

        var cleanupList = CopyCleanup(
            pendingCleanup,
            cleanupIntents);
        if (cleanupList.Any(intent =>
            intent.Resources.SameResource(resources))
            && state is not SeatState.Abandoned
                and not SeatState.Releasing
                and not SeatState.Released)
        {
            throw new ArgumentException(
                "The active resource cannot be cleanup intent outside cleanup states.",
                nameof(cleanupIntents));
        }
        var historyList = CopyAttempts(attemptHistory);
        var observedHighest = Math.Max(
            attempt,
            Math.Max(
                historyList.Count == 0
                    ? 0
                    : historyList.Max(item => item.Attempt),
                cleanupList.Count == 0
                    ? 0
                    : cleanupList.Max(
                        item => item.Resources.Attempt)));
        var highest = highestAttemptIssued ?? observedHighest;
        if (highest is < 1 or > 9
            || highest < observedHighest)
        {
            throw new ArgumentOutOfRangeException(
                nameof(highestAttemptIssued));
        }

        if (RequiresFailureReason(state))
        {
            failureClassification ??= FailureClassifier.Classify(
                failureReason?.ToString());
        }
        else if (failureClassification is not null)
        {
            throw new ArgumentException(
                $"State {state} cannot carry a failure classification.",
                nameof(failureClassification));
        }

        ExamId = examId.Trim();
        SeatNumber = seatNumber;
        Role = role;
        State = state;
        Version = version;
        Attempt = attempt;
        HighestAttemptIssued = highest;
        Pool = pool;
        Resources = resources;
        NextActionAt = nextActionAt;
        LadderStep = ladderStep;
        FailureReason = failureReason;
        BatchSequence = batchSequence;
        StateEnteredAtUtc = stateEnteredAtUtc;
        CleanupIntents = cleanupList;
        PendingCleanup = RecordLists.Copy(
            cleanupList.Select(intent => intent.Resources));
        AttemptHistory = historyList;
        OperationPhase = operationPhase;
        RetriesExecuted = retriesExecuted;
        CurrentFailure = failureClassification;
        EquivalenceClass = equivalenceClass?.Trim();
        OperationReference = NormalizeOptional(
            operationReference,
            nameof(operationReference));
        AvdSessionHostObjectId = NormalizeOptional(
            avdSessionHostObjectId,
            nameof(avdSessionHostObjectId));
        IdentityObjectId = NormalizeOptional(
            identityObjectId,
            nameof(identityObjectId));
        NamingRole = namingRole ?? role;
        PendingCreateFailure = pendingCreateFailure;
        BufferPromotionForSeatNumber =
            bufferPromotionForSeatNumber;
        Host = host;
        AllocatedExamCode = allocatedExamCode
            ?? NamingPolicy.StableExamCode(
                examId,
                NamingRole);
        NamingPolicy.ValidateExamCode(AllocatedExamCode);
    }

    public string ExamId { get; }

    public int SeatNumber { get; }

    public SeatRole Role { get; }

    public SeatState State { get; }

    public long Version { get; }

    public int Attempt { get; }

    public int HighestAttemptIssued { get; }

    public PoolKey Pool { get; }

    public SeatResourceNames Resources { get; }

    public DateTimeOffset? NextActionAt { get; }

    public int LadderStep { get; }

    public FailureReason? FailureReason { get; }

    public int? BatchSequence { get; }

    public DateTimeOffset? StateEnteredAtUtc { get; }

    public IReadOnlyList<SeatResourceNames> PendingCleanup { get; }

    public IReadOnlyList<SeatCleanupIntent> CleanupIntents { get; }

    public IReadOnlyList<SeatAttemptRecord> AttemptHistory { get; }

    public SeatOperationPhase OperationPhase { get; }

    public int RetriesExecuted { get; }

    public FailureClassification? CurrentFailure { get; }

    public string? EquivalenceClass { get; }

    /// <summary>
    /// Opaque verwijzing naar een lopende externe bewerking.
    /// </summary>
    public string? OperationReference { get; }

    /// <summary>
    /// AVD-sessionhostobject-ID; leeg totdat de host is geregistreerd.
    /// </summary>
    public string? AvdSessionHostObjectId { get; }

    /// <summary>
    /// Entra-apparaatobject-ID voor verwijdering op object-ID.
    /// </summary>
    public string? IdentityObjectId { get; }

    /// <summary>
    /// Original role that owns the durable exam-code and resource naming.
    /// </summary>
    public SeatRole NamingRole { get; }

    /// <summary>
    /// Azure create outcome received durably but not yet processed.
    /// </summary>
    public FailureSignal? PendingCreateFailure { get; }

    /// <summary>
    /// Failed exam Seat for which this promoted buffer currently supplies
    /// coverage; used to resume a partial two-seat claim.
    /// </summary>
    public int? BufferPromotionForSeatNumber { get; }

    // Substep of the running VM; cleared on every state change that is not a host step.
    public HostProgress? Host { get; }

    /// <summary>
    /// Durable exam-code reservation selected before the first attempt and
    /// reused by every replacement.
    /// </summary>
    public string AllocatedExamCode { get; }

    public static Seat Planned(
        string examId,
        int seatNumber,
        SeatRole role,
        PoolKey pool,
        NamingPolicy? naming = null,
        int? batchSequence = null,
        DateTimeOffset? enteredAtUtc = null,
        string? equivalenceClass = null,
        string? allocatedExamCode = null)
    {
        var names = allocatedExamCode is null
            ? (naming ?? NamingPolicy.Default).For(
                examId,
                seatNumber,
                1,
                role)
            : (naming ?? NamingPolicy.Default).ForAllocatedCode(
                allocatedExamCode,
                seatNumber,
                1,
                role);
        return new Seat(
            examId,
            seatNumber,
            role,
            SeatState.Planned,
            1,
            1,
            pool,
            names,
            nextActionAt: null,
            batchSequence: batchSequence,
            stateEnteredAtUtc: enteredAtUtc,
            highestAttemptIssued: 1,
            equivalenceClass: equivalenceClass,
            allocatedExamCode:
                allocatedExamCode
                ?? NamingPolicy.StableExamCode(
                    examId,
                    role),
            namingRole: role);
    }

    private static bool RequiresFailureReason(SeatState state) =>
        state is SeatState.Degraded
            or SeatState.Failed
            or SeatState.Abandoned
            or SeatState.Cancelled;

    private static ReadOnlyCollection<SeatCleanupIntent> CopyCleanup(
        IEnumerable<SeatResourceNames>? resourceNames,
        IEnumerable<SeatCleanupIntent>? cleanupIntents)
    {
        var intents = cleanupIntents?.Select(intent =>
            intent ?? throw new ArgumentException(
                "Cleanup intents cannot contain null.",
                nameof(cleanupIntents)))
            .ToArray();
        if (intents is not null
            && resourceNames is not null
            && resourceNames.Any())
        {
            throw new ArgumentException(
                "Supply cleanup intents or resource names, not both.",
                nameof(cleanupIntents));
        }

        var copied = intents
            ?? resourceNames?.Select(name =>
                new SeatCleanupIntent(
                    name?.Pool is not null
                        ? name
                        : throw new ArgumentException(
                            "Cleanup resources must retain their pool.",
                            nameof(resourceNames))))
                .ToArray()
            ?? [];
        if (copied.Select(intent => intent.Resources.VmName)
            .Distinct(StringComparer.Ordinal)
            .Count() != copied.Length)
        {
            throw new ArgumentException(
                "Cleanup intents must have unique VM names.",
                nameof(cleanupIntents));
        }

        return Array.AsReadOnly(
            copied
                .OrderBy(intent => intent.Resources.Attempt)
                .ThenBy(
                    intent => intent.Resources.VmName,
                    StringComparer.Ordinal)
                .ToArray());
    }

    private static ReadOnlyCollection<SeatAttemptRecord> CopyAttempts(
        IEnumerable<SeatAttemptRecord>? values)
    {
        var copied = values?.Select(attempt =>
            attempt ?? throw new ArgumentException(
                "Attempt history cannot contain null.",
                nameof(values)))
            .ToArray() ?? [];
        if (copied.GroupBy(item => (
            item.Attempt,
            item.Pool.StableId,
            item.PoolFailureSequence))
            .Any(group => group.Count() > 1))
        {
            throw new ArgumentException(
                "Attempt history entries must be unique.",
                nameof(values));
        }

        return Array.AsReadOnly(copied);
    }

    private static void ValidateUtc(
        DateTimeOffset? value,
        string parameterName)
    {
        if (value is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException(
                "The time must be in UTC.",
                parameterName);
        }
    }

    private static string? NormalizeOptional(
        string? value,
        string parameterName)
    {
        if (value is null)
        {
            return null;
        }

        if (string.IsNullOrWhiteSpace(value))
        {
            throw new ArgumentException(
                "Optional identifiers cannot be whitespace.",
                parameterName);
        }

        return value.Trim();
    }
}

public static class SeatStateMachine
{
    private static readonly (SeatState From, SeatState To)[] Allowed =
    [
        (SeatState.Planned, SeatState.Creating),
        (SeatState.Planned, SeatState.Cancelled),
        (SeatState.Creating, SeatState.Provisioned),
        (SeatState.Creating, SeatState.Failed),
        (SeatState.Provisioned, SeatState.Registering),
        (SeatState.Provisioned, SeatState.Failed),
        (SeatState.Registering, SeatState.Probing),
        (SeatState.Registering, SeatState.Failed),
        (SeatState.Probing, SeatState.Ready),
        (SeatState.Probing, SeatState.Failed),
        (SeatState.Ready, SeatState.Degraded),
        (SeatState.Ready, SeatState.Releasing),
        (SeatState.Degraded, SeatState.Ready),
        (SeatState.Degraded, SeatState.Failed),
        (SeatState.Failed, SeatState.Planned),
        (SeatState.Failed, SeatState.Abandoned),
        (SeatState.Abandoned, SeatState.Releasing),
        (SeatState.Releasing, SeatState.Released),
    ];

    public static bool CanTransition(
        SeatState current,
        SeatState next) =>
        Allowed.Contains((current, next));

    public static Seat Transition(
        Seat seat,
        SeatState nextState,
        DateTimeOffset nowUtc,
        FailureReason? failureReason = null,
        DateTimeOffset? nextActionAtUtc = null,
        int? ladderStep = null,
        FailureClassification? failureClassification = null)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        if (!CanTransition(seat.State, nextState))
        {
            throw new InvalidOperationException(
                $"Seat transition {seat.State} -> {nextState} is not allowed.");
        }

        if (seat.Host is { } host
            && nextState is SeatState.Registering or SeatState.Probing or SeatState.Ready
            && !(nextState == SeatState.Ready && host.Step == HostStep.Probe))
        {
            throw new InvalidOperationException(
                $"A host in step {host.Step} reaches {nextState} only through its steps.");
        }

        if (seat.State == SeatState.Failed
            && nextState == SeatState.Planned)
        {
            return BeginNextAttempt(
                seat,
                seat.Pool,
                ladderStep ?? seat.LadderStep,
                nowUtc,
                nextActionAtUtc);
        }

        var reason = failureReason ?? (
            nextState is SeatState.Degraded
                or SeatState.Failed
                or SeatState.Abandoned
                or SeatState.Cancelled
                ? seat.FailureReason
                : null);
        if (nextState is SeatState.Degraded
                or SeatState.Failed
                or SeatState.Abandoned
                or SeatState.Cancelled
            && reason is null)
        {
            throw new ArgumentException(
                $"State {nextState} requires a failure reason.",
                nameof(failureReason));
        }

        var effectiveClassification = reason is null
            ? null
            : failureClassification
                ?? seat.CurrentFailure
                ?? FailureClassifier.Classify(reason.Value.ToString());
        var phase = nextState == SeatState.Creating
            ? SeatOperationPhase.BeforeCreate
            : SeatOperationPhase.None;
        // Releasing drops the current failure; the wave stop still needs a guest failure.
        var history = seat.State == SeatState.Abandoned
            && nextState == SeatState.Releasing
            && seat.CurrentFailure is { LifecycleClass: not null } guestFailure
                ? AppendAttempt(seat, guestFailure, seat.StateEnteredAtUtc)
                : null;
        return CopyWith(
            seat,
            state: nextState,
            nowUtc: nowUtc,
            nextActionAtUtc: nextActionAtUtc,
            ladderStep: ladderStep ?? seat.LadderStep,
            failureReason: reason,
            operationPhase: phase,
            failureClassification: effectiveClassification,
            attemptHistory: history,
            pendingCreateFailure: null,
            replacePendingCreateFailure: true);
    }

    // Moves a running host to its next step; the seat state follows the step.
    public static Seat EnterHostStep(
        Seat seat,
        HostStep step,
        DateTimeOffset nowUtc,
        DateTimeOffset stepDeadlineUtc,
        DateTimeOffset nextActionAtUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(stepDeadlineUtc, nameof(stepDeadlineUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        var current = seat.Host;
        if (!HostSteps.TryGetNextState(seat.State, current?.Step, step, out var nextState))
        {
            throw new InvalidOperationException(
                $"Host step {current?.Step.ToString() ?? "none"} -> {step} is not allowed in state {seat.State}.");
        }

        var restarting = step == HostStep.Restart;
        var bootGeneration = current?.BootGeneration ?? 0;
        if (restarting && bootGeneration >= HostProgress.MaximumRestarts)
        {
            throw new InvalidOperationException(
                $"An attempt allows {HostProgress.MaximumRestarts} restarts.");
        }

        var host = new HostProgress(
            step,
            current?.HostStartedAtUtc ?? nowUtc,
            nowUtc,
            stepDeadlineUtc,
            restarting ? bootGeneration + 1 : bootGeneration,
            restarting ? null : current?.BootTimeUtc,
            restarting ? current?.BootTimeUtc ?? current?.PreviousBootTimeUtc : current?.PreviousBootTimeUtc,
            restarting ? null : current?.RestartRequestedAtUtc);
        return CopyWith(
            seat,
            state: nextState,
            nowUtc: nextState == seat.State ? null : nowUtc,
            nextActionAtUtc: nextActionAtUtc,
            host: host);
    }

    // Time in which a step could not be read does not count against it.
    public static Seat DeferHostStepDeadline(Seat seat, DateTimeOffset stepDeadlineUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(stepDeadlineUtc, nameof(stepDeadlineUtc));
        var host = seat.Host
            ?? throw new InvalidOperationException("The seat has no host step.");
        return stepDeadlineUtc > host.StepDeadlineUtc
            ? CopyWith(seat, host: host.WithStepDeadline(stepDeadlineUtc))
            : seat;
    }

    // Stored before the call leaves. The number is per kind within the step.
    public static Seat PlanHostCall(
        Seat seat,
        HostCallKind kind,
        DateTimeOffset nowUtc,
        DateTimeOffset nextActionAtUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        var host = seat.Host
            ?? throw new InvalidOperationException("The seat has no host step.");
        if (!HostSteps.AllowsCall(host.Step, kind))
        {
            throw new InvalidOperationException(
                $"Host step {host.Step} has no {kind} call.");
        }

        var last = host.LastCall(kind);
        if (last is { State: HostCallState.Intended or HostCallState.Uncertain })
        {
            throw new InvalidOperationException(
                $"The {kind} call {last.Number} has no outcome yet; read what Azure has first.");
        }

        var call = new HostCall(kind, (last?.Number ?? 0) + 1, HostCallState.Intended, nowUtc);
        return CopyWith(
            seat,
            nextActionAtUtc: nextActionAtUtc,
            host: host.WithCalls(
                host.Calls.Append(call),
                kind == HostCallKind.Restart ? nowUtc : host.RestartRequestedAtUtc));
    }

    public static Seat RecordHostCall(
        Seat seat,
        HostCallKind kind,
        int number,
        HostCallState state,
        DateTimeOffset nextActionAtUtc,
        string? operationReference = null)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        var host = seat.Host
            ?? throw new InvalidOperationException("The seat has no host step.");
        var call = host.Calls.SingleOrDefault(item => item.Kind == kind && item.Number == number)
            ?? throw new InvalidOperationException($"The step has no {kind} call {number}.");
        var allowed = call.State switch
        {
            HostCallState.Intended => state != HostCallState.Intended,
            HostCallState.Uncertain => state is HostCallState.Accepted or HostCallState.Failed,
            HostCallState.Accepted => state == HostCallState.Failed,
            _ => false,
        };
        if (!allowed)
        {
            throw new InvalidOperationException(
                $"A host call cannot go from {call.State} to {state}.");
        }

        var updated = call with
        {
            State = state,
            OperationReference = operationReference ?? call.OperationReference,
        };
        return CopyWith(
            seat,
            nextActionAtUtc: nextActionAtUtc,
            host: host.WithCalls(
                host.Calls.Select(item => ReferenceEquals(item, call) ? updated : item),
                host.RestartRequestedAtUtc));
    }

    // The start of the current boot, taken from a report that was made in it.
    public static Seat RecordHostBoot(Seat seat, DateTimeOffset bootTimeUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(bootTimeUtc, nameof(bootTimeUtc));
        var host = seat.Host
            ?? throw new InvalidOperationException("The seat has no host step.");
        if (!host.IsNewBoot(bootTimeUtc)
            || (bootTimeUtc < host.BootTimeUtc && !host.IsSameBoot(bootTimeUtc)))
        {
            throw new InvalidOperationException("That report is from an earlier boot.");
        }

        return CopyWith(
            seat,
            nextActionAtUtc: seat.NextActionAt,
            host: host.WithBoot(bootTimeUtc));
    }

    public static Seat BeginNextAttempt(
        Seat seat,
        PoolKey targetPool,
        int ladderStep,
        DateTimeOffset nowUtc,
        DateTimeOffset? nextActionAtUtc = null,
        NamingPolicy? naming = null,
        string? allocatedExamCode = null)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(targetPool);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        if (seat.State != SeatState.Failed)
        {
            throw new InvalidOperationException(
                "A new attempt can only begin after the active attempt failed.");
        }

        var nextAttempt = checked(seat.HighestAttemptIssued + 1);
        if (nextAttempt > 9)
        {
            throw new InvalidOperationException(
                "No more than nine attempts can be issued for a seat.");
        }

        var policy = naming ?? NamingPolicy.Default;
        var effectiveCode = allocatedExamCode
            ?? seat.AllocatedExamCode;
        var names = policy.ForAllocatedCode(
            effectiveCode,
            seat.SeatNumber,
            nextAttempt,
            seat.NamingRole);
        var classification = seat.CurrentFailure
            ?? FailureClassifier.Classify(
                seat.FailureReason?.ToString());
        var cleanupPhase = classification.IsSameAttemptRetryAllowed
            ? CleanupPhase.UncertainOutcome
            : CleanupPhase.VmDeletePending;
        var cleanup = seat.CleanupIntents
            .Append(new SeatCleanupIntent(
                seat.Resources.InPool(seat.Pool),
                cleanupPhase,
                null,
                seat.IdentityObjectId,
                seat.AvdSessionHostObjectId,
                seat.OperationReference))
            .OrderBy(intent => intent.Resources.Attempt)
            .ThenBy(
                intent => intent.Resources.VmName,
                StringComparer.Ordinal)
            .ToArray();
        var history = AppendAttempt(seat, classification, seat.StateEnteredAtUtc);

        return new Seat(
            seat.ExamId,
            seat.SeatNumber,
            seat.Role,
            SeatState.Planned,
            checked(seat.Version + 1),
            nextAttempt,
            targetPool,
            names,
            nextActionAtUtc,
            ladderStep,
            failureReason: null,
            seat.BatchSequence,
            nowUtc,
            cleanupIntents: cleanup,
            attemptHistory: history,
            highestAttemptIssued: nextAttempt,
            equivalenceClass: seat.EquivalenceClass,
            allocatedExamCode: seat.AllocatedExamCode,
            namingRole: seat.NamingRole);
    }

    public static Seat Adopt(
        Seat seat,
        SeatState observedState,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        if (seat.State is SeatState.Ready
            or SeatState.Releasing
            or SeatState.Released
            or SeatState.Cancelled
            or SeatState.Abandoned
            or SeatState.Degraded)
        {
            throw new InvalidOperationException(
                "Adoption is allowed only for an active, non-cleanup attempt.");
        }

        if (observedState is not SeatState.Provisioned
            and not SeatState.Ready)
        {
            throw new ArgumentException(
                "An adoption target must be Provisioned or Ready.",
                nameof(observedState));
        }

        return CopyWith(
            seat,
            state: observedState,
            nowUtc: nowUtc,
            nextActionAtUtc: null,
            ladderStep: seat.LadderStep,
            failureReason: null,
            operationPhase: SeatOperationPhase.None,
            failureClassification: null,
            pendingCreateFailure: null,
            replacePendingCreateFailure: true);
    }

    public static Seat AdoptPreviousAttempt(
        Seat seat,
        SeatResourceNames resources,
        SeatState observedState,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(resources);
        RequireUtc(nowUtc, nameof(nowUtc));
        if (seat.State is SeatState.Ready
            or SeatState.Releasing
            or SeatState.Released
            or SeatState.Cancelled
            or SeatState.Abandoned)
        {
            throw new InvalidOperationException(
                "A previous-attempt adoption cannot displace a terminal or cleanup seat.");
        }

        if (!seat.PendingCleanup.Any(item =>
            item.SameResource(resources)))
        {
            throw new ArgumentException(
                "The resources are not pending cleanup.",
                nameof(resources));
        }

        if (resources.Pool is null)
        {
            throw new ArgumentException(
                "Late-success resources must retain their pool.",
                nameof(resources));
        }

        if (observedState is not SeatState.Provisioned
            and not SeatState.Ready)
        {
            throw new ArgumentException(
                "A previous-attempt adoption target must be Provisioned or Ready.",
                nameof(observedState));
        }

        var selected = seat.CleanupIntents.Single(intent =>
            intent.Resources.SameResource(resources));
        if (selected.Phase
            is CleanupPhase.VmDeleteSubmitted
            or CleanupPhase.IdentityDeletePending
            or CleanupPhase.IdentityDeleteSubmitted)
        {
            throw new InvalidOperationException(
                "A cleanup attempt cannot be adopted after deletion has progressed.");
        }

        var cleanup = seat.CleanupIntents
            .Where(intent => intent != selected)
            .ToList();
        var currentMayExist =
            seat.State != SeatState.Planned
                && seat.OperationPhase
                    is not SeatOperationPhase.BeforeCreate
            || seat.OperationReference is not null
            || seat.AvdSessionHostObjectId is not null
            || seat.IdentityObjectId is not null;
        if (currentMayExist
            && !seat.Resources.SameResource(resources))
        {
            cleanup.Add(new SeatCleanupIntent(
                seat.Resources.InPool(seat.Pool),
                CleanupPhase.VmDeletePending,
                null,
                seat.IdentityObjectId,
                seat.AvdSessionHostObjectId,
                seat.OperationReference));
        }

        return new Seat(
            seat.ExamId,
            seat.SeatNumber,
            seat.Role,
            observedState,
            checked(seat.Version + 1),
            resources.Attempt,
            resources.Pool,
            resources,
            nextActionAt: null,
            ladderStep: 0,
            failureReason: null,
            seat.BatchSequence,
            nowUtc,
            cleanupIntents: cleanup,
            attemptHistory: seat.AttemptHistory.Where(item =>
                item.Attempt != resources.Attempt
                || item.Pool != resources.Pool),
            highestAttemptIssued: seat.HighestAttemptIssued,
            operationPhase: SeatOperationPhase.None,
            equivalenceClass: seat.EquivalenceClass,
            avdSessionHostObjectId:
                selected.AvdSessionHostObjectId,
            operationReference: selected.OperationReference,
            identityObjectId: selected.IdentityObjectId,
            allocatedExamCode: seat.AllocatedExamCode,
            namingRole: seat.NamingRole,
            bufferPromotionForSeatNumber:
                seat.BufferPromotionForSeatNumber);
    }

    /// <summary>Stelt de vervanging van een Degraded host uit; de rest van de plaats blijft gelijk.</summary>
    public static Seat PostponeReplacement(
        Seat seat,
        DateTimeOffset nextActionAtUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        if (seat.State != SeatState.Degraded)
        {
            throw new InvalidOperationException(
                "Only a Degraded host can postpone its replacement.");
        }

        return CopyWith(seat, nextActionAtUtc: nextActionAtUtc);
    }

    public static Seat WithOperationPhase(
        Seat seat,
        SeatOperationPhase phase,
        DateTimeOffset nowUtc,
        DateTimeOffset? nextActionAtUtc = null)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        return CopyWith(
            seat,
            nowUtc: nowUtc,
            nextActionAtUtc: nextActionAtUtc,
            operationPhase: phase);
    }

    public static Seat ScheduleRetry(
        Seat seat,
        FailureClassification classification,
        DateTimeOffset nowUtc,
        DateTimeOffset nextActionAtUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(classification);
        if (!classification.IsSameAttemptRetryAllowed)
        {
            throw new ArgumentException(
                "The classification does not permit a same-attempt retry.",
                nameof(classification));
        }

        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        return CopyWith(
            seat,
            nowUtc: nowUtc,
            nextActionAtUtc: nextActionAtUtc,
            ladderStep: 1,
            operationPhase: SeatOperationPhase.RetryScheduled,
            pendingCreateFailure: null,
            replacePendingCreateFailure: true,
            attemptHistory: AppendAttempt(seat, classification, nowUtc));
    }

    public static Seat MarkRetryExecuted(
        Seat seat,
        DateTimeOffset nowUtc,
        DateTimeOffset nextActionAtUtc) =>
        CopyWith(
            seat,
            nowUtc: nowUtc,
            nextActionAtUtc: nextActionAtUtc,
            operationPhase: SeatOperationPhase.CreateSubmitted,
            retriesExecuted: checked(seat.RetriesExecuted + 1));

    public static Seat RecordCreateResponse(
        Seat seat,
        DateTimeOffset nowUtc,
        DateTimeOffset nextActionAtUtc,
        FailureSignal? failure,
        string? operationReference = null)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        if (seat.State != SeatState.Creating)
        {
            throw new InvalidOperationException(
                "A create response can only be recorded for a Creating seat.");
        }

        var isRetry =
            seat.OperationPhase == SeatOperationPhase.RetryScheduled;
        return CopyWith(
            seat,
            nowUtc: nowUtc,
            nextActionAtUtc: nextActionAtUtc,
            operationPhase: SeatOperationPhase.CreateSubmitted,
            retriesExecuted: isRetry
                ? checked(seat.RetriesExecuted + 1)
                : seat.RetriesExecuted,
            operationReference:
                operationReference ?? seat.OperationReference,
            pendingCreateFailure: failure,
            replacePendingCreateFailure: true);
    }

    public static Seat WithRuntimeReferences(
        Seat seat,
        DateTimeOffset nowUtc,
        string? operationReference = null,
        string? avdSessionHostObjectId = null,
        string? identityObjectId = null)
    {
        ArgumentNullException.ThrowIfNull(seat);
        RequireUtc(nowUtc, nameof(nowUtc));
        var effectiveOperation = NormalizeRuntimeReference(
            operationReference,
            seat.OperationReference);
        var effectiveAvd = NormalizeRuntimeReference(
            avdSessionHostObjectId,
            seat.AvdSessionHostObjectId);
        var effectiveIdentity = NormalizeRuntimeReference(
            identityObjectId,
            seat.IdentityObjectId);
        if (effectiveOperation == seat.OperationReference
            && effectiveAvd == seat.AvdSessionHostObjectId
            && effectiveIdentity == seat.IdentityObjectId)
        {
            return seat;
        }

        return CopyWith(
            seat,
            nextActionAtUtc: seat.NextActionAt,
            operationReference: effectiveOperation,
            avdSessionHostObjectId: effectiveAvd,
            identityObjectId: effectiveIdentity);
    }

    internal static Seat WithObservedRuntimeReferences(
        Seat seat,
        DateTimeOffset nowUtc,
        string? avdSessionHostObjectId,
        string? identityObjectId,
        IReadOnlyDictionary<string, string> cleanupIdentityObjectIds)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(
            cleanupIdentityObjectIds);
        RequireUtc(nowUtc, nameof(nowUtc));
        var changed = false;
        var cleanup = seat.CleanupIntents
            .Select(intent =>
            {
                if (intent.IdentityObjectId is not null
                    || !cleanupIdentityObjectIds.TryGetValue(
                        intent.Resources.VmName,
                        out var observed))
                {
                    return intent;
                }

                changed = true;
                return new SeatCleanupIntent(
                    intent.Resources,
                    intent.Phase,
                    intent.NextActionAtUtc,
                    observed,
                    intent.AvdSessionHostObjectId,
                    intent.OperationReference);
            })
            .ToArray();
        var effectiveOperation = seat.OperationReference;
        var effectiveAvd = NormalizeRuntimeReference(
            avdSessionHostObjectId,
            seat.AvdSessionHostObjectId);
        var effectiveIdentity = NormalizeRuntimeReference(
            identityObjectId,
            seat.IdentityObjectId);
        changed |= effectiveAvd != seat.AvdSessionHostObjectId
            || effectiveIdentity != seat.IdentityObjectId;
        if (!changed)
        {
            return seat;
        }

        return CopyWith(
            seat,
            nextActionAtUtc: seat.NextActionAt,
            cleanupIntents: cleanup,
            operationReference: effectiveOperation,
            avdSessionHostObjectId: effectiveAvd,
            identityObjectId: effectiveIdentity);
    }

    public static Seat RelocatePlanned(
        Seat seat,
        PoolKey pool,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(pool);
        RequireUtc(nowUtc, nameof(nowUtc));
        if (seat.State != SeatState.Planned)
        {
            throw new InvalidOperationException(
                "Only an unstarted Planned seat can move to another region.");
        }

        if (seat.Pool == pool)
        {
            return seat;
        }

        var copy = new Seat(
            seat.ExamId,
            seat.SeatNumber,
            seat.Role,
            seat.State,
            checked(seat.Version + 1),
            seat.Attempt,
            pool,
            seat.Resources,
            seat.NextActionAt,
            seat.LadderStep,
            seat.FailureReason,
            seat.BatchSequence,
            nowUtc,
            cleanupIntents: seat.CleanupIntents,
            attemptHistory: seat.AttemptHistory,
            highestAttemptIssued: seat.HighestAttemptIssued,
            operationPhase: seat.OperationPhase,
            retriesExecuted: seat.RetriesExecuted,
            failureClassification: seat.CurrentFailure,
            equivalenceClass: seat.EquivalenceClass,
            operationReference: seat.OperationReference,
            avdSessionHostObjectId: seat.AvdSessionHostObjectId,
            identityObjectId: seat.IdentityObjectId,
            allocatedExamCode: seat.AllocatedExamCode,
            pendingCreateFailure: seat.PendingCreateFailure,
            namingRole: seat.NamingRole,
            bufferPromotionForSeatNumber:
                seat.BufferPromotionForSeatNumber);
        return copy;
    }

    public static Seat MarkVmDeleteSubmitted(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc,
        DateTimeOffset? nextActionAtUtc = null) =>
        ReplaceCleanup(
            seat,
            resources,
            CleanupPhase.VmDeleteSubmitted,
            nowUtc,
            nextActionAtUtc);

    public static Seat ConfirmCleanupOutcome(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc) =>
        ReplaceCleanup(
            seat,
            resources,
            CleanupPhase.VmDeletePending,
            nowUtc,
            null);

    public static Seat ConfirmVmDeleted(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc) =>
        ReplaceCleanup(
            seat,
            resources,
            CleanupPhase.IdentityDeletePending,
            nowUtc,
            null);

    public static Seat MarkIdentityDeleteSubmitted(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc,
        DateTimeOffset? nextActionAtUtc = null) =>
        ReplaceCleanup(
            seat,
            resources,
            CleanupPhase.IdentityDeleteSubmitted,
            nowUtc,
            nextActionAtUtc);

    public static Seat ConfirmIdentityDeleted(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc) =>
        CompleteCleanup(seat, resources, nowUtc);

    /// <summary>
    /// Finishes the cleanup without any identity deletion. The reconcile
    /// event records that the device, if any, is still there.
    /// </summary>
    public static Seat LeaveIdentityCleanupToPerson(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc) =>
        CompleteCleanup(seat, resources, nowUtc);

    private static Seat CompleteCleanup(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(resources);
        RequireUtc(nowUtc, nameof(nowUtc));
        var intent = seat.CleanupIntents.SingleOrDefault(item =>
            item.Resources.SameResource(resources));
        if (intent is null)
        {
            throw new ArgumentException(
                "The cleanup resource is not pending.",
                nameof(resources));
        }

        if (intent.Phase is not CleanupPhase.IdentityDeletePending
            and not CleanupPhase.IdentityDeleteSubmitted)
        {
            throw new InvalidOperationException(
                "VM deletion must be confirmed before identity cleanup.");
        }

        var remaining = seat.CleanupIntents
            .Where(item =>
                !item.Resources.SameResource(resources))
            .ToArray();
        var confirmed = CopyWith(
            seat,
            nextActionAtUtc: seat.NextActionAt,
            cleanupIntents: remaining);
        return confirmed.State == SeatState.Releasing
            && remaining.Length == 0
            ? Transition(
                confirmed,
                SeatState.Released,
                nowUtc)
            : confirmed;
    }

    public static Seat ClearOldAttemptCleanup(
        Seat seat,
        SeatResourceNames resources,
        DateTimeOffset nowUtc) =>
        ConfirmIdentityDeleted(seat, resources, nowUtc);

    public static Seat QueueCurrentAttemptCleanup(
        Seat seat,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        if (seat.State is not SeatState.Abandoned
            and not SeatState.Releasing)
        {
            throw new InvalidOperationException(
                "Only Abandoned or Releasing seats may enqueue current cleanup.");
        }

        if (seat.CleanupIntents.Any(intent =>
            intent.Resources.SameResource(seat.Resources)))
        {
            return seat;
        }

        return CopyWith(
            seat,
            nextActionAtUtc: seat.NextActionAt,
            cleanupIntents: seat.CleanupIntents.Append(
                new SeatCleanupIntent(
                    seat.Resources.InPool(seat.Pool),
                    CleanupPhase.VmDeletePending,
                    null,
                    seat.IdentityObjectId,
                    seat.AvdSessionHostObjectId,
                    seat.OperationReference)));
    }

    private static Seat ReplaceCleanup(
        Seat seat,
        SeatResourceNames resources,
        CleanupPhase phase,
        DateTimeOffset nowUtc,
        DateTimeOffset? nextActionAtUtc)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(resources);
        RequireUtc(nowUtc, nameof(nowUtc));
        RequireUtc(nextActionAtUtc, nameof(nextActionAtUtc));
        var intent = seat.CleanupIntents.SingleOrDefault(item =>
            item.Resources.SameResource(resources));
        if (intent is null)
        {
            throw new ArgumentException(
                "The cleanup resource is not pending.",
                nameof(resources));
        }

        return CopyWith(
            seat,
            nextActionAtUtc: seat.NextActionAt,
            cleanupIntents: seat.CleanupIntents.Select(item =>
                item == intent
                    ? new SeatCleanupIntent(
                        item.Resources,
                        phase,
                        nextActionAtUtc,
                        item.IdentityObjectId,
                        item.AvdSessionHostObjectId,
                        item.OperationReference)
                    : item));
    }

    private static string? NormalizeRuntimeReference(
        string? candidate,
        string? current)
    {
        if (candidate is null)
        {
            return current;
        }

        if (string.IsNullOrWhiteSpace(candidate))
        {
            throw new ArgumentException(
                "Runtime references cannot be whitespace.");
        }

        return candidate.Trim();
    }

    private static SeatAttemptRecord[] AppendAttempt(
        Seat seat,
        FailureClassification classification,
        DateTimeOffset? failedAtUtc) =>
    [
        .. seat.AttemptHistory,
        new SeatAttemptRecord(
            seat.Attempt,
            seat.Pool,
            classification.Reason,
            classification.Kind,
            seat.AttemptHistory
                .Where(item =>
                    item.Attempt == seat.Attempt
                    && item.Pool == seat.Pool)
                .Select(item => item.PoolFailureSequence)
                .DefaultIfEmpty(-1)
                .Max() + 1,
            classification,
            failedAtUtc),
    ];

    private static Seat CopyWith(
        Seat seat,
        SeatState? state = null,
        DateTimeOffset? nowUtc = null,
        DateTimeOffset? nextActionAtUtc = null,
        int? ladderStep = null,
        FailureReason? failureReason = null,
        SeatOperationPhase? operationPhase = null,
        int? retriesExecuted = null,
        FailureClassification? failureClassification = null,
        IEnumerable<SeatCleanupIntent>? cleanupIntents = null,
        IEnumerable<SeatAttemptRecord>? attemptHistory = null,
        string? operationReference = null,
        string? avdSessionHostObjectId = null,
        string? identityObjectId = null,
        FailureSignal? pendingCreateFailure = null,
        bool replacePendingCreateFailure = false,
        HostProgress? host = null)
    {
        var effectiveState = state ?? seat.State;
        var effectiveReason = failureReason;
        if (effectiveReason is null
            && effectiveState is SeatState.Degraded
                or SeatState.Failed
                or SeatState.Abandoned
                or SeatState.Cancelled)
        {
            effectiveReason = seat.FailureReason;
        }

        var effectiveClassification = failureClassification;
        if (effectiveClassification is null
            && effectiveState is SeatState.Degraded
                or SeatState.Failed
                or SeatState.Abandoned
                or SeatState.Cancelled)
        {
            effectiveClassification = seat.CurrentFailure;
        }

        return new Seat(
            seat.ExamId,
            seat.SeatNumber,
            seat.Role,
            effectiveState,
            checked(seat.Version + 1),
            seat.Attempt,
            seat.Pool,
            seat.Resources,
            nextActionAtUtc,
            ladderStep ?? seat.LadderStep,
            effectiveReason,
            seat.BatchSequence,
            nowUtc ?? seat.StateEnteredAtUtc,
            cleanupIntents: cleanupIntents ?? seat.CleanupIntents,
            attemptHistory: attemptHistory ?? seat.AttemptHistory,
            highestAttemptIssued: seat.HighestAttemptIssued,
            operationPhase: operationPhase ?? seat.OperationPhase,
            retriesExecuted: retriesExecuted ?? seat.RetriesExecuted,
            failureClassification: effectiveClassification,
            equivalenceClass: seat.EquivalenceClass,
            operationReference:
                operationReference ?? seat.OperationReference,
            avdSessionHostObjectId:
                avdSessionHostObjectId
                ?? seat.AvdSessionHostObjectId,
            identityObjectId:
                identityObjectId ?? seat.IdentityObjectId,
            allocatedExamCode: seat.AllocatedExamCode,
            pendingCreateFailure: replacePendingCreateFailure
                ? pendingCreateFailure
                : seat.PendingCreateFailure,
            namingRole: seat.NamingRole,
            bufferPromotionForSeatNumber:
                seat.BufferPromotionForSeatNumber,
            host: host ?? (effectiveState == seat.State ? seat.Host : null));
    }

    private static void RequireUtc(
        DateTimeOffset value,
        string parameterName)
    {
        if (value.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The time must be in UTC.",
                parameterName);
        }
    }

    private static void RequireUtc(
        DateTimeOffset? value,
        string parameterName)
    {
        if (value is { } time)
        {
            RequireUtc(time, parameterName);
        }
    }
}
