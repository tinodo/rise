namespace Rise.Core;

public interface IClock
{
    DateTimeOffset UtcNow { get; }
}

public sealed class SystemClock : IClock
{
    public DateTimeOffset UtcNow => DateTimeOffset.UtcNow;
}

public enum GovernorCallKind
{
    ArmRead,
    ArmWrite,
    ArmDelete,
    NetworkRead,
    NetworkWriteOrDelete,
    ComputePutVm,
    ComputeUpdateVm,
    ComputeDeleteVm,
    ComputeHighCostGet,
    ComputeOperationRead,
}

public enum GovernorReservation
{
    Regular,
    OwnerOrHeartbeat,
}

public sealed record GovernorParameters
{
    public GovernorParameters(
        double limitUtilization = 0.8,
        double reservationFraction = 0.05)
    {
        if (!double.IsFinite(limitUtilization)
            || limitUtilization is <= 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(limitUtilization));
        }

        if (!double.IsFinite(reservationFraction)
            || reservationFraction is < 0 or >= 1)
        {
            throw new ArgumentOutOfRangeException(nameof(reservationFraction));
        }

        LimitUtilization = limitUtilization;
        ReservationFraction = reservationFraction;
    }

    public double LimitUtilization { get; }

    public double ReservationFraction { get; }

    public static GovernorParameters Default { get; } = new();
}

public sealed record GovernorCall
{
    public GovernorCall(
        string subscriptionId,
        string region,
        GovernorCallKind kind,
        int count = 1,
        GovernorReservation reservation = GovernorReservation.Regular)
    {
        SubscriptionId = Normalization.SubscriptionId(
            subscriptionId,
            nameof(subscriptionId));
        Region = UsesRegionalBucket(kind)
            ? Normalization.Region(region, nameof(region))
            : string.Empty;
        if (count < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(count));
        }

        Kind = kind;
        Count = count;
        Reservation = reservation;
    }

    public string SubscriptionId { get; }

    public string Region { get; }

    public GovernorCallKind Kind { get; }

    public int Count { get; }

    public GovernorReservation Reservation { get; }

    public GovernorBucketKey Bucket => new(
        SubscriptionId,
        Region,
        Kind);

    internal static bool UsesRegionalBucket(GovernorCallKind kind) =>
        kind is not GovernorCallKind.ArmRead
            and not GovernorCallKind.ArmWrite
            and not GovernorCallKind.ArmDelete;
}

public sealed record GovernorBucketKey
{
    public GovernorBucketKey(
        string subscriptionId,
        string region,
        GovernorCallKind kind)
    {
        SubscriptionId = Normalization.SubscriptionId(
            subscriptionId,
            nameof(subscriptionId));
        Region = GovernorCall.UsesRegionalBucket(kind)
            ? Normalization.Region(region, nameof(region))
            : string.Empty;
        Kind = kind;
    }

    public string SubscriptionId { get; }

    public string Region { get; }

    public GovernorCallKind Kind { get; }

    public string StableId =>
        $"{SubscriptionId}|{Region}|{Kind}";
}

public sealed record GovernorBucketState
{
    public GovernorBucketState(
        GovernorBucketKey key,
        double availableTokens,
        DateTimeOffset updatedAtUtc,
        DateTimeOffset? retryAfterUtc = null,
        DateTimeOffset? windowSafeAtUtc = null)
    {
        ArgumentNullException.ThrowIfNull(key);
        if (!double.IsFinite(availableTokens) || availableTokens < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(availableTokens));
        }

        RequireUtc(updatedAtUtc, nameof(updatedAtUtc));
        RequireNullableUtc(retryAfterUtc, nameof(retryAfterUtc));
        RequireUtc(
            windowSafeAtUtc ?? updatedAtUtc,
            nameof(windowSafeAtUtc));
        Key = key;
        AvailableTokens = availableTokens;
        UpdatedAtUtc = updatedAtUtc;
        RetryAfterUtc = retryAfterUtc;
        WindowSafeAtUtc = windowSafeAtUtc
            ?? updatedAtUtc;
    }

    public GovernorBucketKey Key { get; }

    public double AvailableTokens { get; }

    public DateTimeOffset UpdatedAtUtc { get; }

    public DateTimeOffset? RetryAfterUtc { get; }

    public DateTimeOffset WindowSafeAtUtc { get; }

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

    private static void RequireNullableUtc(
        DateTimeOffset? value,
        string parameterName)
    {
        if (value is { } time)
        {
            RequireUtc(time, parameterName);
        }
    }
}

