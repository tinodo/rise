namespace Rise.Core;

public enum LadderAction
{
    RetrySamePool,
    UseOtherZone,
    UseOtherVmSize,
    UseOtherRegion,
    UseOtherSubscription,
    UseBuffer,
    ReplanBatch,
    NotifyHuman,
}

public sealed record BackoffParameters
{
    public BackoffParameters(
        long baseSeconds = 2,
        long maximumSeconds = 300,
        double jitterFraction = 0.2)
    {
        if (baseSeconds <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(baseSeconds));
        }

        if (maximumSeconds < baseSeconds)
        {
            throw new ArgumentOutOfRangeException(nameof(maximumSeconds));
        }

        if (maximumSeconds > TimeSpan.MaxValue.TotalSeconds)
        {
            throw new ArgumentOutOfRangeException(
            nameof(maximumSeconds));
        }

        if (!double.IsFinite(jitterFraction)
            || jitterFraction is < 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(jitterFraction));
        }

        BaseSeconds = baseSeconds;
        MaximumSeconds = maximumSeconds;
        JitterFraction = jitterFraction;
    }

    public long BaseSeconds { get; }

    public long MaximumSeconds { get; }

    public double JitterFraction { get; }

    public static BackoffParameters Default { get; } = new();
}

public sealed record SeatAttemptRecord
{
    public SeatAttemptRecord(
        int attempt,
        PoolKey pool,
        FailureReason? reason,
        FailureKind kind,
        int poolFailureSequence = 0,
        FailureClassification? classification = null,
        DateTimeOffset? failedAtUtc = null)
    {
        if (attempt is < 1 or > 9)
        {
            throw new ArgumentOutOfRangeException(nameof(attempt));
        }

        if (poolFailureSequence < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(poolFailureSequence));
        }

        if (failedAtUtc is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException(
                "The time must be in UTC.",
                nameof(failedAtUtc));
        }

        Attempt = attempt;
        Pool = pool ?? throw new ArgumentNullException(nameof(pool));
        Reason = reason;
        Kind = kind;
        PoolFailureSequence = poolFailureSequence;
        Classification = classification;
        FailedAtUtc = failedAtUtc;
    }

    public int Attempt { get; }

    public PoolKey Pool { get; }

    public FailureReason? Reason { get; }

    public FailureKind Kind { get; }

    public int PoolFailureSequence { get; }

    public FailureClassification? Classification { get; }

    public DateTimeOffset? FailedAtUtc { get; }
}

