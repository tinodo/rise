using Rise.Core;

namespace Rise.Simulation;

public sealed record SimulationScenario
{
    public SimulationScenario(
        string name,
        long requiredPlaces,
        ExamSpecification specification,
        IReadOnlyCollection<PoolCapacityAnswer> pools,
        ScenarioFaults faults,
        PlannerParameters plannerParameters,
        ReconcileParameters reconcileParameters,
        DateTimeOffset planningTimeUtc,
        TimeSpan tickInterval,
        TimeSpan? restartAfter = null,
        bool expectedToMeetDeadline = true)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        ArgumentNullException.ThrowIfNull(specification);
        ArgumentNullException.ThrowIfNull(pools);
        ArgumentNullException.ThrowIfNull(faults);
        ArgumentNullException.ThrowIfNull(plannerParameters);
        ArgumentNullException.ThrowIfNull(reconcileParameters);
        if (requiredPlaces <= 0
            || requiredPlaces != specification.RequiredPlaces)
        {
            throw new ArgumentOutOfRangeException(
                nameof(requiredPlaces));
        }

        if (pools.Count == 0)
        {
            throw new ArgumentException(
                "At least one pool is required.",
                nameof(pools));
        }

        if (planningTimeUtc.Offset != TimeSpan.Zero
            || tickInterval <= TimeSpan.Zero)
        {
            throw new ArgumentException(
                "Simulation planning time must be UTC and tick duration positive.",
                nameof(planningTimeUtc));
        }

        if (restartAfter <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(restartAfter));
        }

        Name = name.Trim();
        RequiredPlaces = requiredPlaces;
        Specification = specification;
        Pools = pools
            .OrderBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .ToArray();
        Faults = faults;
        PlannerParameters = plannerParameters;
        ReconcileParameters = reconcileParameters;
        PlanningTimeUtc = planningTimeUtc;
        TickInterval = tickInterval;
        RestartAfter = restartAfter;
        ExpectedToMeetDeadline = expectedToMeetDeadline;
    }

    public string Name { get; }

    public long RequiredPlaces { get; }

    public ExamSpecification Specification { get; }

    public IReadOnlyList<PoolCapacityAnswer> Pools { get; }

    public ScenarioFaults Faults { get; }

    public PlannerParameters PlannerParameters { get; }

    public ReconcileParameters ReconcileParameters { get; }

    public DateTimeOffset PlanningTimeUtc { get; }

    public TimeSpan TickInterval { get; }

    public TimeSpan? RestartAfter { get; }

    public bool ExpectedToMeetDeadline { get; }
}

public static class SimulationScenarios
{
    private static readonly string[] Names =
    [
        "healthy",
        "pool-outage",
        "late-success",
        "restart-midway",
        "zone-outage",
        "sku-unavailable",
        "throttle-storm",
        "high-q",
        "slow-control-plane",
        "infeasible-deadline",
        "guest-healthy",
        "restart-hangs-5",
        "restart-hangs-20",
        "hanging-host",
        "all-slow",
        "registration-refused",
        "bad-image",
        "stuck-run-command",
        "lost-response",
        "late-registration",
        "missing-heartbeat",
        "observation-loss",
    ];

    public static IReadOnlyList<string> All =>
        Array.AsReadOnly(Names.ToArray());