public sealed record GovernorWindowEntry
{
    public GovernorWindowEntry(
        GovernorBucketKey key,
        DateTimeOffset recordedAtUtc,
        int count,
        GovernorReservation reservation)
    {
        ArgumentNullException.ThrowIfNull(key);
        RequireUtc(recordedAtUtc, nameof(recordedAtUtc));
        if (count <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(count));
        }

        Key = key;
        RecordedAtUtc = recordedAtUtc;
        Count = count;
        Reservation = reservation;
    }

    public GovernorBucketKey Key { get; }

    public DateTimeOffset RecordedAtUtc { get; }

    public int Count { get; }

    public GovernorReservation Reservation { get; }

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
}

public sealed record GovernorSnapshot
{
    public GovernorSnapshot(
        IEnumerable<GovernorBucketState>? buckets = null,
        IEnumerable<GovernorWindowEntry>? windowEntries = null)
    {
        var copy = (buckets ?? Array.Empty<GovernorBucketState>())
            .Select(bucket =>
                bucket ?? throw new ArgumentException(
                    "Buckets cannot contain null.",
                    nameof(buckets)))
            .OrderBy(bucket => bucket.Key.StableId, StringComparer.Ordinal)
            .ToArray();
        var duplicate = copy
            .GroupBy(bucket => bucket.Key.StableId, StringComparer.Ordinal)
            .FirstOrDefault(group => group.Count() > 1);
        if (duplicate is not null)
        {
            throw new ArgumentException(
                $"Duplicate governor bucket '{duplicate.Key}'.",
                nameof(buckets));
        }

        Buckets = RecordLists.Copy(copy);
        WindowEntries = RecordLists.Copy(
            (windowEntries ?? Array.Empty<GovernorWindowEntry>())
                .Select(entry =>
                    entry ?? throw new ArgumentException(
                        "Window entries cannot contain null.",
                        nameof(windowEntries)))
                .OrderBy(
                    entry => entry.Key.StableId,
                    StringComparer.Ordinal)
                .ThenBy(entry => entry.RecordedAtUtc)
                .ThenBy(entry => entry.Reservation)
                .ThenBy(entry => entry.Count));
    }

    public IReadOnlyList<GovernorBucketState> Buckets { get; }

    public IReadOnlyList<GovernorWindowEntry> WindowEntries { get; }

    public static GovernorSnapshot Empty { get; } = new();

    public GovernorBucketState? Find(GovernorBucketKey key) =>
        Buckets.FirstOrDefault(bucket => bucket.Key == key);
}

public sealed record GovernorPermit(
    bool Granted,
    GovernorSnapshot State,
    DateTimeOffset? RetryAtUtc,
    string RuleOrParameter,
    bool CanEverSucceed = true)
{
    public bool Denied => !Granted;
}

public sealed class Governor
{
    private readonly IClock clock;
    private readonly GovernorParameters parameters;
    private GovernorSnapshot snapshot;

    public Governor(
        IClock clock,
        GovernorParameters? parameters = null,
        GovernorSnapshot? snapshot = null)
    {
        this.clock = clock ?? throw new ArgumentNullException(nameof(clock));
        this.parameters = parameters ?? GovernorParameters.Default;
        this.snapshot = snapshot ?? GovernorSnapshot.Empty;
    }

    public GovernorSnapshot Snapshot => snapshot;

    public GovernorPermit TryAcquire(GovernorCall call)
    {
        var result = Evaluate(snapshot, [call], clock.UtcNow, parameters);
        snapshot = result.State;
        return result;
    }

    public GovernorPermit TryAcquire(IEnumerable<GovernorCall> calls)
    {
        var result = Evaluate(
            snapshot,
            calls,
            clock.UtcNow,
            parameters);
        snapshot = result.State;
        return result;
    }

    public void ApplyRetryAfter(
        GovernorCall call,
        TimeSpan retryAfter)
    {
        snapshot = ApplyRetryAfter(
            snapshot,
            call,
            clock.UtcNow,
            retryAfter,
            parameters);
    }

    public void CorrectRemaining(
        GovernorCall call,
        long remainingRequests)
    {
        snapshot = CorrectRemaining(
            snapshot,
            call,
            clock.UtcNow,
            remainingRequests,
            parameters);
    }