public sealed record LadderInput
{
    public LadderInput(
        Seat seat,
        FailureClassification failure,
        IEnumerable<PoolCapacityAnswer> pools,
        IEnumerable<string> equivalenceClasses,
        IEnumerable<SeatAttemptRecord>? earlierAttempts = null,
        int maxRetries = 3,
        BackoffParameters? backoff = null,
        DateTimeOffset? nowUtc = null,
        DateTimeOffset? deadlineUtc = null,
        long jitterSeed = 0,
        long shortagePlaces = 0,
        long readyBufferSeats = 0,
        bool mixingAllowed = false,
        IEnumerable<PoolKey>? blockedPools = null,
        bool requireFreshK1 = false,
        IEnumerable<string>? allowedRegions = null,
        TimeSpan? hostReplacementTime = null,
        bool replaceUnknownFailures = false)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(failure);
        ArgumentNullException.ThrowIfNull(pools);
        ArgumentNullException.ThrowIfNull(equivalenceClasses);
        if (maxRetries < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxRetries));
        }

        if (shortagePlaces < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(shortagePlaces));
        }

        if (readyBufferSeats < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(readyBufferSeats));
        }

        if (hostReplacementTime < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(hostReplacementTime));
        }

        var observedAt = nowUtc ?? seat.StateEnteredAtUtc
            ?? DateTimeOffset.UnixEpoch;
        var deadline = deadlineUtc ?? observedAt;
        ValidateUtc(observedAt, nameof(nowUtc));
        ValidateUtc(deadline, nameof(deadlineUtc));

        var classList = RecordLists.Copy(
            equivalenceClasses.Select(value =>
            {
                ArgumentException.ThrowIfNullOrWhiteSpace(
                    value,
                    nameof(equivalenceClasses));
                return value.Trim();
            }).Distinct(StringComparer.OrdinalIgnoreCase)
                .Order(StringComparer.OrdinalIgnoreCase));
        if (classList.Count == 0)
        {
            throw new ArgumentException(
                "At least one equivalence class is required.",
                nameof(equivalenceClasses));
        }

        var poolList = pools.Select(pool =>
            pool ?? throw new ArgumentException(
                "Pools cannot contain null.",
                nameof(pools)))
            .ToArray();
        var grouped = poolList
            .GroupBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .ToArray();
        foreach (var group in grouped)
        {
            if (group.Select(pool => pool).Distinct().Count() > 1)
            {
                throw new ArgumentException(
                    $"Conflicting K1 answers for pool '{group.Key}'.",
                    nameof(pools));
            }
        }

        Seat = seat;
        Failure = failure;
        Pools = RecordLists.Copy(
            grouped.Select(group => group.First()));
        EquivalenceClasses = classList;
        EarlierAttempts = RecordLists.Copy(
            (earlierAttempts ?? []).Select(attempt =>
                attempt ?? throw new ArgumentException(
                    "Earlier attempts cannot contain null.",
                    nameof(earlierAttempts)))
                .OrderBy(attempt => attempt.Attempt)
                .ThenBy(attempt => attempt.PoolFailureSequence)
                .ThenBy(
                    attempt => attempt.Pool.StableId,
                    StringComparer.Ordinal));
        MaxRetries = maxRetries;
        Backoff = backoff ?? BackoffParameters.Default;
        NowUtc = observedAt;
        DeadlineUtc = deadline;
        JitterSeed = jitterSeed;
        ShortagePlaces = shortagePlaces;
        ReadyBufferSeats = readyBufferSeats;
        MixingAllowed = mixingAllowed;
        BlockedPools = RecordLists.Copy(
            (blockedPools ?? Array.Empty<PoolKey>())
                .Distinct()
                .OrderBy(pool => pool.StableId, StringComparer.Ordinal));
        RequireFreshK1 = requireFreshK1;
        AllowedRegions = RecordLists.Copy(
            (allowedRegions ?? [])
                .Select(region =>
                    Normalization.Region(
                        region,
                        nameof(allowedRegions)))
                .Distinct(StringComparer.Ordinal)
                .Order(StringComparer.Ordinal));
        HostReplacementTime = hostReplacementTime ?? TimeSpan.Zero;
        ReplaceUnknownFailures = replaceUnknownFailures;
    }

    public Seat Seat { get; }

    public FailureClassification Failure { get; }

    public IReadOnlyList<PoolCapacityAnswer> Pools { get; }

    public IReadOnlyList<string> EquivalenceClasses { get; }

    public IReadOnlyList<SeatAttemptRecord> EarlierAttempts { get; }

    public int MaxRetries { get; }

    public BackoffParameters Backoff { get; }

    public DateTimeOffset NowUtc { get; }

    public DateTimeOffset DeadlineUtc { get; }

    public long JitterSeed { get; }

    public long ShortagePlaces { get; }

    public long ReadyBufferSeats { get; }

    public bool MixingAllowed { get; }

    public IReadOnlyList<PoolKey> BlockedPools { get; }

    public bool RequireFreshK1 { get; }

    public IReadOnlyList<string> AllowedRegions { get; }

    public TimeSpan HostReplacementTime { get; }

    public bool ReplaceUnknownFailures { get; }

    private static void ValidateUtc(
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
}

public sealed record LadderDecision
{
    public LadderDecision(
        int step,
        LadderAction action,
        PoolKey? targetPool,
        DateTimeOffset? nextActionAt,
        bool createsNewAttempt,
        string ruleOrParameter)
    {
        if (step is < 1 or > 8)
        {
            throw new ArgumentOutOfRangeException(nameof(step));
        }

        Step = step;
        Action = action;
        TargetPool = targetPool;
        NextActionAt = nextActionAt;
        CreatesNewAttempt = createsNewAttempt;
        RuleOrParameter = ruleOrParameter;
    }

    public int Step { get; }

    public LadderAction Action { get; }