    public static SimulationScenario Create(
        string name,
        bool withReserves = true)
    {
        var normalized = (name ?? string.Empty)
            .Trim()
            .ToLowerInvariant();
        var scenario = normalized switch
        {
            "healthy" => Healthy(),
            "pool-outage" => PoolOutage(),
            "late-success" => LateSuccess(),
            "restart-midway" => RestartMidway(),
            "zone-outage" => ZoneOutage(),
            "sku-unavailable" => SkuUnavailable(),
            "throttle-storm" => ThrottleStorm(),
            "high-q" => HighQ(),
            "slow-control-plane" => SlowControlPlane(),
            "infeasible-deadline" => InfeasibleDeadline(),
            "guest-healthy" => Guest(normalized, new()),
            "restart-hangs-5" => Guest(normalized, new() { RestartHangProbability = 0.05 }),
            "restart-hangs-20" => Guest(normalized, new() { RestartHangProbability = 0.2 }),
            "hanging-host" => Guest(normalized, new() { HangingFirstStarts = 1 }),
            "all-slow" => Guest(normalized, new() { SlowHostProbability = 1 }),
            "registration-refused" =>
                Guest(normalized, new() { RegistrationRefusedProbability = 0.05 }),
            "bad-image" => Guest(
                normalized,
                new() { ImageFailureReason = "profile-missing" },
                expectedToMeetDeadline: false),
            "stuck-run-command" => Guest(normalized, new() { StuckRunCommands = 1 }),
            "lost-response" => Guest(normalized, new() { LostResponseProbability = 0.05 }),
            "late-registration" =>
                Guest(normalized, new() { LateRegistrationProbability = 0.05 }),
            "missing-heartbeat" =>
                Guest(normalized, new() { MissingHeartbeatProbability = 0.03 }),
            "observation-loss" => Guest(
                normalized,
                new() { ObservationOutageAfter = TimeSpan.FromMinutes(15) }),
            _ => throw new ArgumentException(
                $"Unknown scenario '{name}'. Available scenarios: "
                + string.Join(", ", Names),
                nameof(name)),
        };
        return withReserves ? scenario : WithoutReserves(scenario);
    }

    private static SimulationScenario Guest(
        string name,
        GuestFaultProfile faults,
        bool expectedToMeetDeadline = true) =>
        Scenario(
            name,
            [
                Pool($"sub-{name}-a", "westeurope", "1"),
                Pool($"sub-{name}-b", "swedencentral", "1"),
            ],
            new ScenarioFaults { Guest = faults },
            expectedToMeetDeadline,
            deadlineOffsetMinutes: 240,
            l99Seconds: 2_400,
            reconcile: Reconcile(new HostStepSettings("00000000-0000-0000-0000-000000000001")));

    private static SimulationScenario WithoutReserves(SimulationScenario scenario)
    {
        var planner = scenario.PlannerParameters;
        return new SimulationScenario(
            scenario.Name,
            scenario.RequiredPlaces,
            scenario.Specification,
            scenario.Pools,
            scenario.Faults,
            new PlannerParameters(
                maxPoolShare: planner.MaxPoolShare,
                minPools: planner.MinPools,
                batchSizeFraction: planner.BatchSizeFraction,
                l99Seconds: planner.L99Seconds,
                headroomSeconds: planner.HeadroomSeconds,
                planningTimeUtc: planner.PlanningTimeUtc,
                buffer: new BufferParameters(BufferMode.FixedPercentage, fixedExtraVms: 0)),
            scenario.ReconcileParameters,
            scenario.PlanningTimeUtc,
            scenario.TickInterval,
            scenario.RestartAfter,
            scenario.ExpectedToMeetDeadline);
    }

    private static SimulationScenario Healthy() =>
        Scenario(
            "healthy",
            [
                Pool("sub-healthy-a", "westeurope", "1"),
                Pool("sub-healthy-b", "swedencentral", "1"),
            ],
            placesPerHost: 1,
            batchSizeFraction: 0.25);

    private static SimulationScenario PoolOutage()
    {
        var pools = new[]
        {
            Pool("sub-outage-a", "westeurope", "1"),
            Pool("sub-outage-b", "swedencentral", "1"),
        };
        return Scenario(
            "pool-outage",
            pools,
            faults: new ScenarioFaults(
            [
                (
                    pools[0].Key,
                    new PoolFaultProfile(
                        persistentFault:
                            PersistentPoolFault.QuotaExhausted)),
            ]),
            expectedToMeetDeadline: true);
    }

    private static SimulationScenario LateSuccess()
    {
        var pools = TwoZones("sub-late", "westeurope");
        return Scenario(
            "late-success",
            pools,
            faults: new ScenarioFaults(
            [
                (pools[0].Key, new PoolFaultProfile(
                    timeoutProbability: 0.20,
                    medianLateSuccessSeconds: 75,
                    lateSuccessLogSigma: 0.25)),
                (pools[1].Key, new PoolFaultProfile(
                    timeoutProbability: 0.20,
                    medianLateSuccessSeconds: 75,
                    lateSuccessLogSigma: 0.25)),
            ]));
    }

