namespace Rise.Core;

public enum CohortKeyLevel
{
    RegionSize,
    Pool,
    RegionVmSizeBatch = RegionSize,
}

public readonly record struct BatchSizeClassDefinition(
    string StableId,
    long UpperBound);

public static class BatchSizeClassRules
{
    public static IReadOnlyList<long> DefaultLimits { get; } =
        Array.AsReadOnly<long>([25, 100, 250, 1_000]);

    public static BatchSizeClassDefinition FromBatchSize(
        long batchSize,
        IEnumerable<long>? limits = null)
    {
        if (batchSize <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(batchSize));
        }

        var effectiveLimits = Validate(limits ?? DefaultLimits);
        long lower = 1;
        foreach (var upper in effectiveLimits)
        {
            if (batchSize <= upper)
            {
                return new BatchSizeClassDefinition(
                    lower == 1
                        ? $"1-{upper}"
                        : $"{lower}-{upper}",
                    upper);
            }

            lower = checked(upper + 1);
        }

        return new BatchSizeClassDefinition(
            $"{lower}+",
            checked(effectiveLimits[^1] + 1));
    }

    public static BatchSizeClassDefinition Parse(
        string value,
        IEnumerable<long>? limits = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value);
        var normalized = value.Trim().Replace(
            " ",
            string.Empty,
            StringComparison.Ordinal);
        var effectiveLimits = Validate(limits ?? DefaultLimits);
        foreach (var upper in effectiveLimits)
        {
            var candidate = FromBatchSize(upper, effectiveLimits);
            if (candidate.StableId.Equals(
                normalized,
                StringComparison.Ordinal))
            {
                return candidate;
            }
        }

        var finalClass = FromBatchSize(
            checked(effectiveLimits[^1] + 1),
            effectiveLimits);
        if (finalClass.StableId.Equals(
            normalized,
            StringComparison.Ordinal))
        {
            return finalClass;
        }

        throw new ArgumentException(
            $"Unknown batch size class '{value}'.",
            nameof(value));
    }

    public static BatchSizeClassDefinition ParseHistorical(string value)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value);
        var normalized = value.Trim().Replace(
            " ",
            string.Empty,
            StringComparison.Ordinal);
        if (normalized.EndsWith("+", StringComparison.Ordinal)
            && long.TryParse(
                normalized[..^1],
                System.Globalization.NumberStyles.Integer,
                System.Globalization.CultureInfo.InvariantCulture,
                out var lower)
            && lower > 1)
        {
            return new BatchSizeClassDefinition(
                normalized,
                checked(lower));
        }

        var parts = normalized.Split('-');
        if (parts.Length == 2
            && long.TryParse(
                parts[0],
                System.Globalization.NumberStyles.Integer,
                System.Globalization.CultureInfo.InvariantCulture,
                out var first)
            && long.TryParse(
                parts[1],
                System.Globalization.NumberStyles.Integer,
                System.Globalization.CultureInfo.InvariantCulture,
                out var upper)
            && first > 0
            && first <= upper)
        {
            return new BatchSizeClassDefinition(
                normalized,
                upper);
        }

        throw new ArgumentException(
            $"Unknown batch size class '{value}'.",
            nameof(value));
    }

    public static IReadOnlyList<long> Validate(IEnumerable<long> limits)
    {
        ArgumentNullException.ThrowIfNull(limits);
        var result = limits.ToArray();
        if (result.Length == 0)
        {
            throw new ArgumentException(
                "At least one batch size class limit is required.",
                nameof(limits));
        }

        var previous = 0L;
        foreach (var limit in result)
        {
            if (limit <= previous || limit == long.MaxValue)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(limits),
                    "Batch size class limits must be positive and strictly increasing.");
            }

            previous = limit;
        }

        return Array.AsReadOnly(result);
    }
}

public sealed record CohortKey
{
    public CohortKey(
        string region,
        string vmSize,
        long batchSize,
        string? subscriptionId = null,
        string? zone = null)
        : this(
            region,
            vmSize,
            BatchSizeClassRules.FromBatchSize(batchSize),
            subscriptionId,
            zone,
            null)
    {
    }