    public void ApplyFeedback(
        GovernorCall call,
        RateLimitFeedback feedback)
    {
        ArgumentNullException.ThrowIfNull(feedback);
        var remaining = call.Kind switch
        {
            GovernorCallKind.ArmRead => feedback.RemainingArmReads,
            GovernorCallKind.ArmWrite => feedback.RemainingArmWrites,
            GovernorCallKind.ArmDelete => feedback.RemainingArmDeletes,
            _ => null,
        };
        if (remaining is long value)
        {
            CorrectRemaining(call, value);
        }

        if (feedback.RetryAfter is TimeSpan retryAfter)
        {
            ApplyRetryAfter(call, retryAfter);
        }
    }

    public static GovernorPermit Evaluate(
        GovernorSnapshot snapshot,
        IEnumerable<GovernorCall> calls,
        DateTimeOffset nowUtc,
        GovernorParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        ArgumentNullException.ThrowIfNull(calls);
        RequireUtc(nowUtc, nameof(nowUtc));
        parameters ??= GovernorParameters.Default;
        var requests = calls.Select(call =>
            call ?? throw new ArgumentException(
                "Calls cannot contain null.",
                nameof(calls)))
            .Where(call => call.Count > 0)
            .OrderBy(call => call.Bucket.StableId, StringComparer.Ordinal)
            .ThenBy(call => call.Reservation)
            .ThenBy(call => call.Count)
            .ToArray();
        if (requests.Length == 0)
        {
            return new GovernorPermit(
                true,
                snapshot,
                null,
                "No governor calls");
        }

        var grouped = requests
            .GroupBy(call => call.Bucket.StableId, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => (
                Call: group.First(),
                Calls: group.ToArray()))
            .ToArray();
        var refreshed = Refresh(snapshot, grouped, nowUtc, parameters);
        var buckets = refreshed.Buckets.ToDictionary(
            bucket => bucket.Key.StableId,
            StringComparer.Ordinal);
        var retryTimes = new List<DateTimeOffset>();
        var impossible = new List<string>();

        foreach (var group in grouped)
        {
            var bucket = buckets[group.Call.Bucket.StableId];
            var effectiveNow = MonotonicNow(nowUtc, bucket);
            if (bucket.RetryAfterUtc is { } retryUntil
                && retryUntil > effectiveNow)
            {
                retryTimes.Add(retryUntil);
            }

            var limit = LimitFor(group.Call.Kind);
            if (limit.WindowDuration is not null
                && bucket.WindowSafeAtUtc > effectiveNow)
            {
                retryTimes.Add(bucket.WindowSafeAtUtc);
                continue;
            }

            var capacity = limit.BucketCapacity
                * parameters.LimitUtilization;
            var reserve = capacity * parameters.ReservationFraction;
            var regularCount = group.Calls
                .Where(call =>
                    call.Reservation == GovernorReservation.Regular)
                .Sum(call => (long)call.Count);
            var reservedCount = group.Calls
                .Where(call =>
                    call.Reservation
                        == GovernorReservation.OwnerOrHeartbeat)
                .Sum(call => (long)call.Count);
            var total = regularCount + reservedCount;
            var regularCapacity = capacity - reserve;
            if (regularCount > regularCapacity || total > capacity)
            {
                impossible.Add(group.Call.Kind.ToString());
                continue;
            }

            var balanceNeeded = Math.Max(
                reserve + regularCount,
                total);
            var tokenSeconds = Math.Max(
                    0,
                    balanceNeeded - bucket.AvailableTokens)
                / (
                    limit.RefillPerSecond
                    * parameters.LimitUtilization);
            if (tokenSeconds > 0)
            {
                retryTimes.Add(
                    effectiveNow.AddSeconds(tokenSeconds));
            }

            if (limit.WindowDuration is { } window)
            {
                var relevant = refreshed.WindowEntries
                    .Where(entry => entry.Key == group.Call.Bucket
                        && entry.RecordedAtUtc > effectiveNow.Subtract(window)
                        && entry.RecordedAtUtc <= effectiveNow)
                    .OrderBy(entry => entry.RecordedAtUtc)
                    .ThenBy(entry => entry.Reservation)
                    .ToArray();
                var regularUsed = relevant
                    .Where(entry =>
                        entry.Reservation
                            == GovernorReservation.Regular)
                    .Sum(entry => (long)entry.Count);
                var totalUsed = relevant.Sum(
                    entry => (long)entry.Count);
                if (regularUsed + regularCount > regularCapacity)
                {
                    retryTimes.Add(WindowWaitUntil(
                        relevant,
                        regularUsageToRelease:
                            regularUsed + regularCount
                                - regularCapacity,
                        totalUsageToRelease: 0,
                        window,
                        effectiveNow));
                }

                if (totalUsed + total > capacity)
                {
                    retryTimes.Add(WindowWaitUntil(
                        relevant,
                        regularUsageToRelease: 0,
                        totalUsageToRelease:
                            totalUsed + total - capacity,
                        window,
                        effectiveNow));
                }
            }
        }

        if (impossible.Count > 0)
        {
            return new GovernorPermit(
                false,
                PruneWindows(refreshed, grouped, nowUtc),
                null,
                $"Impossible governor request; exceeds effective bucket: {string.Join(", ", impossible)}.",
                CanEverSucceed: false);
        }

        if (retryTimes.Count > 0)
        {
            return new GovernorPermit(
                false,
                PruneWindows(refreshed, grouped, nowUtc),
                retryTimes.Max(),
                "One wait time for all requested governor buckets");
        }

        foreach (var group in grouped)
        {
            var key = group.Call.Bucket.StableId;
            var current = buckets[key];
            var count = group.Calls.Sum(call => (long)call.Count);
            buckets[key] = new GovernorBucketState(
                current.Key,
                Math.Max(0, current.AvailableTokens - count),
                MonotonicNow(nowUtc, current),
                current.RetryAfterUtc,
                current.WindowSafeAtUtc);
        }

        var windowEntries = PruneWindows(
            refreshed,
            grouped,
            nowUtc).WindowEntries.ToList();
        foreach (var call in requests.Where(call =>
            LimitFor(call.Kind).WindowDuration is not null))
        {
            var existing = buckets[call.Bucket.StableId];
            windowEntries.Add(new GovernorWindowEntry(
                call.Bucket,
                MonotonicNow(nowUtc, existing),
                call.Count,
                call.Reservation));
        }

        return new GovernorPermit(
            true,
            new GovernorSnapshot(
                buckets.Values.OrderBy(
                    bucket => bucket.Key.StableId,
                    StringComparer.Ordinal),
                windowEntries),
            null,
            "80% token buckets, 5% owner/heartbeat reserve, Network rolling window");
    }