    private static SimulationScenario RestartMidway()
        => Scenario(
            "restart-midway",
            [
                Pool("sub-restart-a", "westeurope", "1"),
                Pool("sub-restart-b", "swedencentral", "1"),
            ],
            restartAfter: TimeSpan.FromMinutes(8));

    private static SimulationScenario ZoneOutage()
    {
        var pools = TwoZones("sub-zone", "westeurope");
        return Scenario(
            "zone-outage",
            pools,
            faults: new ScenarioFaults(
            [
                (
                    pools[0].Key,
                    new PoolFaultProfile(
                        persistentFault:
                            PersistentPoolFault.ZonalAllocationFailed)),
            ]));
    }

    private static SimulationScenario SkuUnavailable()
    {
        var pools = new[]
        {
            Pool(
                "sub-sku-a",
                "westeurope",
                "1",
                "Standard_D4s_v5"),
            Pool(
                "sub-sku-a",
                "westeurope",
                "1",
                "Standard_D4as_v5"),
            Pool(
                "sub-sku-b",
                "swedencentral",
                "1",
                "Standard_D4as_v5"),
        };
        return Scenario(
            "sku-unavailable",
            pools,
            faults: new ScenarioFaults(
            [
                (
                    pools[0].Key,
                    new PoolFaultProfile(
                        persistentFault:
                            PersistentPoolFault.SkuNotAvailable)),
            ]),
            plannerMaxShare: 0.34,
            minPools: 3);
    }

    private static SimulationScenario ThrottleStorm()
    {
        var pools = new[]
        {
            Pool("sub-throttle-a", "westeurope", "1"),
            Pool("sub-throttle-b", "swedencentral", "1"),
        };
        var storm = new PoolFaultProfile(
            throttleEveryCreate: 37,
            throttleRetryAfterSeconds: 15);
        return Scenario(
            "throttle-storm",
            pools,
            faults: new ScenarioFaults(
                pools.Select(pool => (pool.Key, storm))));
    }

    private static SimulationScenario HighQ()
    {
        var pools = new[]
        {
            Pool("sub-high-q-a", "westeurope", "1"),
            Pool("sub-high-q-b", "swedencentral", "1"),
        };
        var q = new PoolFaultProfile(
            firstAttemptFailureProbability: 0.08);
        return Scenario(
            "high-q",
            pools,
            faults: new ScenarioFaults(
                pools.Select(pool => (pool.Key, q))),
            deadlineOffsetMinutes: 90);
    }

    private static SimulationScenario SlowControlPlane()
    {
        var pools = new[]
        {
            Pool("sub-slow-a", "westeurope", "1"),
            Pool("sub-slow-b", "swedencentral", "1"),
        };
        var slow = new PoolFaultProfile(
            medianCreateSeconds: 120,
            createLogSigma: 0.55);
        return Scenario(
            "slow-control-plane",
            pools,
            faults: new ScenarioFaults(
                pools.Select(pool => (pool.Key, slow))),
            deadlineOffsetMinutes: 300,
            headroomSeconds: 10_800);
    }

    private static SimulationScenario InfeasibleDeadline()
    {
        var deadline = BasePlanningTime.AddMinutes(5);
        var pools = new[]
        {
            Pool("sub-infeasible-a", "westeurope", "1", assessedAt: BasePlanningTime),
            Pool("sub-infeasible-b", "swedencentral", "1", assessedAt: BasePlanningTime),
        };
        var specification = Specification(
            "infeasible-deadline",
            deadline);
        var planner = PlannerParametersFor(
            BasePlanningTime,
            l99Seconds: 1_800);
        return new SimulationScenario(
            "infeasible-deadline",
            RequiredPlaces,
            specification,
            pools,
            ScenarioFaults.None,
            planner,
            Reconcile(),
            BasePlanningTime,
            TimeSpan.FromSeconds(15),
            expectedToMeetDeadline: false);
    }