    public PoolKey? TargetPool { get; }

    public DateTimeOffset? NextActionAt { get; }

    public bool CreatesNewAttempt { get; }

    public string RuleOrParameter { get; }
}

public static class Ladder
{
    public static LadderDecision Decide(LadderInput input)
    {
        ArgumentNullException.ThrowIfNull(input);
        if (input.NowUtc >= input.DeadlineUtc)
        {
            return Human("FR-K6-05 / deadline reached");
        }

        // An unknown cause is treated like a pool problem: any other permitted pool may help.
        var unknown = input.Failure.Kind == FailureKind.Unknown;
        if (unknown && !input.ReplaceUnknownFailures)
        {
            return Human(
                "FR-K6-05 / unknown failure class is recorded and not retried");
        }

        var eligible = input.Pools
            .Where(pool => IsEligible(input, pool))
            .Where(pool => !input.BlockedPools.Contains(pool.Key))
            .OrderBy(pool => pool.PricePerHourUsd)
            .ThenBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .ToArray();

        if (input.Failure.LifecycleClass is { } lifecycleClass)
        {
            return DecideGuestFailure(input, lifecycleClass, eligible);
        }

        if (input.ShortagePlaces == 0)
        {
            return NoShortage(input);
        }

        if (input.Failure.IsSameAttemptRetryAllowed)
        {
            var samePool = eligible.FirstOrDefault(pool =>
                pool.Key == input.Seat.Pool);
            var retryIndex = Math.Max(
                input.Seat.RetriesExecuted,
                input.EarlierAttempts.Count(attempt =>
                    attempt.Pool == input.Seat.Pool
                    && attempt.Classification?.RetrySameAttempt == true));
            if (samePool is not null
                && retryIndex < input.MaxRetries)
            {
                var delay = CalculateDelay(
                    retryIndex,
                    input.Backoff,
                    input.JitterSeed,
                    input.Failure.RetryAfter);
                var remaining = input.DeadlineUtc - input.NowUtc;
                if (delay <= remaining)
                {
                    var nextActionAt = input.NowUtc.Add(delay);
                    return new LadderDecision(
                        1,
                        LadderAction.RetrySamePool,
                        samePool.Key,
                        nextActionAt,
                        createsNewAttempt: false,
                        $"FR-K6-01 step 1 / maxRetries={input.MaxRetries}; same deterministic name; backoff={delay.TotalSeconds.ToString(System.Globalization.CultureInfo.InvariantCulture)}s");
                }
            }
        }

        var tried = input.EarlierAttempts
            .Select(attempt => attempt.Pool.StableId)
            .ToHashSet(StringComparer.Ordinal);
        tried.Add(input.Seat.Pool.StableId);
        var sourcePool = input.Pools.FirstOrDefault(pool =>
            pool.Key == input.Seat.Pool);
        var sourceClass = input.Seat.EquivalenceClass
            ?? sourcePool?.EquivalenceClass;
        if (sourceClass is null)
        {
            return Human(
                "FR-K6-05 / source equivalence class is unknown");
        }

        var canIssueAttempt =
            input.Seat.HighestAttemptIssued < 9;

        if (canIssueAttempt
            && (input.Failure.AllowsZoneFallback || unknown))
        {
            var otherZone = eligible.FirstOrDefault(pool =>
                SameSubscriptionAndRegion(pool.Key, input.Seat.Pool)
                && !SameZone(pool.Key, input.Seat.Pool)
                && SameVmSize(pool.Key, input.Seat.Pool)
                && Equivalent(pool, sourceClass, input)
                && !tried.Contains(pool.Key.StableId));
            if (otherZone is not null)
            {
                return Candidate(
                    2,
                    LadderAction.UseOtherZone,
                    otherZone.Key,
                    "FR-K6-01 step 2 / K1 entitlement + E5 equivalence");
            }
        }

        if (canIssueAttempt
            && (input.Failure.AllowsVmSizeFallback || unknown))
        {
            var otherSize = eligible.FirstOrDefault(pool =>
                SameSubscriptionAndRegion(pool.Key, input.Seat.Pool)
                && !SameVmSize(pool.Key, input.Seat.Pool)
                && pool.EquivalenceClass.Equals(
                    sourceClass,
                    StringComparison.OrdinalIgnoreCase)
                && !tried.Contains(pool.Key.StableId));
            if (otherSize is not null)
            {
                return Candidate(
                    3,
                    LadderAction.UseOtherVmSize,
                    otherSize.Key,
                    "FR-K6-01 step 3 / same source equivalence class + K1");
            }
        }

        var otherRegion = canIssueAttempt
            ? eligible.FirstOrDefault(pool =>
            pool.Key.SubscriptionId == input.Seat.Pool.SubscriptionId
            && pool.Key.Region != input.Seat.Pool.Region
            && Equivalent(pool, sourceClass, input)
            && !tried.Contains(pool.Key.StableId))
            : null;
        if (otherRegion is not null)
        {
            return Candidate(
                4,
                LadderAction.UseOtherRegion,
                otherRegion.Key,
                "FR-K6-01 step 4 / allowed region + K1 + E5");
        }

        var otherSubscription = canIssueAttempt
            ? eligible.FirstOrDefault(pool =>
            pool.Key.SubscriptionId != input.Seat.Pool.SubscriptionId
            && Equivalent(pool, sourceClass, input)
            && !tried.Contains(pool.Key.StableId))
            : null;
        if (otherSubscription is not null)
        {
            return Candidate(
                5,
                LadderAction.UseOtherSubscription,
                otherSubscription.Key,
                "FR-K6-01 step 5 / subscription entitlement + K1 + E5");
        }

        if (input.ShortagePlaces > 0
            && input.ReadyBufferSeats > 0)
        {
            return UseReadyBuffer();
        }

        if (input.ShortagePlaces > 0
            && input.NowUtc < input.DeadlineUtc)
        {
            var seatLocalPool = eligible.FirstOrDefault(pool =>
                pool.Key == input.Seat.Pool);
            if ((input.Failure.Scope == FailureScope.Seat || unknown)
                && seatLocalPool is not null
                && canIssueAttempt)
            {
                return new LadderDecision(
                    7,
                    LadderAction.ReplanBatch,
                    seatLocalPool.Key,
                    input.NowUtc,
                    true,
                    "FR-K6-01 step 7 / FR-K2-03 shortage-based same-class replan");
            }
        }

        return Human(
            "FR-K6-05 / no permitted replacement pool or replan remains");
    }