    /// <summary>
    /// Checks only the live blocks that apply to governor capacity already
    /// reserved by the pure decision. It never debits those calls a second time.
    /// </summary>
    public static GovernorPermit EvaluateReserved(
        GovernorSnapshot snapshot,
        IEnumerable<GovernorCall> calls,
        DateTimeOffset nowUtc,
        GovernorParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        ArgumentNullException.ThrowIfNull(calls);
        RequireUtc(nowUtc, nameof(nowUtc));
        parameters ??= GovernorParameters.Default;
        var requests = calls.Select(call =>
            call ?? throw new ArgumentException(
                "Calls cannot contain null.",
                nameof(calls)))
            .Where(call => call.Count > 0)
            .OrderBy(call => call.Bucket.StableId, StringComparer.Ordinal)
            .ThenBy(call => call.Reservation)
            .ThenBy(call => call.Count)
            .ToArray();
        if (requests.Length == 0)
        {
            return new GovernorPermit(
                true,
                snapshot,
                null,
                "No governor calls");
        }

        var grouped = requests
            .GroupBy(call => call.Bucket.StableId, StringComparer.Ordinal)
            .Select(group => (
                Call: group.First(),
                Calls: group.ToArray()))
            .ToArray();
        var refreshed = Refresh(snapshot, grouped, nowUtc, parameters);
        var retryTimes = new List<DateTimeOffset>();
        foreach (var group in grouped)
        {
            var bucket = refreshed.Find(group.Call.Bucket)
                ?? throw new InvalidOperationException(
                    "The refreshed bucket is missing.");
            var effectiveNow = MonotonicNow(nowUtc, bucket);
            if (bucket.RetryAfterUtc is { } retryUntil
                && retryUntil > effectiveNow)
            {
                retryTimes.Add(retryUntil);
            }

            if (LimitFor(group.Call.Kind).WindowDuration is not null
                && bucket.WindowSafeAtUtc > effectiveNow)
            {
                retryTimes.Add(bucket.WindowSafeAtUtc);
            }

            if (group.Calls.Any(call =>
                call.Reservation == GovernorReservation.Regular))
            {
                var limit = LimitFor(group.Call.Kind);
                var reserve = limit.BucketCapacity
                    * parameters.LimitUtilization
                    * parameters.ReservationFraction;
                if (bucket.AvailableTokens < reserve)
                {
                    retryTimes.Add(
                        effectiveNow.AddSeconds(
                            (reserve - bucket.AvailableTokens)
                            / (
                                limit.RefillPerSecond
                                * parameters.LimitUtilization)));
                }
            }
        }

        if (retryTimes.Count > 0)
        {
            return new GovernorPermit(
                false,
                refreshed,
                retryTimes.Max(),
                "Reserved calls are blocked until the live governor wait ends");
        }

        return new GovernorPermit(
            true,
            refreshed,
            null,
            "Reserved governor calls remain executable");
    }

