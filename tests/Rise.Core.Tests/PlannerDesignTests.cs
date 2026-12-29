using Rise.Plan;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using System.Diagnostics;
using System.Globalization;

namespace Rise.Core.Tests;

[TestClass]
public sealed class PlannerDesignTests
{
    [TestMethod]
    public void CreatePlan_OnePoolWithoutData_MatchesB1aAndArmSpread()
    {
        var specification = PlannerTestData.Exam();
        var plan = Planner.CreatePlan(
            specification,
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000)],
            parameters: new PlannerParameters(l99Seconds: 0));

        var b1a = BufferPolicy.Calculate(
            1_000,
            BufferEvidence.None);
        Assert.AreEqual(b1a, plan.Buffer.SinglePoolPolicyResult);
        Assert.AreEqual(132, plan.Buffer.ExtraVms);
        Assert.AreEqual(970.5, plan.Spread.SpreadSeconds, 1e-12);
        Assert.AreEqual(
            specification.DeadlineUtc.AddSeconds(
                -(specification.PreBufferSeconds + 970.5)),
            plan.Start.StartUtc);
    }

    [TestMethod]
    public void CreatePlan_FiveThousandWithoutData_MatchesDesignSpread()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(5_000),
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 10_000)],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(639, plan.Buffer.ExtraVms);
        Assert.AreEqual(4_914.125, plan.Spread.SpreadSeconds, 1e-12);
        Assert.AreEqual(81.9, plan.Spread.SpreadSeconds / 60, 0.05);
    }

    [TestMethod]
    public void ThroughputEstimator_ArmNetworkAndCompute_MatchSection71()
    {
        var pool = new PoolKey("sub-a", "westeurope", "1", "Standard_D4s_v5");

        var thousand = ThroughputEstimator.Estimate(
            [new PoolAttemptLoad(pool, 1_132)]);
        var thousandFull = ThroughputEstimator.Estimate(
            [new PoolAttemptLoad(pool, 1_132)],
            new ThroughputParameters(limitUtilization: 1));
        var fiveThousand = ThroughputEstimator.Estimate(
            [new PoolAttemptLoad(pool, 5_639)]);
        var fiveThousandFull = ThroughputEstimator.Estimate(
            [new PoolAttemptLoad(pool, 5_639)],
            new ThroughputParameters(limitUtilization: 1));

        Assert.AreEqual(
            16.2,
            thousand.SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            12.9,
            thousandFull.SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            5.7,
            Bucket(thousandFull, "NetworkWrites").SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            6.1,
            Bucket(thousandFull, "ComputeUpdateVm").SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            7.1,
            Bucket(thousand, "NetworkWrites").SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            8.3,
            Bucket(thousand, "ComputeUpdateVm").SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            0,
            Bucket(thousandFull, "ComputePutVm").SpreadSeconds);
        Assert.AreEqual(
            81.9,
            fiveThousand.SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            28.2,
            Bucket(
                    ThroughputEstimator.Estimate(
                        [new PoolAttemptLoad(pool, 5_639)],
                        new ThroughputParameters(limitUtilization: 1)),
                    "NetworkWrites")
                .SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            35.3,
            Bucket(fiveThousand, "NetworkWrites").SpreadSeconds / 60,
            0.1);
        Assert.AreEqual(
            65.5,
            fiveThousandFull.SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            8.3,
            Bucket(fiveThousandFull, "ComputePutVm").SpreadSeconds / 60,
            0.05);
        Assert.AreEqual(
            11.1,
            Bucket(fiveThousand, "ComputePutVm").SpreadSeconds / 60,
            0.05);
    }

    [TestMethod]
    public void CreatePlan_UsesMaxPoolShareAndMinimumPoolCount()
    {
        var pools = new[]
        {
            PlannerTestData.Pool("sub-c", "westeurope", "3", 2_000, 0.30m),
            PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000, 0.20m),
            PlannerTestData.Pool("sub-b", "swedencentral", "2", 2_000, 0.21m),
        };

        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            pools,
            parameters: new PlannerParameters(
                maxPoolShare: 0.5,
                minPools: 2,
                l99Seconds: 0));

        Assert.IsGreaterThanOrEqualTo(2, plan.Pools.Count);
        Assert.IsTrue(plan.Pools.All(pool => pool.PlannedPlaces <= 500));
        Assert.AreEqual(1_000, plan.Pools.Sum(pool => pool.PlannedPlaces));
    }

    [TestMethod]
    public void CreatePlan_MinimumPoolsEnforcedEvenWhenShareAllowsOnePool()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200, 0.20m),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200, 0.21m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 2,
                l99Seconds: 0));

        Assert.AreEqual(2, plan.Pools.Count);
        Assert.AreEqual(99, plan.Pools.Max(pool => pool.PlannedPlaces));
        Assert.AreEqual(1, plan.Pools.Min(pool => pool.PlannedPlaces));
    }

    [TestMethod]
    public void CreatePlan_ThreePools_ConvolvesAllFeasibleCompositions()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(60),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 25, 0.20m),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 25, 0.21m),
                PlannerTestData.Pool("sub-c", "westeurope", "2", 25, 0.22m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.5,
                minPools: 2,
                l99Seconds: 0));

        Assert.AreEqual(3, plan.Pools.Count);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.AreEqual(
            plan.Buffer.ExtraVms,
            plan.Buffer.Allocations.Sum(allocation => allocation.ExtraVms));
    }

    [TestMethod]
    public void CreatePlan_TwoPools_UsesSmallestBufferTotal()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 2_000),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));
        var inputs = plan.Pools
            .Select(pool => new PoolBufferInput(
                pool.Pool.Key,
                pool.RequiredVms,
                pool.Evidence,
                pool.ExtraVms))
            .ToArray();
        var reducedInputs = inputs
            .Select((input, index) => new PoolBufferInput(
                input.Pool,
                input.RequiredVms,
                input.Evidence,
                input.ExtraVms - (index == 1 ? 1 : 0)))
            .ToArray();

        Assert.IsTrue(
            MultiPoolBufferCalculator.CalculateProbability(inputs)
                >= plan.Buffer.TargetProbability);
        Assert.IsLessThan(
            plan.Buffer.TargetProbability,
            MultiPoolBufferCalculator.CalculateProbability(reducedInputs));
    }

    [TestMethod]
    public void CreatePlan_PoolWithoutEntitlementOrRestriction_IsSkipped()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool(
                    "sub-no-right",
                    "westeurope",
                    "1",
                    200,
                    hasEntitlement: false),
                PlannerTestData.Pool(
                    "sub-restricted",
                    "westeurope",
                    "2",
                    200,
                    restricted: true),
                PlannerTestData.Pool(
                    "sub-valid",
                    "swedencentral",
                    "1",
                    200),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(1, plan.Pools.Count);
        Assert.AreEqual(
            "sub-valid",
            plan.Pools[0].Pool.Key.SubscriptionId);
        Assert.IsTrue(plan.PoolDispositions
            .Single(item => item.Pool.Key.SubscriptionId == "sub-no-right")
            .ReasonCodes.Contains("NoEntitlement"));
        Assert.IsTrue(plan.PoolDispositions
            .Single(item => item.Pool.Key.SubscriptionId == "sub-restricted")
            .ReasonCodes.Contains("Restricted"));
    }

    [TestMethod]
    [DataRow("PolicyDenied")]
    [DataRow("ImageReplicaNotReady")]
    [DataRow("SubnetNotProven")]
    [DataRow("ResidencyMismatch")]
    [DataRow("RegionNotAllowed")]
    [DataRow("VmClassNotEquivalent")]
    public void CreatePlan_FailingK1Gate_IsSkipped(string reasonCode)
    {
        var blocked = PlannerTestData.Pool(
            "sub-blocked",
            reasonCode == "RegionNotAllowed"
                ? "eastus"
                : "westeurope",
            "1",
            200,
            policyAllowed: reasonCode != "PolicyDenied",
            imageReplicaReady: reasonCode != "ImageReplicaNotReady",
            subnetProven: reasonCode != "SubnetNotProven",
            residencyAllowed: reasonCode != "ResidencyMismatch",
            equivalenceClass: reasonCode == "VmClassNotEquivalent"
                ? "E6"
                : "E5");

        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                blocked,
                PlannerTestData.Pool("sub-valid", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(1, plan.Pools.Count);
        Assert.AreEqual(
            "sub-valid",
            plan.Pools[0].Pool.Key.SubscriptionId);
        Assert.IsTrue(plan.PoolDispositions
            .Single(pool => pool.Pool.Key.SubscriptionId == "sub-blocked")
            .ReasonCodes.Contains(reasonCode));
    }

    [TestMethod]
    public void CreatePlan_ExhaustedQuota_ReportsBelowTargetAndCause()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 50),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 50),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(BufferPlanStatus.BelowTarget, plan.Buffer.Status);
        Assert.AreEqual(0, plan.Buffer.ExtraVms);
        Assert.IsFalse(plan.Buffer.MeetsTarget);
        Assert.AreEqual(
            "QuotaExhausted",
            plan.Buffer.CauseCode);
        Assert.IsLessThan(
            plan.Buffer.TargetProbability,
            plan.Buffer.SuccessProbability);
    }

    [TestMethod]
    public void CreatePlan_SplitsAttemptsAcrossHostPools()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000)],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                maxHostsPerPool: 100,
                l99Seconds: 0));

        Assert.AreEqual(1_132, plan.Pools[0].AttemptVms);
        Assert.AreEqual(12, plan.Pools[0].HostPools.Count);
        Assert.IsTrue(plan.Pools[0].HostPools
            .All(hostPool => hostPool.HostCount <= 100));
        Assert.AreEqual(
            plan.Pools[0].AttemptVms,
            plan.Pools[0].HostPools.Sum(hostPool => hostPool.HostCount));
    }

    [TestMethod]
    public void CreatePlan_WithoutL99_LeavesStartUndetermined()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ]);

        Assert.IsFalse(plan.Start.IsDetermined);
        Assert.IsNull(plan.Start.StartUtc);
        Assert.AreEqual("MissingL99", plan.Start.IndeterminateReasonCode);
        Assert.IsFalse(plan.Cost.IsComplete);
        Assert.IsNull(plan.Cost.TotalUsd);
        Assert.IsTrue(plan.Batches.All(batch => batch.ReleaseAtUtc is null));
    }

    [TestMethod]
    public void CreatePlan_InputOrderDoesNotChangeBytewiseJson()
    {
        var pools = new[]
        {
            PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000, 0.23m),
            PlannerTestData.Pool("sub-b", "swedencentral", "2", 2_000, 0.22m),
            PlannerTestData.Pool("sub-c", "westeurope", "3", 2_000, 0.21m),
        };
        var statistics = new[]
        {
            new CohortStatistics(
                new CohortKey("westeurope", "Standard_D4s_v5", 250),
                new BufferEvidence(firstAttempts: 300)),
            new CohortStatistics(
                new CohortKey("swedencentral", "Standard_D4s_v5", 250),
                new BufferEvidence(firstAttempts: 100)),
        };
        var parameters = new PlannerParameters(l99Seconds: 0);

        var first = Planner.CreatePlan(
            PlannerTestData.Exam(),
            pools,
            statistics,
            parameters);
        var second = Planner.CreatePlan(
            PlannerTestData.Exam(),
            pools.Reverse(),
            statistics.Reverse(),
            parameters);

        Assert.AreEqual(
            PlanJson.Serialize(first),
            PlanJson.Serialize(second));
    }

    [TestMethod]
    public void CreatePlan_PlacesPerHost_BuffersHosts()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(1_000, placesPerHost: 4),
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000)],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(250, plan.Buffer.RequiredVms);
        // PI-69 classes use the 252/252/248/248-place tranches. Hosts in
        // the first two tranches share one 251-1000 distribution and the
        // last two share one 101-250 distribution. SciPy convolution:
        // k=25 -> 0.999847186839238, k=26 -> 0.9999015271803285.
        Assert.AreEqual(26, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.9999015271803285,
            plan.Buffer.SuccessProbability,
            1e-12);
    }

    [TestMethod]
    public void CreatePlan_SelectsAlternativeBaseAllocationThatCanReachTarget()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 50, 0.20m),
                PlannerTestData.Pool("sub-b", "westeurope", "2", 50, 0.21m),
                PlannerTestData.Pool("sub-c", "swedencentral", "1", 200, 0.22m),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.IsTrue(plan.Buffer.MeetsTarget);
        CollectionAssert.AreEquivalent(
            new[] { "sub-a", "sub-c" },
            plan.Pools.Select(pool =>
                pool.Pool.Key.SubscriptionId).ToArray());
        Assert.IsGreaterThan(0, plan.Buffer.ExtraVms);
    }

    [TestMethod]
    public void CreatePlan_MultiPoolAdaptiveAppliesFloorWithoutAStartCap()
    {
        var statistics = new[]
        {
            new CohortStatistics(
                new CohortKey("westeurope", "Standard_D4s_v5", 250),
                new BufferEvidence(firstAttempts: 3_000)),
            new CohortStatistics(
                new CohortKey("swedencentral", "Standard_D4s_v5", 250),
                new BufferEvidence(firstAttempts: 3_000)),
        };

        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 2_000),
            ],
            statistics,
            new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(20, plan.Buffer.ExtraVms);
        Assert.AreEqual(20, plan.Buffer.PolicyExtraVms);
        Assert.AreEqual(20, plan.Buffer.FloorExtraVms);
        Assert.IsLessThan(20, plan.Buffer.CalculatedExtraVms ?? long.MaxValue);
    }

    [TestMethod]
    public void CreatePlan_FixedPercentagePolicyUsesExactlyTwoPercent()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    startBasisPoints: 200)));

        Assert.AreEqual(2, plan.Buffer.ExtraVms);
        Assert.AreEqual(BufferPlanStatus.BelowTarget, plan.Buffer.Status);
        Assert.AreEqual(
            "TargetProbabilityUnachievable",
            plan.Buffer.CauseCode);
    }

    [TestMethod]
    public void CreatePlan_ExplicitCapReportsThatCapBinds()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 5_000),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 5_000),
            ],
            [
                new CohortStatistics(
                    new CohortKey("westeurope", "Standard_D4s_v5", 250),
                    new BufferEvidence(300, 30)),
                new CohortStatistics(
                    new CohortKey("swedencentral", "Standard_D4s_v5", 250),
                    new BufferEvidence(300, 30)),
            ],
            new PlannerParameters(
                l99Seconds: 0,
                buffer: new BufferParameters(
                    BufferMode.Adaptive,
                    startBasisPoints: 1_000)));

        Assert.IsFalse(plan.Buffer.MeetsTarget);
        Assert.AreEqual(100, plan.Buffer.ExtraVms);
        Assert.AreEqual("BufferCapBinds", plan.Buffer.CauseCode);
    }

    [TestMethod]
    public void CreatePlan_ThreePoolsFinishesWithinPolynomialBudget()
    {
        var stopwatch = Stopwatch.StartNew();
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                1_000,
                regions: ["westeurope", "swedencentral", "centraleurope"]),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 2_000),
                PlannerTestData.Pool("sub-c", "centraleurope", "3", 2_000),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.34,
                minPools: 3,
                l99Seconds: 0));
        stopwatch.Stop();

        Assert.AreEqual(3, plan.Pools.Count);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsLessThan(
            10,
            stopwatch.Elapsed.TotalSeconds,
            $"Three-pool planning took {stopwatch.Elapsed}.");
    }

    [TestMethod]
    public void CreatePlan_FourPoolsAtFiveThousandFinishesWithinPolynomialBudget()
    {
        var stopwatch = Stopwatch.StartNew();
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                5_000,
                regions:
                [
                    "westeurope",
                    "swedencentral",
                    "centraleurope",
                    "uksouth",
                ]),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 10_000),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 10_000),
                PlannerTestData.Pool("sub-c", "centraleurope", "3", 10_000),
                PlannerTestData.Pool("sub-d", "uksouth", "4", 10_000),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.25,
                minPools: 4,
                l99Seconds: 0));
        stopwatch.Stop();

        Assert.AreEqual(4, plan.Pools.Count);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsLessThan(
            10,
            stopwatch.Elapsed.TotalSeconds,
            $"Four-pool planning took {stopwatch.Elapsed}.");
    }

    [TestMethod]
    public void ThroughputEstimator_NormalizesSubscriptionAndRegion()
    {
        var spread = ThroughputEstimator.Estimate(
            [
                new PoolAttemptLoad(
                    new PoolKey("ABC", " West Europe ", "1", "Standard_D4s_v5"),
                    15),
                new PoolAttemptLoad(
                    new PoolKey("abc", "westeurope", "2", "Standard_D4s_v5"),
                    15),
            ]);

        Assert.AreEqual(1, spread.Buckets.Count(bucket =>
            bucket.Limit == "ArmWrites"));
        Assert.AreEqual(1, spread.Buckets.Count(bucket =>
            bucket.Limit == "NetworkWrites"));
        Assert.AreEqual(1, spread.Buckets.Count(bucket =>
            bucket.Limit == "ComputePutVm"));
        Assert.AreEqual(
            30,
            spread.Buckets.Single(bucket =>
                bucket.Limit == "NetworkWrites").Calls);
    }

    [TestMethod]
    public void CreatePlan_MultiSessionTranchesPreserveEveryPlaceAndBoundOffsets()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(5, placesPerHost: 4),
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 100)],
            parameters: new PlannerParameters(
                batchSizeFraction: 0.25,
                l99Seconds: 0));

        Assert.AreEqual(
            plan.Specification.RequiredPlaces,
            plan.Batches.Sum(batch => batch.PlannedPlaces));
        Assert.AreEqual(
            plan.Pools[0].AttemptVms,
            plan.Batches.Sum(batch => batch.AttemptVms));
        Assert.IsTrue(plan.Batches.All(batch =>
            batch.ReleaseOffsetSeconds <= plan.Spread.SpreadSeconds));
    }

    [TestMethod]
    public void CreatePlan_LateStartIsReportedAndNotFeasible()
    {
        var now = new DateTimeOffset(
            2035,
            1,
            15,
            8,
            50,
            0,
            TimeSpan.Zero);
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: now));

        Assert.IsTrue(plan.Start.IsLate);
        Assert.AreEqual(
            "InsufficientLeadTime",
            plan.Start.RiskCode);
        Assert.IsFalse(plan.IsFeasible);
        Assert.AreEqual("GEMETEN", plan.Start.ModelLabel);
    }

    [TestMethod]
    public void CreatePlan_OverflowingLeadTimeIsReportedWithoutThrowing()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(1),
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 10)],
            parameters: new PlannerParameters(
                l99Seconds: long.MaxValue));

        Assert.IsNull(plan.Start.StartUtc);
        Assert.AreEqual(
            "LeadTimeOverflow",
            plan.Start.IndeterminateReasonCode);
        Assert.IsFalse(plan.IsFeasible);
    }

    [TestMethod]
    public void CreatePlan_LongMaxTimesDoNotOverflowValidityOrStart()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(1),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    10,
                    validitySeconds: long.MaxValue),
            ],
            parameters: new PlannerParameters(
                l99Seconds: long.MaxValue,
                planningTimeUtc: new DateTimeOffset(
                    2035,
                    1,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(
            "LeadTimeOverflow",
            plan.Start.IndeterminateReasonCode);
        Assert.IsFalse(plan.PoolDispositions[0].ReasonCodes.Contains(
            "K1AnswerExpired"));
    }

    [TestMethod]
    public void PlannerParameters_RejectsAvdHostPoolLimitAbovePlatformMaximum()
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new PlannerParameters(maxHostsPerPool: 10_001));
    }

    [TestMethod]
    public void CreatePlan_ReportsConfiguredVmAdmissionCaps()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                maxVmsPerExam: 100,
                maxVmsPerSubscription: 50));

        Assert.IsFalse(plan.IsReleased);
        Assert.IsEmpty(plan.LimitViolations);
        Assert.IsLessThanOrEqualTo(100, plan.Pools.Sum(
            pool => pool.AttemptVms));
        Assert.IsTrue(plan.Pools
            .GroupBy(pool => pool.Pool.Key.SubscriptionId)
            .All(group => group.Sum(pool => pool.AttemptVms) <= 50));
    }

    [TestMethod]
    public void CreatePlan_OnePlaceOverTwoPools_IsPlanned()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(1),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 10),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 10),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.5,
                minPools: 2,
                l99Seconds: 0));

        Assert.AreEqual(0, plan.UnassignedPlaces);
        Assert.AreEqual(1, plan.Pools.Sum(pool => pool.PlannedPlaces));
        Assert.IsEmpty(plan.LimitViolations);
    }

    [TestMethod]
    [DataRow(6L, 3L)]
    [DataRow(7L, 4L)]
    public void CreatePlan_RegionShare_SpreadsOverRegions(long places, long cap)
    {
        // Without the region ceiling the two cheapest pools would be two zones of one region.
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(places),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 10, price: 0.20m),
                PlannerTestData.Pool("sub-a", "westeurope", "2", 10, price: 0.21m),
                PlannerTestData.Pool("sub-a", "swedencentral", "1", 10, price: 0.40m),
            ],
            parameters: new PlannerParameters(maxPoolShare: 0.5, l99Seconds: 0, maxRegionShare: 0.5));

        Assert.AreEqual(0, plan.UnassignedPlaces);
        Assert.AreEqual(cap, plan.Pools
            .Where(pool => pool.Pool.Key.Region == "westeurope")
            .Sum(pool => pool.PlannedPlaces));
        Assert.IsFalse(plan.Uncovered.Any(risk => risk.Code == "RegionShareCeilingExceeded"));
    }

    [TestMethod]
    public void CreatePlan_RegionShare_LapsesWhenPlacesDoNotFitAndSaysSo()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(6),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 10),
                PlannerTestData.Pool("sub-a", "swedencentral", "1", 1),
            ],
            parameters: new PlannerParameters(maxPoolShare: 1, l99Seconds: 0, maxRegionShare: 0.5));

        Assert.AreEqual(0, plan.UnassignedPlaces);
        Assert.AreEqual(5, plan.Pools
            .Where(pool => pool.Pool.Key.Region == "westeurope")
            .Sum(pool => pool.PlannedPlaces));
        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "RegionShareCeilingExceeded" && risk.CommonFailureDomain == "westeurope"));
    }

    [TestMethod]
    public void CreatePlan_SizeShare_SpreadsOverSizes()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(10),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 10, price: 0.20m),
                PlannerTestData.Pool("sub-a", "swedencentral", "1", 10, price: 0.21m),
                PlannerTestData.Pool("sub-a", "westeurope", "1", 10, price: 0.40m, vmSize: "Standard_E4s_v5"),
            ],
            parameters: new PlannerParameters(maxPoolShare: 0.6, l99Seconds: 0, maxSizeShare: 0.5));

        Assert.AreEqual(0, plan.UnassignedPlaces);
        Assert.AreEqual(5, plan.Pools
            .Where(pool => pool.Pool.Key.VmSize.Equals("Standard_E4s_v5", StringComparison.OrdinalIgnoreCase))
            .Sum(pool => pool.PlannedPlaces));
        Assert.IsFalse(plan.Uncovered.Any(risk => risk.Code == "SizeShareCeilingExceeded"));
    }

    [TestMethod]
    public void CreatePlan_SubPercentShareUsesExactDecimalFloor()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 100),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 100),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.49999999999999994,
                l99Seconds: 0));

        Assert.AreEqual(2, plan.UnassignedPlaces);
        Assert.AreEqual(
            49,
            plan.Pools.Max(pool => pool.PlannedPlaces));
        Assert.AreEqual(
            "InsufficientBaseCapacity",
            plan.Buffer.Status.ToString());
    }

    [TestMethod]
    public void CreatePlan_ReportsSeatGroupsAndK1EntitlementCoverage()
    {
        var specification = new ExamSpecification(
            "exam-groups",
            100,
            1,
            new DateTimeOffset(2035, 1, 15, 9, 0, 0, TimeSpan.Zero),
            7_200,
            1_800,
            1_200,
            "Europe/Amsterdam",
            ["westeurope", "swedencentral"],
            "EU",
            new ExamImageProfile("image", "1", "C:\\RISE\\probe.ps1"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000099",
            [new SeatGroup("b", 60), new SeatGroup("a", 40)]);

        var plan = Planner.CreatePlan(
            specification,
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
                PlannerTestData.Pool("sub-c", "westeurope", "3", 200),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(
            100,
            plan.Pools.SelectMany(pool => pool.SeatGroups)
                .Sum(group => group.PlannedPlaces));
        Assert.IsTrue(plan.FailureDomains.All(coverage =>
            coverage.LargestEntitlementDomain != "None"));
        var region = plan.FailureDomains.Single(coverage =>
            coverage.Domain == FailureDomain.Region);
        Assert.AreEqual(50, region.EntitlementCoveragePercent, 1e-12);
    }

    [TestMethod]
    public void CreatePlan_HeadroomRiskRemainsVisibleWhenHeadroomIsPositive()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                headroomSeconds: 300));

        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "EngineFailureBeyondHeadroom"
            && risk.Explanation.Contains("300")));
    }

    [TestMethod]
    public void TextFormat_IsInvariantAcrossCultures()
    {
        var original = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture =
                CultureInfo.GetCultureInfo("nl-NL");
            var plan = Planner.CreatePlan(
                PlannerTestData.Exam(),
                [PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000)],
                parameters: new PlannerParameters(l99Seconds: 0));
            var dutch = TextPlanFormatter.Format(plan, false);
            var dutchJson = PlanJson.Serialize(plan);
            CultureInfo.CurrentCulture =
                CultureInfo.InvariantCulture;
            var invariantPlan = Planner.CreatePlan(
                PlannerTestData.Exam(),
                [PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000)],
                parameters: new PlannerParameters(l99Seconds: 0));
            var invariant = TextPlanFormatter.Format(
                invariantPlan,
                false);
            var explained = TextPlanFormatter.Format(
                invariantPlan,
                true);
            Assert.AreEqual(invariant, dutch);
            Assert.AreEqual(dutchJson, PlanJson.Serialize(invariantPlan));
            StringAssert.Contains(invariant, "99,9905 %");
            StringAssert.Contains(invariant, "970,5");
            StringAssert.Contains(invariant, "1.000");
            StringAssert.Contains(invariant, "Batches");
            StringAssert.Contains(
                explained,
                "sub-a|westeurope|1|standard_d4s_v5");
            StringAssert.Contains(
                explained,
                "ArmWrites:sub-a");
            Assert.IsFalse(invariant.Contains("Tranches"));
            Assert.IsFalse(invariant.Contains("99,9902%"));
        }
        finally
        {
            CultureInfo.CurrentCulture = original;
        }
    }

    [TestMethod]
    public void Planner_CanonicalizesUnorderedSpecificationLists()
    {
        ExamSpecification MakeSpec(
            string[] regions,
            string[] classes,
            SeatGroup[] groups)
        {
            return new ExamSpecification(
                "exam-order",
                100,
                1,
                new DateTimeOffset(
                    2035,
                    1,
                    15,
                    9,
                    0,
                    0,
                    TimeSpan.Zero),
                7_200,
                1_800,
                1_200,
                "Europe/Amsterdam",
                regions,
                "EU",
                new ExamImageProfile(
                    "image",
                    "1",
                    "C:\\RISE\\probe.ps1"),
                classes,
                new ExamWorkload(4, 16, 0, 128),
                "00000000-0000-0000-0000-000000000088",
                groups);
        }

        var first = MakeSpec(
            ["westeurope", "swedencentral"],
            ["E6", "E5"],
            [new SeatGroup("a", 40), new SeatGroup("b", 60)]);
        var second = MakeSpec(
            [" Sweden Central ", "WestEurope"],
            ["E5", "E6"],
            [new SeatGroup("b", 60), new SeatGroup("a", 40)]);
        var pools = new[]
        {
            PlannerTestData.Pool(
                "SUB-A",
                "West Europe",
                "1",
                200),
            PlannerTestData.Pool(
                "sub-b",
                "swedencentral",
                "2",
                200),
        };
        var parameters = new PlannerParameters(l99Seconds: 0);

        var firstPlan = Planner.CreatePlan(first, pools, parameters: parameters);
        var secondPlan = Planner.CreatePlan(
            second,
            pools.Reverse(),
            parameters: parameters);

        Assert.AreEqual(
            PlanJson.Serialize(firstPlan),
            PlanJson.Serialize(secondPlan));
    }

    private static ThroughputBucketResult Bucket(
        SpreadPlan spread,
        string limit)
    {
        return spread.Buckets.Single(
            bucket => bucket.Limit == limit);
    }
}
