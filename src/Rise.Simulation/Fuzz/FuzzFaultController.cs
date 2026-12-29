using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed class FuzzFaultController
{
    private readonly long seed;
    private readonly FuzzFaultPlan plan;
    private readonly VirtualClock clock;
    private readonly Dictionary<string, int> callCounts =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, FuzzFaultKind> definitive =
        new(StringComparer.Ordinal);
    private readonly HashSet<string> storedRefusals =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> successfulCreates =
        new(StringComparer.Ordinal);
    private readonly object sync = new();
    private bool quiet;
    private int tick = -1;
    private int slowSecondsInTick;

    public FuzzFaultController(
        long seed,
        FuzzFaultPlan plan,
        VirtualClock clock,
        FuzzTraceRecorder trace)
    {
        this.seed = seed;
        this.plan = plan
            ?? throw new ArgumentNullException(nameof(plan));
        this.clock = clock
            ?? throw new ArgumentNullException(nameof(clock));
        Trace = trace
            ?? throw new ArgumentNullException(nameof(trace));
    }

    public void RecordSuccessfulCreate(PoolKey pool)
    {
        ArgumentNullException.ThrowIfNull(pool);
        lock (sync)
        {
            successfulCreates[pool.StableId] =
                successfulCreates.GetValueOrDefault(
                    pool.StableId) + 1;
        }
    }

    // The engine can only honour a refusal it has stored: a crash between the
    // answer and the write loses it, and asking again is then correct.
    public void RecordStoredSeat(Seat seat)
    {
        ArgumentNullException.ThrowIfNull(seat);
        var code = seat.PendingCreateFailure?.Code
            ?? seat.CurrentFailure?.Signal?.Code;
        lock (sync)
        {
            if (definitive.TryGetValue(seat.Pool.StableId, out var kind)
                && code == RefusalCode(kind))
            {
                storedRefusals.Add(seat.Pool.StableId);
            }
        }
    }

    public FuzzTraceRecorder Trace { get; }

    public long Injected429Count { get; private set; }

    public long CreateAfterDefinitiveRejection { get; private set; }

    public int Tick
    {
        get => tick;
        set
        {
            if (tick != value)
            {
                tick = value;
                slowSecondsInTick = 0;
            }
        }
    }

    public void EnterQuietPeriod()
    {
        lock (sync)
        {
            quiet = true;
        }
    }

    public FuzzFaultKind Choose(
        FuzzCallKind callKind,
        PoolKey? pool)
    {
        lock (sync)
        {
            if (quiet)
            {
                return FuzzFaultKind.None;
            }

            var key = FuzzFaultKeys.For(
                pool?.StableId,
                callKind);
            var call = callCounts.GetValueOrDefault(key) + 1;
            callCounts[key] = call;
            if (callKind == FuzzCallKind.ComputeCreate
                && pool is not null
                && definitive.TryGetValue(
                    pool.StableId,
                    out var rejected))
            {
                var stored = storedRefusals.Contains(pool.StableId);
                if (stored)
                {
                    CreateAfterDefinitiveRejection++;
                }

                Trace.Add(
                    Tick,
                    clock.UtcNow,
                    "fault",
                    $"{key} call {call}: repeated after definitive "
                    + $"{rejected}"
                    + (stored ? string.Empty : " (refusal not stored yet)"));
                return rejected;
            }

            if (callKind == FuzzCallKind.ComputeCreate
                && pool is not null
                && plan.PoolDynamics.TryGetValue(
                    pool.StableId,
                    out var quotaLimit)
                && quotaLimit.QuotaExhaustedAfterCreates
                    is { } successfulLimit
                && successfulCreates.GetValueOrDefault(
                    pool.StableId) >= successfulLimit)
            {
                return MarkDefinitive(
                    pool,
                    FuzzFaultKind.QuotaExhausted,
                    key,
                    call);
            }

            if (callKind == FuzzCallKind.ComputeCreate
                && pool is not null
                && plan.PoolDynamics.TryGetValue(
                    pool.StableId,
                    out var dynamic)
                && dynamic.PolicyDeniedAtUtc is { } policyAt
                && clock.UtcNow >= policyAt)
            {
                return MarkDefinitive(
                    pool,
                    FuzzFaultKind.PolicyDenied,
                    key,
                    call);
            }

            if (!plan.Profiles.TryGetValue(
                key,
                out var profile))
            {
                profile = plan.Profiles.GetValueOrDefault(
                    FuzzFaultKeys.For(null, callKind),
                    FuzzFaultProfile.None);
            }

            var roll = new DeterministicRandom(
                seed,
                $"fault-choice:{key}:{call}:{clock.UtcNow.UtcTicks}")
                .NextDouble();
            var kind = Select(profile, roll);
            if (kind == FuzzFaultKind.Throttle)
            {
                Injected429Count++;
            }

            if (callKind == FuzzCallKind.ComputeCreate
                && pool is not null
                && kind is FuzzFaultKind.QuotaExhausted
                    or FuzzFaultKind.SkuNotAvailable
                    or FuzzFaultKind.PolicyDenied)
            {
                return MarkDefinitive(
                    pool,
                    kind,
                    key,
                    call);
            }

            if (kind != FuzzFaultKind.None)
            {
                Trace.Add(
                    Tick,
                    clock.UtcNow,
                    "fault",
                    $"{key} call {call}: {kind}");
            }

            return kind;
        }
    }

    public void AdvanceFor(FuzzFaultKind kind)
    {
        if (kind != FuzzFaultKind.Slow)
        {
            return;
        }

        var remaining = 20 - slowSecondsInTick;
        if (remaining <= 0)
        {
            Trace.Add(
                Tick,
                clock.UtcNow,
                "slow",
                "virtual tick slow-call budget exhausted");
            return;
        }

        var seconds = Math.Min(
            remaining,
            3
            + (int)(new DeterministicRandom(
                seed,
                $"slow:{Tick}:{clock.UtcNow.UtcTicks}")
                .NextUInt64() % 10));
        slowSecondsInTick += seconds;
        clock.Advance(TimeSpan.FromSeconds(seconds));
        Trace.Add(
            Tick,
            clock.UtcNow,
            "slow",
            $"{seconds}s virtual delay");
    }

    public IReadOnlyList<RegionOutageSignal> ActiveRegionOutages()
    {
        if (quiet)
        {
            return [];
        }

        return plan.RegionOutages
            .Where(outage =>
                clock.UtcNow >= outage.StartsAtUtc
                && clock.UtcNow <= outage.EndsAtUtc)
            .Select(outage =>
                new RegionOutageSignal(
                    outage.Region,
                    clock.UtcNow,
                    true))
            .ToArray();
    }

    public IReadOnlyList<PoolCapacityAnswer> ApplyCapacityDynamics(
        IReadOnlyCollection<PoolCapacityAnswer> answers)
    {
        return answers
            .Select(answer =>
            {
                if (!plan.PoolDynamics.TryGetValue(
                    answer.Key.StableId,
                    out var dynamic))
                {
                    return answer;
                }

                var entitlement = answer.HasEntitlement;
                var quota = answer.FreeQuotaVCpus;
                var policyAllowed = answer.PolicyAllowed;
                if (dynamic.EntitlementRevokedAtUtc is { } entitlementAt
                    && clock.UtcNow >= entitlementAt)
                {
                    entitlement = false;
                }

                if (dynamic.QuotaReducedAtUtc is { } quotaAt
                    && clock.UtcNow >= quotaAt)
                {
                    quota = Math.Min(
                        quota,
                        dynamic.ReducedQuotaVCpus);
                }

                if (dynamic.PolicyDeniedAtUtc is { } policyAt
                    && clock.UtcNow >= policyAt)
                {
                    policyAllowed = false;
                }

                return new PoolCapacityAnswer(
                    answer.Key,
                    answer.EquivalenceClass,
                    answer.VmFamily,
                    quota,
                    answer.VCpusPerVm,
                    entitlement,
                    answer.Restricted,
                    policyAllowed,
                    answer.ImageReplicaReady,
                    answer.SubnetProven,
                    answer.ResidencyAllowed,
                    answer.PricePerHourUsd,
                    answer.PriceSource,
                    answer.PriceTimestampUtc,
                    clock.UtcNow,
                    answer.ValiditySeconds,
                    answer
                        .QuotaOrAccessRequestDeadlineUtcUnixSeconds,
                    answer.BindingLimitation);
            })
            .OrderBy(
                answer => answer.Key.StableId,
                StringComparer.Ordinal)
            .ToArray();
    }

    public bool IsDefinitivelyRejected(PoolKey pool) =>
        definitive.ContainsKey(pool.StableId);

    private FuzzFaultKind MarkDefinitive(
        PoolKey pool,
        FuzzFaultKind kind,
        string key,
        int call)
    {
        if (definitive.TryAdd(pool.StableId, kind))
        {
            Trace.Add(
                Tick,
                clock.UtcNow,
                "definitive",
                $"{key} call {call}: {kind}");
        }

        return kind;
    }

    private static string RefusalCode(FuzzFaultKind kind) =>
        kind switch
        {
            FuzzFaultKind.QuotaExhausted =>
                SimulatedAzureErrors.QuotaExceeded(string.Empty).Code,
            FuzzFaultKind.SkuNotAvailable =>
                SimulatedAzureErrors.SkuNotAvailable(
                    string.Empty,
                    string.Empty).Code,
            _ => SimulatedAzureErrors.RequestDisallowedByPolicy(
                string.Empty).Code,
        };

    private static FuzzFaultKind Select(
        FuzzFaultProfile profile,
        double roll)
    {
        var cursor = 0d;
        foreach (var candidate in new[]
        {
            (FuzzFaultKind.Slow, profile.Slow),
            (
                FuzzFaultKind.LateSuccessTimeout,
                profile.LateSuccessTimeout),
            (FuzzFaultKind.Throttle, profile.Throttle),
            (FuzzFaultKind.ServerError, profile.ServerError),
            (
                FuzzFaultKind.QuotaExhausted,
                profile.QuotaExhausted),
            (
                FuzzFaultKind.SkuNotAvailable,
                profile.SkuNotAvailable),
            (FuzzFaultKind.PolicyDenied, profile.PolicyDenied),
            (
                FuzzFaultKind.AllocationFailed,
                profile.AllocationFailed),
            (
                FuzzFaultKind.ZonalAllocationFailed,
                profile.ZonalAllocationFailed),
        })
        {
            cursor += candidate.Item2;
            if (roll < cursor)
            {
                return candidate.Item1;
            }
        }

        return FuzzFaultKind.None;
    }
}

public sealed class FuzzTraceRecorder
{
    private readonly object sync = new();
    private readonly List<FuzzTraceEntry> entries = [];

    public void Add(
        int tick,
        DateTimeOffset atUtc,
        string category,
        string detail)
    {
        lock (sync)
        {
            entries.Add(new(
                tick,
                atUtc,
                category.Trim(),
                detail.Trim()));
            if (entries.Count > 600)
            {
                entries.RemoveRange(0, entries.Count - 600);
            }
        }
    }

    public IReadOnlyList<FuzzTraceEntry> Snapshot()
    {
        lock (sync)
        {
            return entries
                .OrderBy(item => item.Tick)
                .ThenBy(item => item.AtUtc)
                .ThenBy(item => item.Category, StringComparer.Ordinal)
                .ThenBy(item => item.Detail, StringComparer.Ordinal)
                .ToArray();
        }
    }
}