    public static GovernorSnapshot ApplyRetryAfter(
        GovernorSnapshot snapshot,
        GovernorCall call,
        DateTimeOffset nowUtc,
        TimeSpan retryAfter,
        GovernorParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        ArgumentNullException.ThrowIfNull(call);
        RequireUtc(nowUtc, nameof(nowUtc));
        if (retryAfter < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(retryAfter));
        }

        parameters ??= GovernorParameters.Default;
        var refreshed = Refresh(
            snapshot,
            [(call, new[] { call })],
            nowUtc,
            parameters);
        var existing = refreshed.Find(call.Bucket)
            ?? throw new InvalidOperationException(
                "The refreshed bucket is missing.");
        var effectiveNow = MonotonicNow(nowUtc, existing);
        var requestedUntil = retryAfter
            > DateTimeOffset.MaxValue - effectiveNow
            ? DateTimeOffset.MaxValue
            : effectiveNow.Add(retryAfter);
        var preservedUntil = existing.RetryAfterUtc is { } prior
            && prior > requestedUntil
            ? prior
            : requestedUntil;
        return WithBucket(
            refreshed,
            new GovernorBucketState(
                existing.Key,
                existing.AvailableTokens,
                effectiveNow,
                preservedUntil,
                existing.WindowSafeAtUtc));
    }

    public static GovernorSnapshot CorrectRemaining(
        GovernorSnapshot snapshot,
        GovernorCall call,
        DateTimeOffset nowUtc,
        long remainingRequests,
        GovernorParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        ArgumentNullException.ThrowIfNull(call);
        RequireUtc(nowUtc, nameof(nowUtc));
        if (remainingRequests < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(remainingRequests));
        }

        parameters ??= GovernorParameters.Default;
        var refreshed = Refresh(
            snapshot,
            [(call, new[] { call })],
            nowUtc,
            parameters);
        var existing = refreshed.Find(call.Bucket)
            ?? throw new InvalidOperationException(
                "The refreshed bucket is missing.");
        var limit = LimitFor(call.Kind);
        var feedbackLimit = Math.Min(
            remainingRequests,
            limit.BucketCapacity * parameters.LimitUtilization);
        var corrected = Math.Min(
            existing.AvailableTokens,
            feedbackLimit);
        return WithBucket(
            refreshed,
            new GovernorBucketState(
                existing.Key,
                corrected,
                MonotonicNow(nowUtc, existing),
                existing.RetryAfterUtc,
                existing.WindowSafeAtUtc));
    }

    public static TimeSpan EstimateArmWriteDuration(
        long calls,
        double utilization = 0.8)
    {
        if (calls < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(calls));
        }

        if (!double.IsFinite(utilization)
            || utilization is <= 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(utilization));
        }

        var capacity = 200d * utilization;
        var rate = 10d * utilization;
        return TimeSpan.FromSeconds(
            Math.Max(0, (calls - capacity) / rate));
    }

    internal static GovernorLimit LimitFor(GovernorCallKind kind) =>
        kind switch
        {
            GovernorCallKind.ArmRead => new(250, 25),
            GovernorCallKind.ArmWrite => new(200, 10),
            GovernorCallKind.ArmDelete => new(200, 10),
            GovernorCallKind.NetworkRead =>
                new(10_000, 10_000d / 300, TimeSpan.FromSeconds(300)),
            GovernorCallKind.NetworkWriteOrDelete =>
                new(1_000, 1_000d / 300, TimeSpan.FromSeconds(300)),
            GovernorCallKind.ComputePutVm => new(1_500, 500d / 60),
            GovernorCallKind.ComputeUpdateVm => new(1_500, 500d / 60),
            GovernorCallKind.ComputeDeleteVm => new(1_500, 500d / 60),
            GovernorCallKind.ComputeHighCostGet => new(900, 300d / 60),
            GovernorCallKind.ComputeOperationRead =>
                new(15_000, 5_000d / 60),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };

    private static GovernorSnapshot Refresh(
        GovernorSnapshot snapshot,
        IReadOnlyList<(GovernorCall Call, GovernorCall[] Calls)> groups,
        DateTimeOffset nowUtc,
        GovernorParameters parameters)
    {
        var buckets = snapshot.Buckets.ToDictionary(
            bucket => bucket.Key.StableId,
            StringComparer.Ordinal);
        foreach (var group in groups)
        {
            var id = group.Call.Bucket.StableId;
            var limit = LimitFor(group.Call.Kind);
            var capacity = limit.BucketCapacity
                * parameters.LimitUtilization;
            if (!buckets.TryGetValue(id, out var existing))
            {
                buckets[id] = new GovernorBucketState(
                    group.Call.Bucket,
                    0,
                    nowUtc,
                    null,
                    limit.WindowDuration is null
                        ? nowUtc
                        : nowUtc.Add(limit.WindowDuration.Value));
                continue;
            }

            var effectiveNow = MonotonicNow(nowUtc, existing);
            var elapsed = effectiveNow - existing.UpdatedAtUtc;
            buckets[id] = new GovernorBucketState(
                existing.Key,
                Math.Min(
                    capacity,
                    existing.AvailableTokens
                        + elapsed.TotalSeconds
                        * limit.RefillPerSecond
                        * parameters.LimitUtilization),
                effectiveNow,
                existing.RetryAfterUtc,
                existing.WindowSafeAtUtc);
        }

        return new GovernorSnapshot(
            buckets.Values,
            snapshot.WindowEntries);
    }

    private static GovernorSnapshot WithBucket(
        GovernorSnapshot snapshot,
        GovernorBucketState bucket) =>
        new(
            snapshot.Buckets
                .Where(item => item.Key != bucket.Key)
                .Append(bucket),
            snapshot.WindowEntries);

    private static GovernorSnapshot PruneWindows(
        GovernorSnapshot snapshot,
        IReadOnlyList<(GovernorCall Call, GovernorCall[] Calls)> groups,
        DateTimeOffset nowUtc)
    {
        var affected = groups
            .Select(group => group.Call.Bucket)
            .ToHashSet();
        var entries = snapshot.WindowEntries
            .Where(entry =>
            {
                var duration = LimitFor(entry.Key.Kind).WindowDuration;
                if (duration is null)
                {
                    return true;
                }

                var bucket = snapshot.Find(entry.Key);
                var effectiveNow = bucket is null
                    ? nowUtc
                    : MonotonicNow(nowUtc, bucket);
                return !affected.Contains(entry.Key)
                    || entry.RecordedAtUtc
                        > effectiveNow.Subtract(duration.Value);
            });
        return new GovernorSnapshot(snapshot.Buckets, entries);
    }

    private static DateTimeOffset WindowWaitUntil(
        IReadOnlyList<GovernorWindowEntry> relevant,
        double regularUsageToRelease,
        double totalUsageToRelease,
        TimeSpan window,
        DateTimeOffset nowUtc)
    {
        var releasedRegular = 0d;
        var releasedTotal = 0d;
        DateTimeOffset? wait = null;
        foreach (var entry in relevant)
        {
            if (releasedRegular >= regularUsageToRelease
                && releasedTotal >= totalUsageToRelease)
            {
                break;
            }

            if (entry.Reservation == GovernorReservation.Regular)
            {
                releasedRegular += entry.Count;
            }

            releasedTotal += entry.Count;
            wait = entry.RecordedAtUtc.Add(window);
        }

        return wait ?? nowUtc;
    }

    private static DateTimeOffset MonotonicNow(
        DateTimeOffset nowUtc,
        GovernorBucketState? bucket) =>
        bucket is not null && bucket.UpdatedAtUtc > nowUtc
            ? bucket.UpdatedAtUtc
            : nowUtc;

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

    internal sealed record GovernorLimit(
        double BucketCapacity,
        double RefillPerSecond,
        TimeSpan? WindowDuration = null);
}
