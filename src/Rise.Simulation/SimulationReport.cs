using Rise.Core;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed record ReadyPoint(
    DateTimeOffset AtUtc,
    long Ready);

public sealed record CallCount(
    GovernorCallKind Kind,
    long Count);

public sealed record GovernorBucketReport(
    string SubscriptionId,
    string Region,
    GovernorCallKind Kind,
    double AvailableTokens,
    double CapacityTokens,
    DateTimeOffset UpdatedAtUtc,
    DateTimeOffset? RetryAfterUtc)
{
    public double OccupiedFraction =>
        CapacityTokens <= 0
            ? 0
            : Math.Clamp(
                (CapacityTokens - AvailableTokens) / CapacityTokens,
                0,
                1);
}

public sealed record SimulationStateCount(
    SeatState State,
    SeatOperationPhase Phase,
    long Count);

public sealed record SimulationSeatIdentity(
    int SeatNumber,
    SeatRole Role,
    SeatState State,
    int Attempt,
    int HighestAttemptIssued,
    string VmName,
    string Pool);

public sealed record SimulationHumanNotification
{
    public SimulationHumanNotification(
        DateTimeOffset atUtc,
        HumanNotification notification)
    {
        ArgumentNullException.ThrowIfNull(notification);
        AtUtc = atUtc;
        ReasonCode = notification.ReasonCode;
        Options = Array.AsReadOnly(
            notification.Options
                .OrderBy(option => option.Code, StringComparer.Ordinal)
                .ToArray());
        EstimatedAdditionalCostUsd =
            notification.EstimatedAdditionalCostUsd;
        RemainingTime = notification.RemainingTime;
        CurrentSuccessProbability =
            notification.CurrentSuccessProbability;
        ThresholdProbability =
            notification.ThresholdProbability;
    }

    public DateTimeOffset AtUtc { get; }

    public string ReasonCode { get; }

    public IReadOnlyList<HumanRecoveryOption> Options { get; }

    public decimal? EstimatedAdditionalCostUsd { get; }

    public TimeSpan RemainingTime { get; }

    public double? CurrentSuccessProbability { get; }

    public double? ThresholdProbability { get; }
}

public sealed record LadderUse(
    int Step,
    long Count);

public sealed record SimulationReport
{
    public SimulationReport(
        string scenario,
        long seed,
        DateTimeOffset startedAtUtc,
        DateTimeOffset deadlineUtc,
        long requiredReady,
        long readyAtDeadline,
        DateTimeOffset? readyReachedAtUtc,
        IEnumerable<ReadyPoint> readyPerMinute,
        IEnumerable<LadderUse> ladderSteps,
        long attempts,
        IEnumerable<CallCount> callsByKind,
        IEnumerable<GovernorBucketReport> governorBuckets,
        long throttleCount,
        long existingVmCount,
        long duplicateVmCount,
        decimal vmHours,
        decimal costUsd,
        IEnumerable<ReconcileEvent> events,
        bool planFeasible,
        IReadOnlyList<string> planWarnings,
        IEnumerable<SimulationStateCount>? finalStateCounts = null,
        DateTimeOffset? runnerRestartAtUtc = null,
        IEnumerable<SimulationSeatIdentity>? finalSeats = null,
        IEnumerable<SimulatedAttemptIdentity>? attemptsIssued = null,
        long readyVmDeleteCount = 0,
        IEnumerable<SimulationHumanNotification>? humanNotifications =
            null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(scenario);
        Scenario = scenario.Trim();
        Seed = seed;
        StartedAtUtc = startedAtUtc;
        DeadlineUtc = deadlineUtc;
        RequiredReady = requiredReady;
        ReadyAtDeadline = readyAtDeadline;
        ReadyReachedAtUtc = readyReachedAtUtc;
        ReadyPerMinute = Array.AsReadOnly(
            (readyPerMinute ?? [])
                .OrderBy(point => point.AtUtc)
                .ToArray());
        LadderSteps = Array.AsReadOnly(
            (ladderSteps ?? [])
                .OrderBy(use => use.Step)
                .ToArray());
        Attempts = attempts;
        CallsByKind = Array.AsReadOnly(
            (callsByKind ?? [])
                .OrderBy(call => call.Kind)
                .ToArray());
        GovernorBuckets = Array.AsReadOnly(
            (governorBuckets ?? [])
                .OrderBy(bucket => bucket.SubscriptionId, StringComparer.Ordinal)
                .ThenBy(bucket => bucket.Region, StringComparer.Ordinal)
                .ThenBy(bucket => bucket.Kind)
                .ToArray());
        ThrottleCount = throttleCount;
        ExistingVmCount = existingVmCount;
        DuplicateVmCount = duplicateVmCount;
        VmHours = vmHours;
        CostUsd = costUsd;
        Events = Array.AsReadOnly(
            (events ?? [])
                .OrderBy(@event => @event.AtUtc)
                .ThenBy(@event => @event.SeatNumber ?? 0)
                .ThenBy(@event => @event.Action)
                .ThenBy(@event => @event.SeatVersion ?? 0)
                .ThenBy(
                    @event => @event.RuleOrParameter,
                    StringComparer.Ordinal)
                .ToArray());
        PlanFeasible = planFeasible;
        PlanWarnings = Array.AsReadOnly(
            (planWarnings ?? [])
                .OrderBy(item => item, StringComparer.Ordinal)
                .ToArray());
        FinalStateCounts = Array.AsReadOnly(
            (finalStateCounts ?? [])
                .OrderBy(item => item.State)
                .ThenBy(item => item.Phase)
                .ToArray());
        RunnerRestartAtUtc = runnerRestartAtUtc;
        FinalSeats = Array.AsReadOnly(
            (finalSeats ?? [])
                .OrderBy(seat => seat.SeatNumber)
                .ThenBy(seat => seat.Attempt)
                .ThenBy(seat => seat.VmName, StringComparer.Ordinal)
                .ToArray());
        AttemptsIssued = Array.AsReadOnly(
            (attemptsIssued ?? [])
                .OrderBy(attempt => attempt.SeatNumber)
                .ThenBy(attempt => attempt.Attempt)
                .ThenBy(
                    attempt => attempt.VmName,
                    StringComparer.Ordinal)
                .ToArray());
        ReadyVmDeleteCount = readyVmDeleteCount;
        HumanNotifications = Array.AsReadOnly(
            (humanNotifications ?? [])
                .OrderBy(notification => notification.AtUtc)
                .ThenBy(
                    notification => notification.ReasonCode,
                    StringComparer.Ordinal)
                .ToArray());
    }

