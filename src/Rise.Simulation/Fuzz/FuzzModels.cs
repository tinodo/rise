using Rise.Core;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed class SimulatedCrash : Exception
{
    public SimulatedCrash(string point)
        : base($"Simulated crash at {point}.")
    {
        Point = point;
    }

    public string Point { get; }
}

public enum FuzzInvariant
{
    AttemptIdentity = 1,
    ReadyVmPreservation = 2,
    CreationBound = 3,
    NoUnexpectedException = 4,
    QuiescentCompletion = 5,
    DefinitivePoolRejection = 6,
    GovernorPrevents429 = 7,
    DeterministicTrace = 8,
    TickBudget = 9,
}

public enum FuzzCallKind
{
    StoreLoad,
    StoreDue,
    StoreClaim,
    StoreDecision,
    CapacityGet,
    ComputeCreate,
    ComputeObserve,
    ComputeOperationObserve,
    ComputeDelete,
    AvdObserve,
    ProbeObserve,
    IdentityObserve,
    IdentityDelete,
    EventWrite,
    ClockRead,
}

public enum FuzzFaultKind
{
    None,
    Slow,
    LateSuccessTimeout,
    Throttle,
    ServerError,
    QuotaExhausted,
    SkuNotAvailable,
    PolicyDenied,
    AllocationFailed,
    ZonalAllocationFailed,
}

public sealed record FuzzFaultProfile(
    double Slow,
    double LateSuccessTimeout,
    double Throttle,
    double ServerError,
    double QuotaExhausted,
    double SkuNotAvailable,
    double PolicyDenied,
    double AllocationFailed,
    double ZonalAllocationFailed)
{
    public static FuzzFaultProfile None { get; } = new(
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0);

    public double Total =>
        Slow
        + LateSuccessTimeout
        + Throttle
        + ServerError
        + QuotaExhausted
        + SkuNotAvailable
        + PolicyDenied
        + AllocationFailed
        + ZonalAllocationFailed;
}

public sealed record FuzzPoolDynamics(
    DateTimeOffset? EntitlementRevokedAtUtc,
    DateTimeOffset? QuotaReducedAtUtc,
    long ReducedQuotaVCpus,
    DateTimeOffset? PolicyDeniedAtUtc,
    int? QuotaExhaustedAfterCreates = null);

public sealed record FuzzRegionOutage(
    string Region,
    DateTimeOffset StartsAtUtc,
    DateTimeOffset EndsAtUtc);

public sealed record FuzzFaultPlan(
    IReadOnlyDictionary<string, FuzzFaultProfile> Profiles,
    IReadOnlyDictionary<string, FuzzPoolDynamics> PoolDynamics,
    IReadOnlyList<FuzzRegionOutage> RegionOutages,
    int CrashBudget);

public sealed record FuzzGeneratedScenario(
    SimulationScenario Scenario,
    FuzzFaultPlan Faults,
    int MainTicks,
    int QuietTicks,
    int CrashProbability);

public sealed record FuzzTraceEntry(
    int Tick,
    DateTimeOffset AtUtc,
    string Category,
    string Detail);

public sealed record FuzzViolation(
    FuzzInvariant Invariant,
    string Detail,
    DateTimeOffset AtUtc);

public sealed record FuzzInvariantSummary(
    FuzzInvariant Invariant,
    long Violations,
    IReadOnlyList<long> FirstFailingSeeds);

public sealed record FuzzFaultClassExample(
    long Seed,
    long RequiredPlaces,
    int PlacesPerHost,
    int PoolCount,
    int CrashCount,
    string TraceHash,
    IReadOnlyList<FuzzTraceEntry> Trace);

public sealed record FuzzFaultClassSummary(
    string Code,
    FuzzInvariant Invariant,
    string Name,
    string Description,
    long Violations,
    int SeedCount,
    double Share,
    IReadOnlyList<long> FirstFailingSeeds,
    FuzzFaultClassExample Example,
    string CoreHypothesis);

