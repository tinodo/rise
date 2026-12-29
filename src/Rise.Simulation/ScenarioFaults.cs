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

// Faults of the simulated guest steps. Chances are per VM and follow the seed.
public sealed record GuestFaultProfile
{
    public double ExtensionFailureProbability { get; init; }

    // A restart that takes about ten minutes (measured: 552 and 613 s).
    public double RestartHangProbability { get; init; }

    public double RegistrationRefusedProbability { get; init; }

    // A registration that only completes after the register timeout.
    public double LateRegistrationProbability { get; init; }

    public double MissingHeartbeatProbability { get; init; }

    // A request that Azure carries out while the response is lost.
    public double LostResponseProbability { get; init; }

    public double SlowHostProbability { get; init; }

    public double SlowHostFactor { get; init; } = 2;

    // Seats 1..n hang in the first start, or in the enforcement Run Command, on their first attempt.
    public int HangingFirstStarts { get; init; }

    public int StuckRunCommands { get; init; }

    // Every first start reports this reason, as with a broken image.
    public string? ImageFailureReason { get; init; }

    // AVD observations fail in this window after the rollout starts.
    public TimeSpan? ObservationOutageAfter { get; init; }

    public TimeSpan ObservationOutageDuration { get; init; } = TimeSpan.FromMinutes(10);

    internal void Validate()
    {
        double[] probabilities =
        [
            ExtensionFailureProbability,
            RestartHangProbability,
            RegistrationRefusedProbability,
            LateRegistrationProbability,
            MissingHeartbeatProbability,
            LostResponseProbability,
            SlowHostProbability,
        ];
        if (probabilities.Any(value => !double.IsFinite(value) || value is < 0 or > 1)
            || !(SlowHostFactor >= 1)
            || HangingFirstStarts < 0
            || StuckRunCommands < 0
            || ObservationOutageDuration <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(
                nameof(GuestFaultProfile),
                "Guest fault chances, factors and counts must be valid.");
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

    public GuestFaultProfile? Guest { get; init; }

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
