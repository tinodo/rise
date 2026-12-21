using Rise.Core;

namespace Rise.Simulation;

public static class FuzzScenarioFactory
{
    public static FuzzGeneratedScenario Create(long seed)
    {
        var random = new DeterministicRandom(
            seed,
            "fuzz-scenario");
        var requiredPlaces = random.NextDouble() < 0.75
            ? NextInt(random, 5, 50)
            : NextInt(random, 51, 300);
        var placesPerHost = NextInt(random, 1, 10);
        var poolCount = NextInt(random, 1, 4);
        var regionCount = NextInt(
            random,
            1,
            Math.Min(3, poolCount));
        var regionNames = RegionNames
            .OrderBy(_ => random.NextUInt64())
            .Take(regionCount)
            .ToArray();
        var requiredHosts = CeilingDivide(
            requiredPlaces,
            placesPerHost);
        var planningTime = new DateTimeOffset(
            2035,
            6,
            1,
            7,
            0,
            0,
            TimeSpan.Zero);
        var pools = Enumerable.Range(0, poolCount)
            .Select(index =>
            {
                var region =
                    regionNames[index % regionNames.Length];
                var zone = ((index / regionNames.Length) % 2) + 1;
                var vmSize = index % 3 == 2
                    ? "Standard_D4as_v5"
                    : "Standard_D4s_v5";
                var quotaHosts = Math.Max(
                    requiredHosts,
                    (long)Math.Ceiling(
                        requiredHosts
                        * (0.80 + random.NextDouble() * 0.90)));
                return new PoolCapacityAnswer(
                    new PoolKey(
                        index % 2 == 0
                            ? "00000000-0000-0000-0000-000000000101"
                            : "00000000-0000-0000-0000-000000000202",
                        region,
                        zone.ToString(
                            System.Globalization.CultureInfo
                                .InvariantCulture),
                        vmSize),
                    "E5",
                    vmSize.Contains(
                        "as",
                        StringComparison.OrdinalIgnoreCase)
                        ? "Dasv5"
                        : "Dsv5",
                    quotaHosts * 4,
                    4,
                    true,
                    random.NextDouble() < 0.08,
                    true,
                    true,
                    true,
                    true,
                    0.18m
                        + (decimal)(random.NextDouble()
                            * 0.12),
                    "fuzz retail",
                    planningTime.AddDays(-1),
                    planningTime,
                    86_400);
            })
            .ToArray();
        var distinctPools = pools
            .GroupBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .Select(group => group.First())
            .ToArray();
        poolCount = distinctPools.Length;
        var deadline = planningTime.AddMinutes(
            NextInt(random, 35, 95));
        var specification = new ExamSpecification(
            $"exam-fuzz-{seed}",
            requiredPlaces,
            placesPerHost,
            deadline,
            NextInt(random, 1_800, 7_200),
            NextInt(random, 0, 600),
            NextInt(random, 0, 600),
            "Europe/Amsterdam",
            regionNames,
            "EU",
            new ExamImageProfile(
                "rise-fuzz-image",
                "1.0.0",
                "fuzz-probe"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000001",
            [new SeatGroup("all", requiredPlaces)],
            new BufferParameters(
                floorBasisPoints:
                    NextInt(random, 0, 300),
                targetProbability: 0.97
                    + random.NextDouble() * 0.029,
                priorFailureProbability: 0.01
                    + random.NextDouble() * 0.08));
        var maxRetries = NextInt(random, 0, 3);
        var plannerParameters = new PlannerParameters(
            maxPoolShare: poolCount == 1 ? 1 : 0.6,
            minPools: Math.Min(2, poolCount),
            batchSizeFraction:
                BatchFractions[NextInt(
                    random,
                    0,
                    BatchFractions.Length - 1)],
            l99Seconds: NextInt(random, 30, 300),
            headroomSeconds: NextInt(random, 0, 300),
            planningTimeUtc: planningTime,
            maxVmsPerExam:
                Math.Max(
                    requiredHosts + 5,
                    requiredHosts
                    * (maxRetries + 2L)),
            maxVmsPerSubscription:
                Math.Max(
                    requiredHosts + 5,
                    requiredHosts
                    * (maxRetries + 2L)));
        var avdEnabled = random.NextDouble() < 0.2;
        var reconcileParameters = new ReconcileParameters(
            avdEnabled: avdEnabled,
            maxActionsPerTick: 32,
            createTimeoutSeconds:
                NextInt(random, 30, 180),
            registerTimeoutSeconds:
                NextInt(random, 30, 180),
            probeTimeoutSeconds:
                NextInt(random, 15, 120),
            maxRetries: maxRetries,
            backoff: new BackoffParameters(
                NextInt(random, 1, 5),
                NextInt(random, 20, 120),
                0.2),
            jitterSeed: seed,
            mixingAllowed:
                random.NextDouble() < 0.35,
            requireFreshK1: true,
            readinessEvidenceMaxAgeSeconds:
                NextInt(random, 30, 180));
        var scenario = new SimulationScenario(
            "fuzz",
            requiredPlaces,
            specification,
            distinctPools,
            ScenarioFaults.None,
            plannerParameters,
            reconcileParameters,
            planningTime,
            TimeSpan.FromSeconds(15),
            expectedToMeetDeadline: false);
        var profiles = new Dictionary<string, FuzzFaultProfile>(
            StringComparer.Ordinal);
        var dynamics = new Dictionary<string, FuzzPoolDynamics>(
            StringComparer.Ordinal);
        foreach (var pool in distinctPools)
        {
            profiles[FuzzFaultKeys.For(
                pool.Key.StableId,
                FuzzCallKind.ComputeCreate)] =
                RandomCreateProfile(random);
            foreach (var kind in new[]
            {
                FuzzCallKind.ComputeObserve,
                FuzzCallKind.ComputeOperationObserve,
                FuzzCallKind.ComputeDelete,
                FuzzCallKind.CapacityGet,
                FuzzCallKind.AvdObserve,
                FuzzCallKind.ProbeObserve,
                FuzzCallKind.IdentityObserve,
                FuzzCallKind.IdentityDelete,
            })
            {
                profiles[FuzzFaultKeys.For(
                    pool.Key.StableId,
                    kind)] = RandomReadProfile(random);
            }

            DateTimeOffset? entitlement = null;
            DateTimeOffset? quota = null;
            DateTimeOffset? policy = null;
            if (random.NextDouble() < 0.25)
            {
                entitlement = planningTime.AddSeconds(
                    NextInt(random, 30, 900));
            }

            if (random.NextDouble() < 0.3)
            {
                quota = planningTime.AddSeconds(
                    NextInt(random, 30, 900));
            }

            if (random.NextDouble() < 0.18)
            {
                policy = planningTime.AddSeconds(
                    NextInt(random, 20, 900));
            }

            dynamics[pool.Key.StableId] =
                new(
                    entitlement,
                    quota,
                    Math.Max(
                        0,
                        pool.FreeQuotaVCpus
                            / NextInt(random, 2, 8)),
                    policy,
                    random.NextDouble() < 0.2
                        ? NextInt(
                            random,
                            0,
                            Math.Max(
                                1,
                                (int)Math.Min(
                                    12,
                                    requiredHosts)))
                        : null);
        }

        foreach (var kind in Enum.GetValues<FuzzCallKind>()
            .Where(kind => kind is
                FuzzCallKind.StoreLoad
                or FuzzCallKind.StoreDue
                or FuzzCallKind.StoreClaim
                or FuzzCallKind.StoreDecision
                or FuzzCallKind.EventWrite
                or FuzzCallKind.ClockRead))
        {
            profiles[FuzzFaultKeys.For(null, kind)] =
                FuzzFaultProfile.None;
        }

        var outages = new List<FuzzRegionOutage>();
        foreach (var region in regionNames)
        {
            if (random.NextDouble() >= 0.2)
            {
                continue;
            }

            var start = planningTime.AddSeconds(
                NextInt(random, 20, 1_000));
            outages.Add(new(
                region,
                start,
                start.AddSeconds(
                    NextInt(random, 60, 600))));
        }

        var faults = new FuzzFaultPlan(
            profiles,
            dynamics,
            outages,
            NextInt(random, 0, 5));
        var mainTicks = Math.Clamp(
            12 + checked((int)CeilingDivide(
                requiredHosts,
                30)),
            12,
            24);
        return new(
            scenario,
            faults,
            mainTicks,
            60,
            NextInt(random, 0, 2));
    }

    private static FuzzFaultProfile RandomCreateProfile(
        DeterministicRandom random)
    {
        var slow = NextFraction(random, 0.01, 0.10);
        var late = NextFraction(random, 0, 0.08);
        var throttle = NextFraction(random, 0, 0.06);
        var server = NextFraction(random, 0, 0.05);
        var quota = NextFraction(random, 0, 0.025);
        var sku = NextFraction(random, 0, 0.025);
        var policy = NextFraction(random, 0, 0.015);
        var allocation = NextFraction(random, 0, 0.06);
        var zonal = NextFraction(random, 0, 0.06);
        var total = slow
            + late
            + throttle
            + server
            + quota
            + sku
            + policy
            + allocation
            + zonal;
        if (total < 0.5)
        {
            return new(
                slow,
                late,
                throttle,
                server,
                quota,
                sku,
                policy,
                allocation,
                zonal);
        }

        return new(
            slow / total * 0.45,
            late / total * 0.45,
            throttle / total * 0.45,
            server / total * 0.45,
            quota / total * 0.45,
            sku / total * 0.45,
            policy / total * 0.45,
            allocation / total * 0.45,
            zonal / total * 0.45);
    }

    private static FuzzFaultProfile RandomReadProfile(
        DeterministicRandom random) =>
        new(
            NextFraction(random, 0, 0.04),
            0,
            NextFraction(random, 0, 0.03),
            NextFraction(random, 0, 0.03),
            0,
            0,
            0,
            0,
            0);

    private static double NextFraction(
        DeterministicRandom random,
        double lower,
        double upper) =>
        lower + random.NextDouble() * (upper - lower);

    private static int NextInt(
        DeterministicRandom random,
        int lower,
        int upper) =>
        lower
        + (int)(random.NextUInt64()
            % (ulong)(upper - lower + 1));

    private static long CeilingDivide(long value, long divisor) =>
        checked((value + divisor - 1) / divisor);

    private static readonly string[] RegionNames =
    [
        "westeurope",
        "swedencentral",
        "francecentral",
    ];

    private static readonly double[] BatchFractions =
    [
        0.10,
        0.25,
        0.50,
    ];
}

public static class FuzzFaultKeys
{
    public static string For(
        string? pool,
        FuzzCallKind kind) =>
        $"{pool ?? "*"}|{kind}";
}
