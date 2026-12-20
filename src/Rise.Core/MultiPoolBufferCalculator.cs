namespace Rise.Core;

public sealed record PoolBufferInput
{
    public PoolBufferInput(
        PoolKey pool,
        long requiredVms,
        BufferEvidence evidence,
        long extraVms,
        BufferParameters? parameters = null,
        CohortKey? cohortKey = null)
    {
        Pool = pool ?? throw new ArgumentNullException(nameof(pool));
        if (requiredVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(requiredVms));
        }

        Evidence = evidence ?? throw new ArgumentNullException(nameof(evidence));
        if (extraVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(extraVms));
        }

        ExtraVms = extraVms;
        RequiredVms = requiredVms;
        Parameters = parameters ?? BufferParameters.Default;
        CohortKey = cohortKey;
    }

    public PoolKey Pool { get; }

    public long RequiredVms { get; }

    public BufferEvidence Evidence { get; }

    public long ExtraVms { get; }

    public BufferParameters Parameters { get; }

    public CohortKey? CohortKey { get; }
}

internal sealed record CohortBufferInput(
    string CohortKey,
    long RequiredVms,
    long ExtraVms,
    BufferEvidence Evidence,
    BufferParameters Parameters);

public static class MultiPoolBufferCalculator
{
    public static double CalculateProbability(
        IEnumerable<PoolBufferInput> inputs)
    {
        ArgumentNullException.ThrowIfNull(inputs);
        var pools = inputs
            .OrderBy(input => input.Pool.StableId, StringComparer.Ordinal)
            .ToArray();

        if (pools.Length == 0)
        {
            return 1;
        }

        if (pools.Select(pool => pool.Pool.StableId)
            .Distinct(StringComparer.Ordinal)
            .Count() != pools.Length)
        {
            throw new ArgumentException(
                "Pool identifiers must be unique.",
                nameof(inputs));
        }

        return CalculateProbability(AggregateCohorts(pools));
    }

    internal static double CalculateProbability(
        IEnumerable<CohortBufferInput> inputs)
    {
        ArgumentNullException.ThrowIfNull(inputs);
        var cohorts = AggregateCohorts(
            inputs
                .OrderBy(input => input.CohortKey, StringComparer.Ordinal)
                .ToArray());
        return CalculateProbability(cohorts);
    }

    private static double CalculateProbability(
        IReadOnlyList<CohortBufferInput> cohorts)
    {
        if (cohorts.Count == 0)
        {
            return 1;
        }

        if (cohorts.Count == 1)
        {
            var cohort = cohorts[0];
            return BufferPolicy.CalculateProbability(
                cohort.RequiredVms,
                cohort.ExtraVms,
                cohort.Evidence,
                cohort.Parameters).Probability;
        }

        var totalExtra = cohorts.Aggregate(
            0L,
            (sum, input) => checked(sum + input.ExtraVms));
        var threshold = CheckedArrayLength(totalExtra);

        if (cohorts.Count == 2)
        {
            return CalculateTwoPoolProbability(cohorts, threshold);
        }

        var combined = new double[1];
        combined[0] = 1;
        var combinedLogScale = 0d;
        foreach (var cohort in cohorts)
        {
            var trials = checked(cohort.RequiredVms + cohort.ExtraVms);
            var posterior = BufferPolicy.PosteriorParameters(
                cohort.Evidence,
                cohort.Parameters);
            var logPmf = LogPmf(trials, posterior, threshold);
            var logPmfScale = logPmf.Max();
            var pmf = logPmf
                .Select(logProbability =>
                    Math.Exp(logProbability - logPmfScale))
                .ToArray();
            combined = ConvolveLinear(combined, pmf, threshold);
            var convolutionScale = combined.Max();
            if (convolutionScale == 0)
            {
                return 0;
            }

            combinedLogScale += logPmfScale
                + Math.Log(convolutionScale);
            for (var index = 0; index < combined.Length; index++)
            {
                combined[index] /= convolutionScale;
            }
        }

        return Math.Clamp(
            Math.Exp(combinedLogScale + Math.Log(combined.Sum())),
            0,
            1);
    }

    private static double CalculateTwoPoolProbability(
        IReadOnlyList<CohortBufferInput> cohorts,
        int threshold)
    {
        var first = cohorts[0];
        var second = cohorts[1];
        var firstLogPmf = LogPmf(
            checked(first.RequiredVms + first.ExtraVms),
            BufferPolicy.PosteriorParameters(
                first.Evidence,
                first.Parameters),
            threshold);
        var firstScale = firstLogPmf.Max();
        var firstPmf = firstLogPmf
            .Select(logProbability =>
                Math.Exp(logProbability - firstScale))
            .ToArray();
        var secondLogPmf = LogPmf(
            checked(second.RequiredVms + second.ExtraVms),
            BufferPolicy.PosteriorParameters(
                second.Evidence,
                second.Parameters),
            threshold);
        var secondScale = secondLogPmf.Max();
        var secondPmf = secondLogPmf
            .Select(logProbability =>
                Math.Exp(logProbability - secondScale))
            .ToArray();
        var secondCdf = new double[threshold + 1];
        var cumulative = 0d;
        for (var index = 0; index <= threshold; index++)
        {
            cumulative += secondPmf[index];
            secondCdf[index] = cumulative;
        }

        var probability = 0d;
        for (var failures = 0; failures <= threshold; failures++)
        {
            var firstProbability = firstPmf[failures];
            probability += firstProbability
                * secondCdf[threshold - failures];
        }

        return Math.Clamp(
            Math.Exp(
                firstScale
                + secondScale
                + Math.Log(probability)),
            0,
            1);
    }