    private CohortKey(
        string region,
        string vmSize,
        BatchSizeClassDefinition batchSizeClass,
        string? subscriptionId,
        string? zone,
        DateOnly? utcDay)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(region);
        ArgumentException.ThrowIfNullOrWhiteSpace(vmSize);
        if ((subscriptionId is null) != (zone is null))
        {
            throw new ArgumentException(
                "Subscription and zone must both be supplied for a pool-level key.");
        }

        Region = Normalization.Region(region, nameof(region));
        VmSize = Normalization.VmSize(vmSize, nameof(vmSize));
        BatchSizeClass = batchSizeClass.UpperBound;
        BatchSizeClassName = batchSizeClass.StableId;
        SubscriptionId = subscriptionId is null
            ? null
            : Normalization.SubscriptionId(
                subscriptionId,
                nameof(subscriptionId));
        Zone = zone is null
            ? null
            : Normalization.RequiredText(zone, nameof(zone));
        UtcDay = utcDay;
    }

    public string Region { get; }

    public string VmSize { get; }

    public long BatchSizeClass { get; }

    public string BatchSizeClassName { get; }

    public string? SubscriptionId { get; }

    public string? Zone { get; }

    public DateOnly? UtcDay { get; }

    public bool IsPoolLevel => SubscriptionId is not null;

    public string EvidenceLookupId =>
        SubscriptionId is null
            ? $"{Region}|{VmSize}|{BatchSizeClassName}"
            : $"{SubscriptionId}|{Region}|{Zone}|{VmSize}|{BatchSizeClassName}";

    public string StableId =>
        UtcDay is { } day
            ? FormattableString.Invariant(
                $"{EvidenceLookupId}|{day:yyyy-MM-dd}")
            : EvidenceLookupId;

    public static CohortKey For(
        PoolCapacityAnswer pool,
        long batchSize,
        CohortKeyLevel level,
        IEnumerable<long>? batchSizeClassLimits = null,
        DateOnly? utcDay = null)
    {
        ArgumentNullException.ThrowIfNull(pool);
        var limits = BatchSizeClassRules.Validate(
            batchSizeClassLimits ?? BatchSizeClassRules.DefaultLimits);
        var batchClass = BatchSizeClassRules.FromBatchSize(
            batchSize,
            limits);
        return level == CohortKeyLevel.Pool
            ? new CohortKey(
                pool.Key.Region,
                pool.Key.VmSize,
                batchClass,
                pool.Key.SubscriptionId,
                pool.Key.Zone,
                utcDay)
            : new CohortKey(
                pool.Key.Region,
                pool.Key.VmSize,
                batchClass,
                null,
                null,
                utcDay);
    }

    public static CohortKey ForClass(
        string region,
        string vmSize,
        string batchSizeClass,
        string? subscriptionId = null,
        string? zone = null,
        DateOnly? utcDay = null,
        IEnumerable<long>? batchSizeClassLimits = null)
    {
        var definition = batchSizeClassLimits is null
            ? BatchSizeClassRules.ParseHistorical(batchSizeClass)
            : BatchSizeClassRules.Parse(
                batchSizeClass,
                batchSizeClassLimits);
        return new CohortKey(
            region,
            vmSize,
            definition,
            subscriptionId,
            zone,
            utcDay);
    }

    public static CohortKey ForBatchSize(
        string region,
        string vmSize,
        long batchSize,
        string? subscriptionId = null,
        string? zone = null,
        DateOnly? utcDay = null,
        IEnumerable<long>? batchSizeClassLimits = null)
    {
        var definition = BatchSizeClassRules.FromBatchSize(
            batchSize,
            batchSizeClassLimits);
        return new CohortKey(
            region,
            vmSize,
            definition,
            subscriptionId,
            zone,
            utcDay);
    }
}

public sealed record CohortStatistics(
    CohortKey Key,
    BufferEvidence Evidence)
{
    public CohortKey Key { get; } =
        Key ?? throw new ArgumentNullException(nameof(Key));

    public BufferEvidence Evidence { get; } =
        Evidence ?? throw new ArgumentNullException(nameof(Evidence));
}
