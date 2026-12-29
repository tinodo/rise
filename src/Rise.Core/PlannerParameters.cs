using System.Globalization;
using System.Text.Json.Serialization;

namespace Rise.Core;

public sealed record ThroughputParameters
{
    public ThroughputParameters(
        double limitUtilization = 0.8,
        long armBurst = 200,
        double armRefillPerSecond = 10,
        int armWritesPerVm = 7,
        long networkLimitPerWindow = 1_000,
        double networkWindowSeconds = 300,
        int networkWritesPerVm = 1,
        long computeBurst = 1_500,
        double computeRefillPerSecond = 500d / 60d,
        int computePutPerVm = 1,
        int computeUpdatePerVm = 4)
    {
        ValidateFraction(limitUtilization, nameof(limitUtilization));
        if (armBurst <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(armBurst));
        }

        ValidatePositive(armRefillPerSecond, nameof(armRefillPerSecond));
        if (armWritesPerVm < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(armWritesPerVm));
        }

        if (networkLimitPerWindow <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(networkLimitPerWindow));
        }

        ValidatePositive(networkWindowSeconds, nameof(networkWindowSeconds));
        if (networkWritesPerVm < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(networkWritesPerVm));
        }

        if (computeBurst <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(computeBurst));
        }

        ValidatePositive(computeRefillPerSecond, nameof(computeRefillPerSecond));
        if (computePutPerVm < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(computePutPerVm));
        }

        if (computeUpdatePerVm < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(computeUpdatePerVm));
        }

        LimitUtilization = limitUtilization;
        ArmBurst = armBurst;
        ArmRefillPerSecond = armRefillPerSecond;
        ArmWritesPerVm = armWritesPerVm;
        NetworkLimitPerWindow = networkLimitPerWindow;
        NetworkWindowSeconds = networkWindowSeconds;
        NetworkWritesPerVm = networkWritesPerVm;
        ComputeBurst = computeBurst;
        ComputeRefillPerSecond = computeRefillPerSecond;
        ComputePutPerVm = computePutPerVm;
        ComputeUpdatePerVm = computeUpdatePerVm;
    }

    public double LimitUtilization { get; }

    public long ArmBurst { get; }

    public double ArmRefillPerSecond { get; }

    public int ArmWritesPerVm { get; }

    public long NetworkLimitPerWindow { get; }

    public double NetworkWindowSeconds { get; }

    public int NetworkWritesPerVm { get; }

    public long ComputeBurst { get; }

    public double ComputeRefillPerSecond { get; }

    public int ComputePutPerVm { get; }

    public int ComputeUpdatePerVm { get; }

    public static ThroughputParameters Default { get; } = new();

    private static void ValidateFraction(double value, string parameterName)
    {
        if (!double.IsFinite(value) || value is <= 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }

    private static void ValidatePositive(double value, string parameterName)
    {
        if (!double.IsFinite(value) || value <= 0)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}

public sealed record VariableCostParameters
{
    public VariableCostParameters(
        decimal imageReplicaStorageUsd = 0,
        decimal probeCostPerVmUsd = 0,
        decimal engineCostPerVmUsd = 0)
    {
        if (imageReplicaStorageUsd < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(imageReplicaStorageUsd));
        }

        if (probeCostPerVmUsd < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(probeCostPerVmUsd));
        }

        if (engineCostPerVmUsd < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(engineCostPerVmUsd));
        }

        ImageReplicaStorageUsd = imageReplicaStorageUsd;
        ProbeCostPerVmUsd = probeCostPerVmUsd;
        EngineCostPerVmUsd = engineCostPerVmUsd;
    }

    public decimal ImageReplicaStorageUsd { get; }

    public decimal ProbeCostPerVmUsd { get; }

    public decimal EngineCostPerVmUsd { get; }

    public static VariableCostParameters Default { get; } = new();
}

public enum BelowTargetAction
{
    Warn,
    Block,
}

public sealed record PlannerParameters
{
    public PlannerParameters(
        double maxPoolShare = 0.5,
        int minPools = 2,
        double batchSizeFraction = 0.25,
        int maxHostsPerPool = 5_000,
        long? preBufferSeconds = null,
        long? l99Seconds = null,
        long headroomSeconds = 0,
        CohortKeyLevel cohortKeyLevel = CohortKeyLevel.RegionSize,
        ThroughputParameters? throughput = null,
        VariableCostParameters? variableCosts = null,
        DateTimeOffset? planningTimeUtc = null,
        BufferParameters? buffer = null,
        long? maxVmsPerExam = null,
        long? maxVmsPerSubscription = null,
        decimal? exactMaxPoolShare = null,
        BelowTargetAction belowTargetAction = BelowTargetAction.Warn,
        IEnumerable<long>? batchSizeClassLimits = null,
        IEnumerable<string>? preferredPools = null,
        int maxHostPoolsPerWorkspace = 400,
        double? maxRegionShare = null,
        double? maxSizeShare = null)
    {
        ValidateFraction(maxPoolShare, nameof(maxPoolShare));
        if (maxRegionShare is { } regionShare)
        {
            ValidateFraction(regionShare, nameof(maxRegionShare));
        }

        if (maxSizeShare is { } sizeShare)
        {
            ValidateFraction(sizeShare, nameof(maxSizeShare));
        }

        ValidateFraction(batchSizeFraction, nameof(batchSizeFraction));
        if (minPools <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(minPools));
        }