    private static IReadOnlyList<CohortBufferInput> AggregateCohorts(
        IReadOnlyList<PoolBufferInput> pools)
    {
        var groups = pools
            .GroupBy(
                pool => pool.CohortKey?.EvidenceLookupId
                    ?? FormattableString.Invariant(
                        $"{pool.Pool.Region}|{pool.Pool.VmSize}"),
                StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .ToArray();
        var result = new List<CohortBufferInput>(groups.Length);
        foreach (var group in groups)
        {
            var first = group
                .OrderBy(pool => pool.Pool.StableId, StringComparer.Ordinal)
                .First();
            if (group.Any(pool => pool.Evidence != first.Evidence))
            {
                throw new ArgumentException(
                    $"Pools in cohort '{group.Key}' have different evidence.",
                    nameof(pools));
            }

            if (group.Any(pool => pool.Parameters != first.Parameters))
            {
                throw new ArgumentException(
                    $"Pools in cohort '{group.Key}' have different buffer parameters.",
                    nameof(pools));
            }

            result.Add(new CohortBufferInput(
                group.Key,
                group.Aggregate(
                    0L,
                    (sum, pool) => checked(sum + pool.RequiredVms)),
                group.Aggregate(
                    0L,
                    (sum, pool) => checked(sum + pool.ExtraVms)),
                first.Evidence,
                first.Parameters));
        }

        return result;
    }

    private static IReadOnlyList<CohortBufferInput> AggregateCohorts(
        IReadOnlyList<CohortBufferInput> inputs)
    {
        var result = new List<CohortBufferInput>();
        foreach (var group in inputs
            .GroupBy(
                input => input.CohortKey,
                StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            var first = group.First();
            if (group.Any(input => input.Evidence != first.Evidence))
            {
                throw new ArgumentException(
                    $"Inputs in cohort '{group.Key}' have different evidence.",
                    nameof(inputs));
            }

            if (group.Any(input => input.Parameters != first.Parameters))
            {
                throw new ArgumentException(
                    $"Inputs in cohort '{group.Key}' have different buffer parameters.",
                    nameof(inputs));
            }

            result.Add(new CohortBufferInput(
                group.Key,
                group.Aggregate(
                    0L,
                    (sum, input) => checked(sum + input.RequiredVms)),
                group.Aggregate(
                    0L,
                    (sum, input) => checked(sum + input.ExtraVms)),
                first.Evidence,
                first.Parameters));
        }

        return result;
    }

    private static double[] LogPmf(
        long trials,
        BetaParameters posterior,
        int threshold)
    {
        var result = new double[threshold + 1];
        Array.Fill(result, double.NegativeInfinity);
        if (trials == 0)
        {
            result[0] = 0;
            return result;
        }

        var logProbability =
            BufferNumerics.LogBeta(posterior.Alpha, trials + posterior.Beta)
            - BufferNumerics.LogBeta(posterior.Alpha, posterior.Beta);
        result[0] = logProbability;

        var maximum = (int)Math.Min(trials, threshold);
        for (var failures = 0; failures < maximum; failures++)
        {
            logProbability += Math.Log(trials - failures)
                + Math.Log(failures + posterior.Alpha)
                - Math.Log(failures + 1)
                - Math.Log(trials - failures - 1 + posterior.Beta);
            result[failures + 1] = logProbability;
        }

        return result;
    }

    private static double[] ConvolveLinear(
        double[] left,
        double[] right,
        int threshold)
    {
        var result = new double[threshold + 1];
        for (var leftIndex = 0; leftIndex < left.Length; leftIndex++)
        {
            var remaining = Math.Min(
                right.Length - 1,
                threshold - leftIndex);
            for (var rightIndex = 0;
                rightIndex <= remaining;
                rightIndex++)
            {
                result[leftIndex + rightIndex] += left[leftIndex]
                    * right[rightIndex];
            }
        }

        return result;
    }

    private static int CheckedArrayLength(long value)
    {
        if (value < 0 || value > 1_000_000)
        {
            throw new ArgumentOutOfRangeException(
                nameof(value),
                "The convolution buffer is limited to one million failures.");
        }

        return checked((int)value);
    }

}
