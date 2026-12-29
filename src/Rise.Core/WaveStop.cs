namespace Rise.Core;

// Wave stop (engine design §3.4): when many hosts of one exam fail in the guest
// for the same reason, the cause is shared and a new host fails the same way.
public sealed record WaveStopSettings
{
    public WaveStopSettings(
        bool enabled = true,
        int minimumHosts = 3,
        decimal batchFraction = 0.25m,
        TimeSpan? window = null,
        DateTimeOffset? ignoreFailuresBeforeUtc = null)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(minimumHosts);
        ArgumentOutOfRangeException.ThrowIfNegative(batchFraction);
        ArgumentOutOfRangeException.ThrowIfGreaterThan(batchFraction, 1m);
        var length = window ?? TimeSpan.FromMinutes(30);
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(length, TimeSpan.Zero, nameof(window));
        if (ignoreFailuresBeforeUtc is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException("The time must be in UTC.", nameof(ignoreFailuresBeforeUtc));
        }

        Enabled = enabled;
        MinimumHosts = minimumHosts;
        BatchFraction = batchFraction;
        Window = length;
        IgnoreFailuresBeforeUtc = ignoreFailuresBeforeUtc;
    }

    public bool Enabled { get; }

    // More failures of one step and code within the window than the higher of MinimumHosts and BatchFraction
    // of the released hosts stop new attempts: in that pool, or in the whole exam when a second pool fails the
    // same way. A systematic fault fails nearly every host; the fraction stays far above the random failures
    // that replacements absorb.
    public int MinimumHosts { get; }

    public decimal BatchFraction { get; }

    public TimeSpan Window { get; }

    // A person sets this to the moment the cause was fixed, so earlier failures no longer count.
    public DateTimeOffset? IgnoreFailuresBeforeUtc { get; }
}

public sealed record WaveStopFinding(
    string ReasonCode,
    int HostCount,
    ExamImageProfile Image,
    PoolKey? Pool,
    FailureReason? Reason = null)
{
    // Without one common pool the whole exam is stopped.
    public bool Covers(PoolKey pool) => Pool is null || Pool == pool;
}

public static class WaveStop
{
    public static IReadOnlyList<WaveStopFinding> Find(
        ExaminationPlan plan,
        IEnumerable<Seat> seats,
        IEnumerable<ReconcileBatchRelease> releases,
        WaveStopSettings settings)
    {
        ArgumentNullException.ThrowIfNull(plan);
        ArgumentNullException.ThrowIfNull(seats);
        ArgumentNullException.ThrowIfNull(releases);
        ArgumentNullException.ThrowIfNull(settings);
        if (!settings.Enabled)
        {
            return [];
        }

        var hosts = seats.ToArray();
        var failures = Failures(hosts)
            .Where(failure => !(failure.AtUtc < settings.IgnoreFailuresBeforeUtc))
            .ToArray();
        if (failures.Length == 0)
        {
            return [];
        }

        var released = releases
            .Where(release => release.Disposition == ReconcileBatchDisposition.Released)
            .ToArray();
        var findings = new List<WaveStopFinding>();
        foreach (var group in failures
            .GroupBy(failure => (failure.Code, failure.Reason))
            .OrderBy(group => group.Key.Code, StringComparer.Ordinal)
            .ThenBy(group => group.Key.Reason))
        {
            var ordered = group.OrderBy(failure => failure.AtUtc).ToArray();
            var stoppedPools = new HashSet<PoolKey>();
            var spread = false;
            int? first = null;
            var end = 0;
            for (var start = 0; start < ordered.Length; start++)
            {
                var windowEnd = ordered[start].AtUtc + settings.Window;
                while (end < ordered.Length && ordered[end].AtUtc <= windowEnd)
                {
                    end++;
                }

                var releasedBatches = released
                    .Where(release => release.ReleasedAtUtc <= windowEnd)
                    .Select(release => release.BatchSequence)
                    .ToHashSet();
                var releasedSeats = hosts
                    .Where(seat => seat.BatchSequence is { } batch && releasedBatches.Contains(batch))
                    .ToArray();
                // A seat counts in every pool it was tried in.
                var releasedPerPool = releasedSeats
                    .SelectMany(seat => seat.AttemptHistory.Select(record => record.Pool).Append(seat.Pool).Distinct())
                    .CountBy(pool => pool)
                    .ToDictionary(pair => pair.Key, pair => pair.Value);
                var window = ordered[start..end];
                foreach (var pool in window.GroupBy(failure => failure.Pool))
                {
                    if (Exceeds(pool.Count(), releasedPerPool.GetValueOrDefault(pool.Key), settings)
                        && stoppedPools.Add(pool.Key))
                    {
                        first ??= start;
                    }
                }

                // Failures spread over pools that each stay under their own threshold.
                var rest = window.Count(failure => !stoppedPools.Contains(failure.Pool));
                if (Exceeds(rest, releasedSeats.Count(seat => !stoppedPools.Contains(seat.Pool)), settings))
                {
                    spread = true;
                    first ??= start;
                }
            }

            if (first is not { } from)
            {
                continue;
            }

            // A second stopped pool points to a shared cause, such as the image.
            var pools = spread || stoppedPools.Count > 1 ? null : stoppedPools.Single();
            findings.Add(new WaveStopFinding(
                group.Key.Code,
                ordered[from..].Count(failure => pools is null || failure.Pool == pools),
                plan.Specification.Image,
                pools,
                group.Key.Reason));
        }

        return findings;
    }

    private static bool Exceeds(int failures, int releasedHosts, WaveStopSettings settings) =>
        failures > Math.Max(settings.MinimumHosts, settings.BatchFraction * releasedHosts);

    private static IEnumerable<GuestFailure> Failures(IEnumerable<Seat> seats)
    {
        var seen = new HashSet<(int Seat, int Attempt, string Pool)>();
        foreach (var seat in seats)
        {
            foreach (var record in seat.AttemptHistory)
            {
                if (record.Classification is { LifecycleClass: not null } classification
                    && record.FailedAtUtc is { } failedAt
                    && seen.Add((seat.SeatNumber, record.Attempt, record.Pool.StableId)))
                {
                    yield return new(Code(classification), classification.Reason, record.Pool, failedAt);
                }
            }

            if (seat.CurrentFailure is { LifecycleClass: not null } current
                && seat.StateEnteredAtUtc is { } enteredAt
                && seen.Add((seat.SeatNumber, seat.Attempt, seat.Pool.StableId)))
            {
                yield return new(Code(current), current.Reason, seat.Pool, enteredAt);
            }
        }
    }

    private static string Code(FailureClassification classification) =>
        classification.Signal?.Code ?? classification.Reason?.ToString() ?? "unknown";

    private sealed record GuestFailure(string Code, FailureReason? Reason, PoolKey Pool, DateTimeOffset AtUtc);
}