        if (maxHostsPerPool is <= 0 or > 10_000)
        {
            throw new ArgumentOutOfRangeException(nameof(maxHostsPerPool));
        }

        if (maxVmsPerExam <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxVmsPerExam));
        }

        if (maxVmsPerSubscription <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxVmsPerSubscription));
        }

        if (preBufferSeconds < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(preBufferSeconds));
        }

        if (l99Seconds < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(l99Seconds));
        }

        if (headroomSeconds < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(headroomSeconds));
        }

        if (planningTimeUtc is { } time && time.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The planning time must be in UTC.",
                nameof(planningTimeUtc));
        }
        if (exactMaxPoolShare is <= 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(exactMaxPoolShare));
        }
        if (!Enum.IsDefined(belowTargetAction))
        {
            throw new ArgumentOutOfRangeException(
                nameof(belowTargetAction));
        }
        if (maxHostPoolsPerWorkspace is <= 0 or > 400)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxHostPoolsPerWorkspace));
        }
        var effectiveBatchSizeClassLimits = BatchSizeClassRules.Validate(
            batchSizeClassLimits ?? BatchSizeClassRules.DefaultLimits);
        var effectivePreferredPools = RecordLists.Copy(
            (preferredPools ?? [])
                .Select(pool =>
                {
                    ArgumentException.ThrowIfNullOrWhiteSpace(
                        pool,
                        nameof(preferredPools));
                    return Normalization.PreferredPoolId(
                        pool,
                        nameof(preferredPools));
                }));
        if (effectivePreferredPools
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .Count() != effectivePreferredPools.Count)
        {
            throw new ArgumentException(
                "Preferred pool IDs must be unique.",
                nameof(preferredPools));
        }

        MaxPoolShare = maxPoolShare;
        ExactMaxPoolShare = exactMaxPoolShare
            ?? decimal.Parse(
                maxPoolShare.ToString("R", CultureInfo.InvariantCulture),
                NumberStyles.Float,
                CultureInfo.InvariantCulture);
        MinPools = minPools;
        BatchSizeFraction = batchSizeFraction;
        MaxHostsPerPool = maxHostsPerPool;
        PreBufferSeconds = preBufferSeconds;
        L99Seconds = l99Seconds;
        HeadroomSeconds = headroomSeconds;
        CohortKeyLevel = cohortKeyLevel;
        CohortGranularity = cohortKeyLevel;
        Throughput = throughput ?? ThroughputParameters.Default;
        VariableCosts = variableCosts ?? VariableCostParameters.Default;
        PlanningTimeUtc = planningTimeUtc;
        Buffer = buffer;
        MaxVmsPerExam = maxVmsPerExam;
        MaxVmsPerSubscription = maxVmsPerSubscription;
        BelowTargetAction = belowTargetAction;
        BatchSizeClassLimits = effectiveBatchSizeClassLimits;
        PreferredPools = effectivePreferredPools;
        MaxHostPoolsPerWorkspace = maxHostPoolsPerWorkspace;
        MaxRegionShare = maxRegionShare;
        MaxSizeShare = maxSizeShare;
    }

    public double MaxPoolShare { get; }

    internal decimal ExactMaxPoolShare { get; }

    public int MinPools { get; }

    public double BatchSizeFraction { get; }

    public int MaxHostsPerPool { get; }

    public long? PreBufferSeconds { get; }

    public long? L99Seconds { get; }

    public long HeadroomSeconds { get; }

    [JsonIgnore]
    public CohortKeyLevel CohortKeyLevel { get; }

    public CohortKeyLevel CohortGranularity { get; }

    public ThroughputParameters Throughput { get; }

    public VariableCostParameters VariableCosts { get; }

    public DateTimeOffset? PlanningTimeUtc { get; }

    public BufferParameters? Buffer { get; }

    public long? MaxVmsPerExam { get; }

    public long? MaxVmsPerSubscription { get; }

    public BelowTargetAction BelowTargetAction { get; }

    public IReadOnlyList<long> BatchSizeClassLimits { get; }

    public IReadOnlyList<string> PreferredPools { get; }

    public int MaxHostPoolsPerWorkspace { get; }

    /// <summary>
    /// Zacht plafond voor het aandeel plaatsen in één regio: het vervalt alleen
    /// als anders niet alle plaatsen passen, en het plan meldt dat dan.
    /// </summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? MaxRegionShare { get; }

    /// <summary>Zacht plafond voor het aandeel plaatsen op één VM-maat, op dezelfde manier als het regioplafond.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? MaxSizeShare { get; }

    public static PlannerParameters Default { get; } = new();

    private static void ValidateFraction(double value, string parameterName)
    {
        if (!double.IsFinite(value) || value is <= 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}
