using Rise.Core;

namespace Rise.Simulation;

public enum PersistentPoolFault
{
    None,
    QuotaExhausted,
    SkuNotAvailable,
    PolicyDenied,
    AllocationFailed,
    ZonalAllocationFailed,
}

public sealed record PoolFaultProfile
{
    public PoolFaultProfile(
        PersistentPoolFault persistentFault = PersistentPoolFault.None,
        long? successfulCreateLimit = null,
        double firstAttemptFailureProbability = 0,
        double timeoutProbability = 0,
        double lateSuccessProbability = 0,
        double allocationFailureProbability = 0,
        double zonalAllocationFailureProbability = 0,
        double medianCreateSeconds = 45,
        double createLogSigma = 0.35,
        double medianLateSuccessSeconds = 90,
        double lateSuccessLogSigma = 0.3,
        int? degradeAfterSeconds = null,
        int? throttleEveryCreate = null,
        double throttleRetryAfterSeconds = 15)
    {
        ValidateProbability(
            firstAttemptFailureProbability,
            nameof(firstAttemptFailureProbability));
        ValidateProbability(timeoutProbability, nameof(timeoutProbability));
        ValidateProbability(lateSuccessProbability, nameof(lateSuccessProbability));
        ValidateProbability(
            allocationFailureProbability,
            nameof(allocationFailureProbability));
        ValidateProbability(
            zonalAllocationFailureProbability,
            nameof(zonalAllocationFailureProbability));
        if (!Enum.IsDefined(persistentFault))
        {
            throw new ArgumentOutOfRangeException(nameof(persistentFault));
        }

        if (successfulCreateLimit < 0
            || throttleEveryCreate <= 0
            || degradeAfterSeconds <= 0
            || medianCreateSeconds <= 0
            || createLogSigma < 0
            || medianLateSuccessSeconds <= 0
            || lateSuccessLogSigma < 0
            || throttleRetryAfterSeconds <= 0)
        {
            throw new ArgumentOutOfRangeException(
                "Pool fault timings and limits must be valid.");
        }

        PersistentFault = persistentFault;
        SuccessfulCreateLimit = successfulCreateLimit;
        FirstAttemptFailureProbability = firstAttemptFailureProbability;
        TimeoutProbability = timeoutProbability;
        LateSuccessProbability = lateSuccessProbability;
        AllocationFailureProbability = allocationFailureProbability;
        ZonalAllocationFailureProbability =
            zonalAllocationFailureProbability;
        MedianCreateSeconds = medianCreateSeconds;
        CreateLogSigma = createLogSigma;
        MedianLateSuccessSeconds = medianLateSuccessSeconds;
        LateSuccessLogSigma = lateSuccessLogSigma;
        DegradeAfterSeconds = degradeAfterSeconds;
        ThrottleEveryCreate = throttleEveryCreate;
        ThrottleRetryAfter = TimeSpan.FromSeconds(
            throttleRetryAfterSeconds);
    }

    public PersistentPoolFault PersistentFault { get; }

    public long? SuccessfulCreateLimit { get; }

    public double FirstAttemptFailureProbability { get; }

    public double TimeoutProbability { get; }

    public double LateSuccessProbability { get; }

    public double AllocationFailureProbability { get; }

    public double ZonalAllocationFailureProbability { get; }

    public double MedianCreateSeconds { get; }

    public double CreateLogSigma { get; }

    public double MedianLateSuccessSeconds { get; }

    public double LateSuccessLogSigma { get; }

    public int? DegradeAfterSeconds { get; }

    public int? ThrottleEveryCreate { get; }

    public TimeSpan ThrottleRetryAfter { get; }

    public static PoolFaultProfile Healthy { get; } = new();

    private static void ValidateProbability(
        double value,
        string parameterName)
    {
        if (!double.IsFinite(value) || value is < 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}

public sealed record ScenarioFaults
{
    private readonly IReadOnlyDictionary<string, PoolFaultProfile> pools;

    public ScenarioFaults(
        IEnumerable<(PoolKey Pool, PoolFaultProfile Profile)>? poolProfiles =
            null,
        double probeFailureProbability = 0,
        double avdRegistrationFailureProbability = 0,
        double identityFailureProbability = 0)
    {
        ValidateProbability(
            probeFailureProbability,
            nameof(probeFailureProbability));
        ValidateProbability(
            avdRegistrationFailureProbability,
            nameof(avdRegistrationFailureProbability));
        ValidateProbability(
            identityFailureProbability,
            nameof(identityFailureProbability));
        pools = (poolProfiles ?? [])
            .OrderBy(item => item.Pool.StableId, StringComparer.Ordinal)
            .ToDictionary(
                item => item.Pool.StableId,
                item => item.Profile
                    ?? throw new ArgumentException(
                        "A pool profile cannot be null.",
                        nameof(poolProfiles)),
                StringComparer.Ordinal);
        ProbeFailureProbability = probeFailureProbability;
        AvdRegistrationFailureProbability =
            avdRegistrationFailureProbability;
        IdentityFailureProbability = identityFailureProbability;
    }

    public ScenarioFaults(
        IDictionary<string, PoolFaultProfile> poolProfiles,
        double probeFailureProbability = 0,
        double avdRegistrationFailureProbability = 0,
        double identityFailureProbability = 0)
        : this(
            poolProfiles
                ?? throw new ArgumentNullException(
                    nameof(poolProfiles)),
            probeFailureProbability,
            avdRegistrationFailureProbability,
            identityFailureProbability,
            true)
    {
    }

    public double ProbeFailureProbability { get; }

    public double AvdRegistrationFailureProbability { get; }

    public double IdentityFailureProbability { get; }

    public static ScenarioFaults None { get; } = new();

    public IReadOnlyDictionary<string, PoolFaultProfile> PoolProfiles =>
        pools;

    public PoolFaultProfile For(PoolKey pool)
    {
        ArgumentNullException.ThrowIfNull(pool);
        return pools.GetValueOrDefault(pool.StableId)
            ?? PoolFaultProfile.Healthy;
    }

    private ScenarioFaults(
        IDictionary<string, PoolFaultProfile> poolProfiles,
        double probeFailureProbability,
        double avdRegistrationFailureProbability,
        double identityFailureProbability,
        bool copy)
    {
        ValidateProbability(
            probeFailureProbability,
            nameof(probeFailureProbability));
        ValidateProbability(
            avdRegistrationFailureProbability,
            nameof(avdRegistrationFailureProbability));
        ValidateProbability(
            identityFailureProbability,
            nameof(identityFailureProbability));
        pools = poolProfiles
            .OrderBy(item => item.Key, StringComparer.Ordinal)
            .ToDictionary(
                item => item.Key,
                item => item.Value
                    ?? throw new ArgumentException(
                        "A pool profile cannot be null.",
                        nameof(poolProfiles)),
                StringComparer.Ordinal);
        ProbeFailureProbability = probeFailureProbability;
        AvdRegistrationFailureProbability =
            avdRegistrationFailureProbability;
        IdentityFailureProbability = identityFailureProbability;
    }

    private static void ValidateProbability(
        double value,
        string parameterName)
    {
        if (!double.IsFinite(value) || value is < 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}