    public static TimeSpan CalculateBackoff(
        int earlierRetryCount,
        BackoffParameters parameters,
        long seed,
        TimeSpan? retryAfter = null)
    {
        ArgumentNullException.ThrowIfNull(parameters);
        if (earlierRetryCount < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(earlierRetryCount));
        }

        return CalculateDelay(
            earlierRetryCount,
            parameters,
            seed,
            retryAfter);
    }

    private static TimeSpan CalculateDelay(
        int earlierRetryCount,
        BackoffParameters parameters,
        long seed,
        TimeSpan? retryAfter)
    {
        if (retryAfter is { } azureDelay)
        {
            return azureDelay;
        }

        var baseDelay = (decimal)parameters.BaseSeconds;
        var cap = (decimal)parameters.MaximumSeconds;
        for (var index = 0;
            index < earlierRetryCount && baseDelay < cap;
            index++)
        {
            baseDelay = Math.Min(cap, baseDelay * 2m);
        }

        var random = DeterministicUnit(seed, earlierRetryCount);
        var signedJitter = ((2m * random) - 1m)
            * baseDelay
            * (decimal)parameters.JitterFraction;
        var jittered = baseDelay + signedJitter;
        var seconds = Math.Clamp(jittered, 0m, cap);
        return TimeSpan.FromSeconds((double)seconds);
    }

    private static decimal DeterministicUnit(
        long seed,
        int retryIndex)
    {
        unchecked
        {
            ulong value = (ulong)seed;
            value ^= (ulong)(retryIndex + 1)
                * 0x9E3779B97F4A7C15UL;
            value += 0x9E3779B97F4A7C15UL;
            value = (value ^ (value >> 30))
                * 0xBF58476D1CE4E5B9UL;
            value = (value ^ (value >> 27))
                * 0x94D049BB133111EBUL;
            value ^= value >> 31;
            return (decimal)(value >> 11) / (decimal)(1UL << 53);
        }
    }

    private static bool IsEligible(
        LadderInput input,
        PoolCapacityAnswer pool)
    {
        if (!pool.HasEntitlement
            || pool.Restricted
            || !pool.PolicyAllowed
            || !pool.ImageReplicaReady
            || !pool.SubnetProven
            || !pool.ResidencyAllowed
            || pool.MaximumHostsByQuota == 0
            || input.RequireFreshK1
                && !pool.IsFreshAt(input.NowUtc)
            || input.AllowedRegions.Count > 0
                && !input.AllowedRegions.Contains(
                    pool.Key.Region,
                    StringComparer.Ordinal))
        {
            return false;
        }

        if (!input.EquivalenceClasses.Contains(
            pool.EquivalenceClass,
            StringComparer.OrdinalIgnoreCase))
        {
            return false;
        }

        return input.MixingAllowed
            || Equivalent(
                pool,
                input.Seat.EquivalenceClass
                    ?? input.Pools.FirstOrDefault(candidate =>
                        candidate.Key == input.Seat.Pool)
                        ?.EquivalenceClass
                    ?? string.Empty,
                input);
    }

    private static bool Equivalent(
        PoolCapacityAnswer pool,
        string sourceClass,
        LadderInput input) =>
        input.MixingAllowed
            && input.EquivalenceClasses.Contains(
                pool.EquivalenceClass,
                StringComparer.OrdinalIgnoreCase)
        || pool.EquivalenceClass.Equals(
            sourceClass,
            StringComparison.OrdinalIgnoreCase);

    private static bool SameSubscriptionAndRegion(
        PoolKey left,
        PoolKey right) =>
        left.SubscriptionId == right.SubscriptionId
        && left.Region == right.Region;

    private static bool SameVmSize(PoolKey left, PoolKey right) =>
        left.VmSize.Equals(right.VmSize, StringComparison.OrdinalIgnoreCase);

    private static bool SameZone(PoolKey left, PoolKey right) =>
        left.Zone.Equals(right.Zone, StringComparison.OrdinalIgnoreCase);

    // Engine design 3.4: a guest failure says nothing about zones, sizes or
    // regions, so it never walks the capacity steps.
    private static LadderDecision DecideGuestFailure(
        LadderInput input,
        LifecycleFailureClass lifecycleClass,
        IReadOnlyList<PoolCapacityAnswer> eligible)
    {
        if (lifecycleClass == LifecycleFailureClass.Wave)
        {
            return Human("§3.4 wave stop / no new attempt and the reserve is kept");
        }

        if (input.ShortagePlaces == 0)
        {
            return NoShortage(input);
        }

        if (input.ReadyBufferSeats > 0)
        {
            return UseReadyBuffer();
        }

        var samePool = eligible.FirstOrDefault(pool =>
            pool.Key == input.Seat.Pool);
        if (samePool is not null
            && input.Seat.HighestAttemptIssued < 9
            && input.DeadlineUtc - input.NowUtc >= input.HostReplacementTime)
        {
            return new LadderDecision(
                7,
                LadderAction.ReplanBatch,
                samePool.Key,
                input.NowUtc,
                true,
                "§3.4 host failure / new attempt in the same pool");
        }

        return Human(
            "§3.4 host failure / no reserve, and no time or pool for another attempt");
    }

    private static LadderDecision NoShortage(LadderInput input) =>
        new(
            7,
            LadderAction.ReplanBatch,
            null,
            input.NowUtc,
            false,
            "FR-K2-03 step 7 / ready and in-flight coverage leaves no shortage");

    private static LadderDecision UseReadyBuffer() =>
        new(
            6,
            LadderAction.UseBuffer,
            null,
            null,
            false,
            "FR-K6-01 step 6 / R < N and a ready buffer seat exists");

    private static LadderDecision Candidate(
        int step,
        LadderAction action,
        PoolKey pool,
        string rule) =>
        new(
            step,
            action,
            pool,
            null,
            true,
            rule);

    private static LadderDecision Human(string rule) =>
        new(
            8,
            LadderAction.NotifyHuman,
            null,
            null,
            false,
            rule);
}
