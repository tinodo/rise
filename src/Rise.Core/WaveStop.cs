namespace Rise.Core;

// Wave stop (engine design §3.4): when many hosts of one exam fail in the guest
// for the same reason, the cause is shared and a new host fails the same way.
public sealed record WaveStopSettings
{
    public WaveStopSettings(
        bool enabled = true,
        int minimumHosts = 3,
        decimal batchFraction = 0.05m,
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

    // More failed hosts than the higher of MinimumHosts and BatchFraction of the released hosts stop the wave.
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
    PoolKey? Pool)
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

        var hostsPerBatch = hosts
            .Where(seat => seat.BatchSequence is not null)
            .CountBy(seat => seat.BatchSequence!.Value)
            .ToDictionary(pair => pair.Key, pair => pair.Value);
        var released = releases
            .Where(release => release.Disposition == ReconcileBatchDisposition.Released)
            .ToArray();
        var findings = new List<WaveStopFinding>();
        foreach (var group in failures
            .GroupBy(failure => failure.Code, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            var ordered = group.OrderBy(failure => failure.AtUtc).ToArray();
            var end = 0;
            for (var start = 0; start < ordered.Length; start++)
            {
                var windowEnd = ordered[start].AtUtc + settings.Window;
                while (end < ordered.Length && ordered[end].AtUtc <= windowEnd)
                {
                    end++;
                }

                var releasedHosts = released
                    .Where(release => release.ReleasedAtUtc <= windowEnd)
                    .Sum(release => hostsPerBatch.GetValueOrDefault(release.BatchSequence));
                if (end - start <= Math.Max(settings.MinimumHosts, settings.BatchFraction * releasedHosts))
                {
                    continue;
                }

                // Once triggered the stop stays: every later failure with this code counts.
                var relevant = ordered[start..];
                var pools = relevant.Select(failure => failure.Pool).Distinct().ToArray();
                findings.Add(new WaveStopFinding(
                    group.Key,
                    relevant.Length,
                    plan.Specification.Image,
                    pools.Length == 1 ? pools[0] : null));
                break;
            }
        }

        return findings;
    }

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
                    yield return new(Code(classification), record.Pool, failedAt);
                }
            }

            if (seat.CurrentFailure is { LifecycleClass: not null } current
                && seat.StateEnteredAtUtc is { } enteredAt
                && seen.Add((seat.SeatNumber, seat.Attempt, seat.Pool.StableId)))
            {
                yield return new(Code(current), seat.Pool, enteredAt);
            }
        }
    }

    private static string Code(FailureClassification classification) =>
        classification.Signal?.Code ?? classification.Reason?.ToString() ?? "unknown";

    private sealed record GuestFailure(string Code, PoolKey Pool, DateTimeOffset AtUtc);
}