public sealed record FuzzSeedReport
{
    public FuzzSeedReport(
        long seed,
        FuzzGeneratedScenario scenario,
        string traceHash,
        IEnumerable<FuzzViolation> violations,
        IEnumerable<FuzzTraceEntry> trace,
        long readyAtEnd,
        long activeVmCount,
        long distinctAttemptCount,
        long crashCount,
        long injected429Count,
        long natural429Count,
        bool completedDeterminismCheck)
    {
        Seed = seed;
        Scenario = scenario;
        TraceHash = traceHash;
        Violations = Array.AsReadOnly(
            violations
                .OrderBy(item => item.Invariant)
                .ThenBy(item => item.AtUtc)
                .ThenBy(item => item.Detail, StringComparer.Ordinal)
                .ToArray());
        Trace = Array.AsReadOnly(
            trace
                .OrderBy(item => item.Tick)
                .ThenBy(item => item.AtUtc)
                .ThenBy(item => item.Category, StringComparer.Ordinal)
                .ThenBy(item => item.Detail, StringComparer.Ordinal)
                .ToArray());
        ReadyAtEnd = readyAtEnd;
        ActiveVmCount = activeVmCount;
        DistinctAttemptCount = distinctAttemptCount;
        CrashCount = crashCount;
        Injected429Count = injected429Count;
        Natural429Count = natural429Count;
        CompletedDeterminismCheck =
            completedDeterminismCheck;
    }

    public long Seed { get; }

    public FuzzGeneratedScenario Scenario { get; }

    public string TraceHash { get; }

    public IReadOnlyList<FuzzViolation> Violations { get; }

    public IReadOnlyList<FuzzTraceEntry> Trace { get; }

    public long ReadyAtEnd { get; }

    public long ActiveVmCount { get; }

    public long DistinctAttemptCount { get; }

    public long CrashCount { get; }

    public long Injected429Count { get; }

    public long Natural429Count { get; }

    public bool CompletedDeterminismCheck { get; }
}

public sealed record FuzzBatchReport
{
    public FuzzBatchReport(
        long seedStart,
        long seedCount,
        IEnumerable<FuzzSeedReport> runs)
    {
        ArgumentNullException.ThrowIfNull(runs);
        var reports = runs
            .OrderBy(report => report.Seed)
            .ToArray();
        if (reports.Length == 0)
        {
            throw new ArgumentException(
                "At least one fuzz seed is required.",
                nameof(runs));
        }

        SeedStart = seedStart;
        SeedCount = seedCount;
        Runs = reports;
        Invariants = Enum.GetValues<FuzzInvariant>()
            .Select(invariant =>
            {
                var failed = reports
                    .Where(report => report.Violations.Any(
                        violation =>
                            violation.Invariant == invariant))
                    .Take(20)
                    .Select(report => report.Seed)
                    .ToArray();
                return new FuzzInvariantSummary(
                    invariant,
                    reports.Sum(report =>
                        report.Violations.LongCount(
                            violation =>
                                violation.Invariant == invariant)),
                    failed);
            })
            .ToArray();
        FailingSeeds = reports
            .Where(report => report.Violations.Count > 0)
            .Take(20)
            .Select(report => report.Seed)
            .ToArray();
        TraceSamples = reports
            .Where(report => report.Violations.Count > 0)
            .Take(3)
            .ToArray();
        FaultClasses = FuzzFaultClassifier
            .Classify(reports);
    }

    public long SeedStart { get; }

    public long SeedCount { get; }

    public IReadOnlyList<FuzzSeedReport> Runs { get; }

    public IReadOnlyList<FuzzInvariantSummary> Invariants { get; }

    public IReadOnlyList<long> FailingSeeds { get; }

    public IReadOnlyList<FuzzSeedReport> TraceSamples { get; }

    public IReadOnlyList<FuzzFaultClassSummary> FaultClasses { get; }

    public long TotalViolations =>
        Invariants.Sum(item => item.Violations);
}

public sealed record SimulatedVmSnapshot(
    int SeatNumber,
    int Attempt,
    string VmName,
    string Pool,
    bool Operational);
