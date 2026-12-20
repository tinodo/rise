namespace Rise.Core;

public sealed record PoolAttemptLoad
{
    public PoolAttemptLoad(PoolKey pool, long attemptVms)
    {
        Pool = pool ?? throw new ArgumentNullException(nameof(pool));
        if (attemptVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(attemptVms));
        }

        AttemptVms = attemptVms;
    }

    public PoolKey Pool { get; }

    public long AttemptVms { get; }
}

public static class ThroughputEstimator
{
    public static SpreadPlan Estimate(
        IEnumerable<PoolAttemptLoad> loads,
        ThroughputParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(loads);
        parameters ??= ThroughputParameters.Default;

        var attempts = loads
            .OrderBy(load => load.Pool.StableId, StringComparer.Ordinal)
            .ToArray();

        if (attempts.Select(load => load.Pool.StableId)
            .Distinct(StringComparer.Ordinal)
            .Count() != attempts.Length)
        {
            throw new ArgumentException(
                "Pool load identifiers must be unique.",
                nameof(loads));
        }

        var results = new List<ThroughputBucketResult>();
        AddArm(results, attempts, parameters);
        AddNetwork(results, attempts, parameters);
        AddCompute(results, attempts, parameters);

        results.Sort(static (left, right) =>
        {
            var limit = StringComparer.Ordinal.Compare(left.Limit, right.Limit);
            return limit != 0
                ? limit
                : StringComparer.Ordinal.Compare(left.Scope, right.Scope);
        });

        if (results.Count == 0)
        {
            return new SpreadPlan(0, "None", results);
        }

        var binding = results
            .OrderByDescending(result => result.SpreadSeconds)
            .ThenBy(result => result.Limit, StringComparer.Ordinal)
            .ThenBy(result => result.Scope, StringComparer.Ordinal)
            .First();

        return new SpreadPlan(
            binding.SpreadSeconds,
            $"{binding.Limit}:{binding.Scope}",
            results);
    }

    private static void AddArm(
        ICollection<ThroughputBucketResult> results,
        IReadOnlyList<PoolAttemptLoad> attempts,
        ThroughputParameters parameters)
    {
        foreach (var group in attempts
            .GroupBy(load => load.Pool.SubscriptionId, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            var calls = CheckedMultiply(
                group.Sum(load => load.AttemptVms),
                parameters.ArmWritesPerVm);
            var effectiveBurst = parameters.ArmBurst
                * parameters.LimitUtilization;
            var effectiveRate = parameters.ArmRefillPerSecond
                * parameters.LimitUtilization;
            var seconds = Math.Max(
                0,
                (calls - effectiveBurst) / effectiveRate);
            results.Add(new ThroughputBucketResult(
                "ArmWrites",
                group.Key,
                calls,
                effectiveBurst,
                effectiveRate,
                seconds));
        }
    }

    private static void AddNetwork(
        ICollection<ThroughputBucketResult> results,
        IReadOnlyList<PoolAttemptLoad> attempts,
        ThroughputParameters parameters)
    {
        foreach (var group in attempts
            .GroupBy(
                load => $"{load.Pool.SubscriptionId}|{load.Pool.Region}",
                StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            var calls = CheckedMultiply(
                group.Sum(load => load.AttemptVms),
                parameters.NetworkWritesPerVm);
            var effectiveRate =
                parameters.NetworkLimitPerWindow
                * parameters.LimitUtilization
                / parameters.NetworkWindowSeconds;
            var seconds = calls / effectiveRate;
            results.Add(new ThroughputBucketResult(
                "NetworkWrites",
                group.Key,
                calls,
                0,
                effectiveRate,
                seconds));
        }
    }

    private static void AddCompute(
        ICollection<ThroughputBucketResult> results,
        IReadOnlyList<PoolAttemptLoad> attempts,
        ThroughputParameters parameters)
    {
        foreach (var group in attempts
            .GroupBy(
                load => $"{load.Pool.SubscriptionId}|{load.Pool.Region}",
                StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            var vms = group.Sum(load => load.AttemptVms);
            AddComputeKind(
                results,
                group.Key,
                "ComputePutVm",
                CheckedMultiply(vms, parameters.ComputePutPerVm),
                parameters);
            AddComputeKind(
                results,
                group.Key,
                "ComputeUpdateVm",
                CheckedMultiply(vms, parameters.ComputeUpdatePerVm),
                parameters);
        }
    }

    private static void AddComputeKind(
        ICollection<ThroughputBucketResult> results,
        string scope,
        string limit,
        long calls,
        ThroughputParameters parameters)
    {
        var effectiveBurst = parameters.ComputeBurst
            * parameters.LimitUtilization;
        var effectiveRate = parameters.ComputeRefillPerSecond
            * parameters.LimitUtilization;
        var seconds = Math.Max(
            0,
            (calls - effectiveBurst) / effectiveRate);
        results.Add(new ThroughputBucketResult(
            limit,
            scope,
            calls,
            effectiveBurst,
            effectiveRate,
            seconds));
    }

    private static long CheckedMultiply(long count, int multiplier)
    {
        return multiplier == 0
            ? 0
            : checked(count * multiplier);
    }
}