    private static SimulationScenario Scenario(
        string name,
        PoolCapacityAnswer[] pools,
        ScenarioFaults? faults = null,
        bool expectedToMeetDeadline = true,
        double plannerMaxShare = 0.5,
        int minPools = 2,
        int deadlineOffsetMinutes = 120,
        TimeSpan? restartAfter = null,
        long headroomSeconds = 2_400,
        int placesPerHost = 10,
        double batchSizeFraction = 0.05,
        long l99Seconds = 600,
        ReconcileParameters? reconcile = null)
    {
        var deadline = BasePlanningTime.AddMinutes(
            deadlineOffsetMinutes);
        var specification = Specification(
            name,
            deadline,
            placesPerHost);
        var planner = PlannerParametersFor(
            BasePlanningTime,
            l99Seconds: l99Seconds,
            maxPoolShare: plannerMaxShare,
            minPools: minPools,
            headroomSeconds: headroomSeconds,
            batchSizeFraction: batchSizeFraction);
        return new SimulationScenario(
            name,
            RequiredPlaces,
            specification,
            pools,
            faults ?? ScenarioFaults.None,
            planner,
            reconcile ?? Reconcile(),
            BasePlanningTime,
            TimeSpan.FromSeconds(15),
            restartAfter,
            expectedToMeetDeadline: expectedToMeetDeadline);
    }

    private static ExamSpecification Specification(
        string name,
        DateTimeOffset deadlineUtc,
        int placesPerHost = 10) =>
        new(
            $"exam-sim-{name}",
            RequiredPlaces,
            placesPerHost,
            deadlineUtc,
            7_200,
            1_200,
            1_200,
            "Europe/Amsterdam",
            ["westeurope", "swedencentral"],
            "EU",
            new ExamImageProfile(
                "rise-sim-image",
                "1.0.0",
                "probe"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000001",
            [new SeatGroup("all", RequiredPlaces)]);

    private static PlannerParameters PlannerParametersFor(
        DateTimeOffset planningTimeUtc,
        long l99Seconds = 600,
        double maxPoolShare = 0.5,
        int minPools = 2,
        long headroomSeconds = 1_200,
        double batchSizeFraction = 0.05) =>
        new(
            maxPoolShare: maxPoolShare,
            minPools: minPools,
            batchSizeFraction: batchSizeFraction,
            l99Seconds: l99Seconds,
            headroomSeconds: headroomSeconds,
            planningTimeUtc: planningTimeUtc);

    private static ReconcileParameters Reconcile(HostStepSettings? hostSteps = null) =>
        new(
            avdEnabled: hostSteps is not null,
            maxActionsPerTick: 32,
            createTimeoutSeconds: 600,
            maxRetries: 3,
            backoff: new BackoffParameters(2, 60, 0),
            requireFreshK1: true,
            readinessEvidenceMaxAgeSeconds: 300)
        {
            HostSteps = hostSteps,
        };

    private static PoolCapacityAnswer[] TwoZones(
        string subscriptionId,
        string region) =>
    [
        Pool(subscriptionId, region, "1"),
        Pool(subscriptionId, region, "2"),
    ];

    private static PoolCapacityAnswer Pool(
        string subscriptionId,
        string region,
        string zone,
        string vmSize = "Standard_D4s_v5",
        DateTimeOffset? assessedAt = null) =>
        new(
            new PoolKey(
                subscriptionId,
                region,
                zone,
                vmSize),
            "E5",
            vmSize.Contains("as", StringComparison.OrdinalIgnoreCase)
                ? "Dasv5"
                : "Dsv5",
            RequiredPlaces * 12,
            4,
            true,
            false,
            true,
            true,
            true,
            true,
            0.23m,
            "simulated retail",
            BasePlanningTime.AddDays(-1),
            assessedAt ?? BasePlanningTime,
            172_800);

    private const long RequiredPlaces = 1_000;

    private static readonly DateTimeOffset BasePlanningTime =
        new(2035, 1, 15, 7, 30, 0, TimeSpan.Zero);
}