    public string Scenario { get; }

    public long Seed { get; }

    public DateTimeOffset StartedAtUtc { get; }

    public DateTimeOffset DeadlineUtc { get; }

    public long RequiredReady { get; }

    public long ReadyAtDeadline { get; }

    public bool MetDeadline => ReadyAtDeadline >= RequiredReady;

    public DateTimeOffset? ReadyReachedAtUtc { get; }

    public double? SecondsToReady =>
        ReadyReachedAtUtc is { } reached
            ? (reached - StartedAtUtc).TotalSeconds
            : null;

    public IReadOnlyList<ReadyPoint> ReadyPerMinute { get; }

    public IReadOnlyList<LadderUse> LadderSteps { get; }

    public long Attempts { get; }

    public IReadOnlyList<CallCount> CallsByKind { get; }

    public IReadOnlyList<GovernorBucketReport> GovernorBuckets { get; }

    public long ThrottleCount { get; }

    public long ExistingVmCount { get; }

    public long DuplicateVmCount { get; }

    public decimal VmHours { get; }

    public decimal CostUsd { get; }

    public IReadOnlyList<ReconcileEvent> Events { get; }

    public bool PlanFeasible { get; }

    public IReadOnlyList<string> PlanWarnings { get; }

    public IReadOnlyList<SimulationStateCount> FinalStateCounts { get; }

    public DateTimeOffset? RunnerRestartAtUtc { get; }

    public IReadOnlyList<SimulationSeatIdentity> FinalSeats { get; }

    public IReadOnlyList<SimulatedAttemptIdentity> AttemptsIssued { get; }

    public long ReadyVmDeleteCount { get; }

    public IReadOnlyList<SimulationHumanNotification> HumanNotifications
    { get; }
}

public sealed record PercentileTime(
    string Name,
    double? Seconds);

public sealed record SimulationBatchReport
{
    public SimulationBatchReport(
        string scenario,
        IEnumerable<SimulationReport> reports)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(scenario);
        ArgumentNullException.ThrowIfNull(reports);
        var runs = reports.ToArray();
        if (runs.Length == 0)
        {
            throw new ArgumentException(
                "At least one simulation report is required.",
                nameof(reports));
        }

        Scenario = scenario.Trim();
        SeedCount = runs.Length;
        DeadlineSuccessFraction =
            (double)runs.Count(report => report.MetDeadline) / runs.Length;
        var readyTimes = runs
            .Where(report => report.ReadyReachedAtUtc is not null)
            .Select(report => report.SecondsToReady!.Value)
            .Order()
            .ToArray();
        Percentiles =
        [
            new("p50", Percentile(readyTimes, 0.50)),
            new("p95", Percentile(readyTimes, 0.95)),
            new("p99", Percentile(readyTimes, 0.99)),
        ];
        LadderSteps = runs
            .SelectMany(report => report.LadderSteps)
            .GroupBy(use => use.Step)
            .OrderBy(group => group.Key)
            .Select(group => new LadderUse(
                group.Key,
                group.Sum(item => item.Count)))
            .ToArray();
        DuplicateVmCount = runs.Sum(report => report.DuplicateVmCount);
        ThrottleCount = runs.Sum(report => report.ThrottleCount);
        LowestReadyAtDeadline = runs.Min(report => report.ReadyAtDeadline);
        WaveStopRuns = runs.Count(
            report => report.HumanNotifications.Any(
                notification => notification.ReasonCode.Contains(
                    "wave stop",
                    StringComparison.Ordinal)));
        Reports = runs;
    }

    public string Scenario { get; }

    public int SeedCount { get; }

    public double DeadlineSuccessFraction { get; }

    public IReadOnlyList<PercentileTime> Percentiles { get; }

    public IReadOnlyList<LadderUse> LadderSteps { get; }

    public long DuplicateVmCount { get; }

    public long ThrottleCount { get; }

    public long LowestReadyAtDeadline { get; }

    public int WaveStopRuns { get; }

    public IReadOnlyList<SimulationReport> Reports { get; }

    private static double? Percentile(
        IReadOnlyList<double> values,
        double quantile)
    {
        if (values.Count == 0)
        {
            return null;
        }

        var index = (int)Math.Ceiling(
            quantile * values.Count) - 1;
        return values[Math.Clamp(index, 0, values.Count - 1)];
    }
}
