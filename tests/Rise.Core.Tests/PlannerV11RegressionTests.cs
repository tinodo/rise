using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Plan;

namespace Rise.Core.Tests;

[TestClass]
public sealed class PlannerV11RegressionTests
{
    [TestMethod]
    public void SharedCohort_TwoPoolsUseOneBetaBinomialDistribution()
    {
        var cohort = CohortKey.ForBatchSize(
            "westeurope",
            "Standard_D4s_v5",
            250);
        var inputs = new[]
        {
            new PoolBufferInput(
                new PoolKey("sub-a", "westeurope", "1", "Standard_D4s_v5"),
                500,
                BufferEvidence.None,
                44,
                cohortKey: cohort),
            new PoolBufferInput(
                new PoolKey("sub-b", "westeurope", "2", "Standard_D4s_v5"),
                500,
                BufferEvidence.None,
                45,
                cohortKey: cohort),
        };

        // RISE-K-BUFFER-MODEL-v2.0.py: one BetaBinomial(1089, 2, 98)
        // distribution gives P(X <= 89) = 0.9973803402935761.
        Assert.AreEqual(
            0.9973803402935761,
            MultiPoolBufferCalculator.CalculateProbability(inputs),
            1e-11);

        var atTarget = inputs
            .Select((input, index) => new PoolBufferInput(
                input.Pool,
                input.RequiredVms,
                input.Evidence,
                index == 0 ? 66 : 66,
                input.Parameters,
                cohort))
            .ToArray();

        // Python beta_binomial_shortfall: P(X <= 132) for 1,132 trials.
        Assert.AreEqual(
            0.9999049570084951,
            MultiPoolBufferCalculator.CalculateProbability(atTarget),
            1e-11);
    }

    [TestMethod]
    public void MultiPoolSearch_TwoPoolsUsesRealQuotaAndFinds90()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    500),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    590),
            ],
            parameters: TestParameters());

        // RISE-K-BUFFER-MODEL-v2.0.py with two independent
        // BetaBinomial cohorts:
        // P(k=89, split 0/89)=0.9998937048740433;
        // P(k=90, split 0/90)=0.9999071679912965.
        Assert.AreEqual(90, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.9999071679912965,
            plan.Buffer.SuccessProbability,
            1e-11);
        Assert.AreEqual(
            0,
            plan.Pools.Single(pool =>
                pool.Pool.Key.SubscriptionId == "sub-a").ExtraVms);
        Assert.AreEqual(
            90,
            plan.Pools.Single(pool =>
                pool.Pool.Key.SubscriptionId == "sub-b").ExtraVms);
    }

    [TestMethod]
    public void MultiPoolSearch_BadEvidenceFinds53RatherThan69()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(200),
            [
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "1",
                    1_000),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    1_000),
            ],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        100,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(
                        firstAttempts: 40,
                        firstFailures: 30)),
            ],
            new PlannerParameters(
                batchSizeFraction: 0.5,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        // Python model: west posterior (32,108), Sweden prior (2,98);
        // all 53 extras in the Sweden cohort gives 0.9999280839759316,
        // while k=52 gives 0.9998904047101321.
        Assert.AreEqual(53, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.9999280839759316,
            plan.Buffer.SuccessProbability,
            1e-11);
        Assert.AreEqual(
            0,
            plan.Pools.Single(pool =>
                pool.Pool.Key.Region == "westeurope").ExtraVms);
        Assert.AreEqual(
            53,
            plan.Pools.Single(pool =>
                pool.Pool.Key.Region == "swedencentral").ExtraVms);
    }

    [TestMethod]
    public void VmSize_IsNormalizedInPoolsAndCohorts()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    vmSize: "standard_d4s_v5"),
            ],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        250,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(
                        firstAttempts: 100,
                        firstFailures: 10)),
            ],
            TestParameters());

        Assert.AreEqual(
            "standard_d4s_v5",
            plan.Pools[0].Pool.Key.VmSize);
        Assert.AreEqual(173, plan.Buffer.ExtraVms);
        Assert.IsFalse(plan.Uncovered.Any(risk =>
            risk.Code == "UnmatchedCohortStatistics"));
    }

    [TestMethod]
    public void UnmatchedCohortStatistics_AreReported()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "swedencentral",
                        "Standard_D4s_v5",
                        25,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(100, 10)),
            ],
            TestParameters());

        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "UnmatchedCohortStatistics"
            && risk.Explanation.Contains(
                "swedencentral|standard_d4s_v5|1-25")));
    }

    [TestMethod]
    public void K1WithoutPlanningTime_IsNotReleased()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.IsFalse(plan.IsFeasible);
        Assert.IsFalse(plan.IsReleased);
        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "K1FreshnessTimeMissing"));
    }

    [TestMethod]
    public void K1ExpiredAtPlanningTime_IsExcluded()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool(
                    "sub-expired",
                    "westeurope",
                    "1",
                    200,
                    validitySeconds: 60),
                PlannerTestData.Pool(
                    "sub-valid",
                    "swedencentral",
                    "1",
                    200,
                    validitySeconds: 86_400_000),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2035,
                    1,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(
            1,
            plan.Pools.Count);
        Assert.AreEqual(
            "sub-valid",
            plan.Pools[0].Pool.Key.SubscriptionId);
        Assert.IsTrue(plan.PoolDispositions
            .Single(item =>
                item.Pool.Key.SubscriptionId == "sub-expired")
            .ReasonCodes.Contains("K1AnswerExpired"));
    }

    [TestMethod]
    public void StartTime_IsViableBeforeAllocationRanking()
    {
        var deadline = new DateTimeOffset(
            2035,
            1,
            15,
            9,
            0,
            0,
            TimeSpan.Zero);
        var specification = new ExamSpecification(
            "exam-timing",
            1_000,
            1,
            deadline,
            7_200,
            0,
            1_200,
            "Europe/Amsterdam",
            ["westeurope", "swedencentral", "centraleurope"],
            "EU",
            new ExamImageProfile(
                "image",
                "1",
                "C:\\RISE\\probe.ps1"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000811",
            [new SeatGroup("all", 1_000)]);
        var plan = Planner.CreatePlan(
            specification,
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.10m,
                    validitySeconds: 86_400_000),
                PlannerTestData.Pool(
                    "sub-a",
                    "swedencentral",
                    "2",
                    2_000,
                    0.11m,
                    validitySeconds: 86_400_000),
                PlannerTestData.Pool(
                    "sub-c",
                    "centraleurope",
                    "3",
                    2_000,
                    0.12m,
                    validitySeconds: 86_400_000),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: deadline.AddSeconds(-700)));

        CollectionAssert.AreEquivalent(
            new[] { "westeurope", "centraleurope" },
            plan.Pools.Select(pool =>
                pool.Pool.Key.Region).ToArray());
        Assert.IsLessThanOrEqualTo(650, plan.Spread.SpreadSeconds);
        Assert.IsTrue(plan.Start.StartUtc >= plan.Parameters.PlanningTimeUtc);
    }

    [TestMethod]
    public void FixedCount_UsesCountWithoutAdaptiveFloor()
    {
        var result = BufferPolicy.Calculate(
            1_000,
            BufferEvidence.None,
            new BufferParameters(
                BufferMode.FixedPercentage,
                fixedExtraVms: 7));

        Assert.AreEqual(7, result.ExtraVms);
        Assert.AreEqual(7, result.StartExtraVms);
        Assert.AreEqual(20, result.FloorExtraVms);
        Assert.IsFalse(result.Probability.MeetsTarget);
    }

    [TestMethod]
    public void WorkspaceHostPoolLimit_BlocksRelease()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                2_000)],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                maxHostsPerPool: 1,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.IsFalse(plan.IsReleased);
        Assert.IsTrue(plan.LimitViolations.Any(violation =>
            violation.Code == "MaxHostPoolsPerWorkspaceExceeded"));
    }

    [TestMethod]
    public void SinglePoolVmLimit_TruncatesBufferWithoutViolation()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(1_000),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                2_000)],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: 0,
                maxVmsPerExam: 1_100,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(100, plan.Buffer.ExtraVms);
        Assert.AreEqual(1_100, plan.Pools[0].AttemptVms);
        Assert.IsEmpty(plan.LimitViolations);
        Assert.AreEqual("VmLimitExhausted", plan.Buffer.CauseCode);
    }

    [TestMethod]
    public void HardVmLimits_CanMoveBufferToFeasiblePool()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(200),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    200),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    200),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                maxVmsPerSubscription: 169));

        Assert.IsFalse(plan.LimitViolations.Any());
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsTrue(plan.Pools
            .GroupBy(pool => pool.Pool.Key.SubscriptionId)
            .All(group => group.Sum(pool => pool.AttemptVms) <= 169));
    }

    [TestMethod]
    public void PerSubscriptionLimit_Rebalances632500Into566566()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    2_000,
                    0.20m),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                maxVmsPerSubscription: 600,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(
            2,
            plan.Pools.Count);
        Assert.AreEqual(132, plan.Buffer.ExtraVms);
        Assert.IsTrue(plan.Pools.All(pool => pool.AttemptVms <= 600));
        Assert.IsTrue(plan.Pools.Any(pool => pool.AttemptVms == 600));
        Assert.IsLessThan(
            632,
            plan.Pools.Max(pool => pool.AttemptVms));
    }

    [TestMethod]
    public void Planner_SharedRegionAndSize_Calculates132InsteadOf89()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.23m),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    2_000,
                    0.22m),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(2, plan.Pools.Count);
        Assert.AreEqual(132, plan.Buffer.ExtraVms);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
    }

    [TestMethod]
    public void Planner_SharedRegionAndSize_Calculates639AtFiveThousand()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(5_000),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    10_000,
                    0.23m),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    10_000,
                    0.22m),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(639, plan.Buffer.ExtraVms);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
    }

    [TestMethod]
    public void Planner_DifferentRegions_RemainIndependentAndUse89()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.23m),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    2_000,
                    0.22m),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.AreEqual(89, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.999901541565921,
            plan.Buffer.SuccessProbability,
            1e-11);
    }

    [TestMethod]
    public void Planner_PoolGranularity_KeepsSameRegionPoolsIndependent()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    2_000),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                cohortKeyLevel: CohortKeyLevel.Pool));

        Assert.AreEqual(89, plan.Buffer.ExtraVms);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
    }

    [TestMethod]
    public void BelowTarget_WarnReleasesButRemainsNotFeasible()
    {
        var plan = CreateFixedTwoPercentPlan(BelowTargetAction.Warn);

        Assert.IsFalse(plan.Buffer.MeetsTarget);
        Assert.IsFalse(plan.IsFeasible);
        Assert.IsTrue(plan.IsReleased);
        Assert.IsTrue(plan.HasBelowTargetWarning);
    }

    [TestMethod]
    public void PlannerParameters_BelowTargetActionDefaultsToWarn()
    {
        Assert.AreEqual(
            BelowTargetAction.Warn,
            PlannerParameters.Default.BelowTargetAction);
    }

    [TestMethod]
    public void BelowTarget_BlockDoesNotRelease()
    {
        var plan = CreateFixedTwoPercentPlan(BelowTargetAction.Block);

        Assert.IsFalse(plan.Buffer.MeetsTarget);
        Assert.IsFalse(plan.IsFeasible);
        Assert.IsFalse(plan.IsReleased);
        Assert.IsFalse(plan.HasBelowTargetWarning);
        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "BelowTargetBlocked"));
    }

    [TestMethod]
    public void WarnPolicy_DoesNotReleaseWhenPlacesAreUnassigned()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    49),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    49),
            ],
            parameters: TestParameters());

        Assert.AreEqual(2, plan.UnassignedPlaces);
        Assert.IsFalse(plan.IsReleased);
        Assert.IsFalse(plan.HasBelowTargetWarning);
        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "BelowTargetNotReleased"));
        var text = TextPlanFormatter.Format(plan, false);
        StringAssert.Contains(text, "niet vrijgegeven");
        Assert.IsFalse(text.Contains(
            "vrijgegeven met een waarschuwing"));
    }

    [TestMethod]
    public void HardVmCap_RemovesCandidateBeforeRanking()
    {
        // SciPy beta-binomial convolution for AC's actual batch classes:
        // 52 attempts in 26-100 and 61 attempts in 1-25 at k=13 gives
        // 0.9999169352351627, so AC now fits the 115-VM exam cap.
        var plan = Planner.CreatePlan(
            Exam(100, ["westeurope", "swedencentral", "centraleurope"]),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    200,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-c",
                    "westeurope",
                    "2",
                    200,
                    0.11m),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "1",
                    200,
                    0.90m),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                maxVmsPerExam: 115));

        CollectionAssert.AreEquivalent(
            new[] { "sub-a", "sub-c" },
            plan.Pools.Select(pool =>
                pool.Pool.Key.SubscriptionId).ToArray());
        Assert.IsTrue(plan.IsFeasible);
        Assert.IsEmpty(plan.LimitViolations);
        Assert.AreEqual(13, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.9999169352351627,
            plan.Buffer.SuccessProbability,
            1e-12);
    }

    [TestMethod]
    public void NoTargetMatch_EqualProbabilityChoosesCheapestBeforeKey()
    {
        var plan = Planner.CreatePlan(
            Exam(100, ["west1", "west2", "west3"]),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "west1",
                    "1",
                    200,
                    0.30m),
                PlannerTestData.Pool(
                    "sub-b",
                    "west2",
                    "1",
                    200,
                    0.20m),
                PlannerTestData.Pool(
                    "sub-c",
                    "west3",
                    "1",
                    200,
                    0.10m),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    startBasisPoints: 200)));

        Assert.IsFalse(plan.Buffer.MeetsTarget);
        CollectionAssert.AreEquivalent(
            new[] { "sub-b", "sub-c" },
            plan.Pools.Select(pool =>
                pool.Pool.Key.SubscriptionId).ToArray());
    }

    [TestMethod]
    public void PreferredPools_PrecedeCostAfterTargetGate()
    {
        var preferred = Planner.CreatePlan(
            Exam(100, ["westeurope", "swedencentral"]),
            [
                PlannerTestData.Pool(
                    "sub-cheap",
                    "westeurope",
                    "1",
                    200,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-preferred",
                    "swedencentral",
                    "1",
                    200,
                    0.20m),
                PlannerTestData.Pool(
                    "sub-other",
                    "westeurope",
                    "2",
                    200,
                    0.30m),
            ],
            parameters: TestParameters(
                preferredPools: ["sub-preferred", "sub-cheap"]));

        Assert.IsTrue(preferred.Buffer.MeetsTarget);
        CollectionAssert.AreEquivalent(
            new[] { "sub-preferred", "sub-cheap" },
            preferred.Pools
                .Select(pool => pool.Pool.Key.SubscriptionId)
                .ToArray());
        Assert.IsTrue(preferred.Decisions.Any(decision =>
            decision.Subject == "pool-order"
            && decision.Choice.Contains("preferred")));
    }

    [TestMethod]
    public void PreferredPools_CannotOverrideTargetProbability()
    {
        var plan = Planner.CreatePlan(
            Exam(
                100,
                ["westeurope", "swedencentral", "centraleurope"]),
            [
                PlannerTestData.Pool(
                    "sub-preferred",
                    "westeurope",
                    "1",
                    50,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-fallback",
                    "swedencentral",
                    "1",
                    200,
                    0.20m),
                PlannerTestData.Pool(
                    "sub-alternative",
                    "centraleurope",
                    "2",
                    200,
                    0.30m),
            ],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        100,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(
                        firstAttempts: 300,
                        firstFailures: 300)),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                maxVmsPerExam: 120,
                preferredPools: ["sub-preferred", "sub-fallback"]));

        Assert.IsTrue(plan.Buffer.MeetsTarget);
        var selected = plan.Pools
            .Select(pool => pool.Pool.Key.SubscriptionId)
            .ToArray();
        Assert.IsFalse(
            selected.Contains("sub-preferred"),
            string.Join(", ", selected));
    }

    [TestMethod]
    public void MultipleSeatGroups_AddUncoveredBufferRisk()
    {
        var specification = new ExamSpecification(
            "exam-multi-group",
            100,
            1,
            new DateTimeOffset(2035, 1, 15, 9, 0, 0, TimeSpan.Zero),
            7_200,
            1_800,
            1_200,
            "Europe/Amsterdam",
            ["westeurope", "swedencentral"],
            "EU",
            new ExamImageProfile(
                "image",
                "1",
                "C:\\RISE\\probe.ps1"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000777",
            [new SeatGroup("a", 50), new SeatGroup("b", 50)]);
        var plan = Planner.CreatePlan(
            specification,
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(l99Seconds: 0));

        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "BufferNotCalculatedPerSeatGroup"));
    }

    [TestMethod]
    public void SearchBoundary_FivePoolsDoesNotDiscoverAc()
    {
        var plan = Planner.CreatePlan(
            Exam(
                100,
                ["region-a", "region-b", "region-c", "region-d", "region-e"]),
            [
                PlannerTestData.Pool("sub-a", "region-a", "1", 57, 0.10m),
                PlannerTestData.Pool("sub-b", "region-b", "1", 50, 0.11m),
                PlannerTestData.Pool("sub-c", "region-c", "1", 56, 0.12m),
                PlannerTestData.Pool("sub-d", "region-d", "1", 50, 0.13m),
                PlannerTestData.Pool("sub-e", "region-e", "1", 50, 0.14m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.5,
                minPools: 2,
                l99Seconds: 0));

        var selected = plan.Pools
            .Select(pool => pool.Pool.Key.SubscriptionId)
            .Order(StringComparer.Ordinal)
            .ToArray();
        CollectionAssert.AreNotEquivalent(
            new[] { "sub-a", "sub-c" },
            selected);
        Assert.IsFalse(plan.Buffer.MeetsTarget);
        CollectionAssert.AreEquivalent(
            new[] { "sub-a", "sub-b" },
            selected);
    }

    [TestMethod]
    public void CohortClass_BoundariesUsePi69Labels()
    {
        var classes = new[]
        {
            BatchSizeClassRules.FromBatchSize(1),
            BatchSizeClassRules.FromBatchSize(25),
            BatchSizeClassRules.FromBatchSize(26),
            BatchSizeClassRules.FromBatchSize(100),
            BatchSizeClassRules.FromBatchSize(101),
            BatchSizeClassRules.FromBatchSize(250),
            BatchSizeClassRules.FromBatchSize(251),
            BatchSizeClassRules.FromBatchSize(1_000),
            BatchSizeClassRules.FromBatchSize(1_001),
        }.Select(item => item.StableId).ToArray();

        CollectionAssert.AreEqual(
            new[]
            {
                "1-25",
                "1-25",
                "26-100",
                "26-100",
                "101-250",
                "101-250",
                "251-1000",
                "251-1000",
                "1001+",
            },
            classes);
    }

    [TestMethod]
    public void CohortLookup_UsesClassAndAggregatesAllUtcDays()
    {
        var day1 = CohortKey.ForClass(
            " West Europe ",
            "Standard_D4s_v5",
            "101-250",
            utcDay: new DateOnly(2035, 1, 1));
        var day2 = CohortKey.ForClass(
            "westeurope",
            "Standard_D4s_v5",
            "101-250",
            utcDay: new DateOnly(2035, 1, 2));
        Assert.AreEqual(
            day1.EvidenceLookupId,
            day2.EvidenceLookupId);
        Assert.AreNotEqual(day1.StableId, day2.StableId);

        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(250),
            [PlannerTestData.Pool("sub-a", "westeurope", "1", 500)],
            [
                new CohortStatistics(
                    day1,
                    new BufferEvidence(100, 1, 40, 0)),
                new CohortStatistics(
                    day2,
                    new BufferEvidence(200, 2, 80, 0)),
            ],
            new PlannerParameters(
                batchSizeFraction: 1,
                l99Seconds: 0));

        Assert.AreEqual(
            300,
            plan.Pools[0].Evidence.FirstAttempts);
        Assert.AreEqual(
            3,
            plan.Pools[0].Evidence.FirstFailures);
        Assert.AreEqual(
            120,
            plan.Pools[0].Evidence.ProbeAttempts);
    }

    [TestMethod]
    public void CohortClassLimitChange_CreatesANewKey()
    {
        var original = CohortKey.ForBatchSize(
            "westeurope",
            "Standard_D4s_v5",
            200,
            batchSizeClassLimits: [25, 100, 250, 1_000]);
        var changed = CohortKey.ForBatchSize(
            "westeurope",
            "Standard_D4s_v5",
            200,
            batchSizeClassLimits: [25, 100, 150, 1_000]);

        Assert.AreEqual("101-250", original.BatchSizeClassName);
        Assert.AreEqual("151-1000", changed.BatchSizeClassName);
        Assert.AreNotEqual(
            original.EvidenceLookupId,
            changed.EvidenceLookupId);
    }

    [TestMethod]
    public void HistoricalNamedClass_IsPreservedAcrossLimitChanges()
    {
        var historical = CohortKey.ForClass(
            "westeurope",
            "Standard_D4s_v5",
            "101-250",
            utcDay: new DateOnly(2035, 1, 1));
        var current = CohortKey.ForBatchSize(
            "westeurope",
            "Standard_D4s_v5",
            200,
            batchSizeClassLimits: [25, 100, 150, 1_000]);

        Assert.AreEqual("101-250", historical.BatchSizeClassName);
        Assert.AreEqual("151-1000", current.BatchSizeClassName);
        Assert.AreNotEqual(
            historical.EvidenceLookupId,
            current.EvidenceLookupId);

        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(250),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                500)],
            [new CohortStatistics(
                historical,
                new BufferEvidence(300, 30))],
            new PlannerParameters(
                batchSizeFraction: 1,
                batchSizeClassLimits: [25, 100, 150, 1_000],
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(0, plan.Pools[0].Evidence.FirstAttempts);
        Assert.IsTrue(plan.Uncovered.Any(risk =>
            risk.Code == "UnmatchedCohortStatistics"));
    }

    [TestMethod]
    public void NumericHistoricalBatchSize_IsReclassifiedWithCurrentLimits()
    {
        var key = CohortKey.ForBatchSize(
            "westeurope",
            "Standard_D4s_v5",
            250,
            batchSizeClassLimits: [25, 100, 150, 1_000]);

        Assert.AreEqual("151-1000", key.BatchSizeClassName);
    }

    [TestMethod]
    public void CohortGranularity_RegionSizeNameHasLegacyAlias()
    {
        var parameters = new PlannerParameters(
            cohortKeyLevel: CohortKeyLevel.RegionVmSizeBatch);

        Assert.AreEqual(
            CohortKeyLevel.RegionSize,
            parameters.CohortGranularity);
        var json = PlanJson.Serialize(
            Planner.CreatePlan(
                PlannerTestData.Exam(100),
                [PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    200)],
                parameters: parameters));
        StringAssert.Contains(
            json,
            "\"cohortGranularity\": \"regionSize\"");
        Assert.IsFalse(json.Contains("\"cohortKeyLevel\""));
    }

    [TestMethod]
    public void BufferBasisPoints_AreCalculatedFromHostsOnly()
    {
        var result = BufferPolicy.Calculate(
            251,
            BufferEvidence.None,
            new BufferParameters(
                BufferMode.Adaptive,
                startBasisPoints: 300,
                floorBasisPoints: 200));

        Assert.AreEqual(8, result.StartExtraVms);
        Assert.AreEqual(6, result.FloorExtraVms);
    }

    [TestMethod]
    public void ProbeWeightOne_IsRejectedNormallyAndAllowedInSensitivity()
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new BufferParameters(probeWeight: 1));

        var sensitivity = new BufferParameters(
            probeWeight: 1,
            sensitivityMode: true);
        var result = BufferPolicy.Calculate(
            1_000,
            new BufferEvidence(probeAttempts: 300),
            sensitivity);

        Assert.AreEqual(35, result.ExtraVms);
        Assert.AreEqual(300, result.EffectiveAttempts);
    }

    [TestMethod]
    public void BatchClasses_UseTheActualHostBatchSizeForProbability()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(101),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        26,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(5_000, 0)),
            ],
            new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: 3)));

        // SciPy beta-binomial convolution: the 26-host batch uses the
        // strength-capped 5,000/0 posterior; the 25-host batches use the
        // prior, with all 3 extra attempts in the final 25-host cohort.
        Assert.AreEqual(3, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.8801851492189067,
            plan.Buffer.SuccessProbability,
            2e-12);
        Assert.IsFalse(plan.Buffer.MeetsTarget);
        CollectionAssert.AreEqual(
            new[] { 26L, 25L, 25L, 25L },
            plan.Batches.Select(batch =>
                batch.PlannedPlaces).ToArray());
    }

    [TestMethod]
    public void BatchClasses_InheritOneCohortWhenAllActualBatchesMatch()
    {
        var evidence = new BufferEvidence(5_000, 0);
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        25),
                    evidence),
            ],
            new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: 3)));

        Assert.AreEqual(
            BufferPolicy.CalculateProbability(
                100,
                3,
                evidence).Probability,
            plan.Buffer.SuccessProbability,
            1e-12);
    }

    [TestMethod]
    public void ScheduledSpread_IncludesLastBatchBucketCompletion()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    2_000,
                    0.20m),
            ],
            parameters: TestParameters());
        var finalBatch = plan.Batches.Last(batch =>
            batch.Pool.SubscriptionId == "sub-a");

        // ARM: 632 attempts in sub-a imply S=533 seconds. The shared
        // rollout releases the final 257-VM batch at 353.1360424 seconds,
        // and its refilled 160-token bucket needs another 204.875 seconds.
        Assert.AreEqual(132, plan.Buffer.ExtraVms);
        Assert.AreEqual(132, plan.Pools.Single(
            pool => pool.Pool.Key.SubscriptionId == "sub-a").ExtraVms);
        Assert.AreEqual(
            353.1360424028269,
            finalBatch.ReleaseOffsetSeconds,
            1e-9);
        Assert.AreEqual(558.0110424028269, plan.Spread.SpreadSeconds, 1e-9);
        Assert.AreEqual(
            plan.Specification.DeadlineUtc.AddSeconds(
                -(plan.Specification.PreBufferSeconds
                    + plan.Spread.SpreadSeconds)),
            plan.Start.StartUtc);
    }

    [TestMethod]
    public void ScheduledSpread_SelectsViableBufferDistribution()
    {
        var specification = PlannerTestData.Exam();
        var planningTime = specification.DeadlineUtc
            .AddSeconds(-specification.PreBufferSeconds - 500);
        var plan = Planner.CreatePlan(
            specification,
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.10m,
                    validitySeconds: 315_360_000),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    2_000,
                    0.20m,
                    validitySeconds: 315_360_000),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: planningTime));

        Assert.IsTrue(
            plan.Buffer.MeetsTarget,
            $"{plan.Buffer.SuccessProbability} / {plan.Buffer.TargetProbability}; extra {plan.Buffer.ExtraVms}; {plan.Buffer.CauseCode}");
        Assert.IsTrue(plan.Start.StartUtc >= planningTime);
        Assert.IsFalse(plan.Start.IsLate);
        Assert.IsTrue(plan.Pools.All(pool => pool.ExtraVms < 132));
        Assert.IsLessThanOrEqualTo(500, plan.Spread.SpreadSeconds);
    }

    [TestMethod]
    public void WorkspaceHostPoolLimit_RejectsAbovePlatformMaximum()
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new PlannerParameters(
                maxHostPoolsPerWorkspace: 401));
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new PlannerParameters(
                maxHostPoolsPerWorkspace: 2_000));
    }

    [TestMethod]
    public void WorkspaceHostPoolLimit_AllowsBufferInRemainingPool()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                1_000)],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                maxHostsPerPool: 100,
                maxHostPoolsPerWorkspace: 2,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: 100)));

        Assert.AreEqual(100, plan.Buffer.ExtraVms);
        Assert.AreEqual(2, plan.Pools[0].HostPools.Count);
        Assert.IsEmpty(plan.LimitViolations);
        Assert.IsTrue(plan.IsReleased);
    }

    [TestMethod]
    public void SubscriptionCap_IsAppliedDuringBaseAllocation()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    2_000,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "westeurope",
                    "2",
                    2_000,
                    0.20m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.8,
                l99Seconds: 0,
                maxVmsPerSubscription: 600,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        CollectionAssert.AreEqual(
            new long[] { 600, 400 },
            plan.Pools
                .OrderBy(pool =>
                    pool.Pool.Key.SubscriptionId,
                    StringComparer.Ordinal)
                .Select(pool => pool.PlannedPlaces)
                .ToArray());
        Assert.IsTrue(plan.Pools.All(pool =>
            pool.AttemptVms <= 600));
        Assert.AreEqual(0, plan.UnassignedPlaces);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
    }

    [TestMethod]
    public void SubscriptionGuid_UsesOneCanonicalCapBucket()
    {
        const string dashed = "00000000-0000-0000-0000-000000000123";
        const string compact = "00000000000000000000000000000123";
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    dashed,
                    "westeurope",
                    "1",
                    2_000),
                PlannerTestData.Pool(
                    compact,
                    "westeurope",
                    "2",
                    2_000),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: 0,
                maxVmsPerSubscription: 600,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(dashed, plan.Pools[0].Pool.Key.SubscriptionId);
        Assert.AreEqual(
            600,
            plan.Pools.Sum(pool => pool.RequiredVms));
        Assert.AreEqual(400, plan.UnassignedPlaces);
        Assert.IsFalse(plan.IsReleased);
    }

    [TestMethod]
    public void PreferredPools_UseListedAmountsAfterTargetGate()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-listed",
                    "westeurope",
                    "1",
                    2_000,
                    0.80m),
                PlannerTestData.Pool(
                    "sub-cheap",
                    "westeurope",
                    "2",
                    2_000,
                    0.10m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.8,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                preferredPools: ["sub-listed", "sub-cheap"]));

        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.AreEqual(
            800,
            plan.Pools.Single(pool =>
                pool.Pool.Key.SubscriptionId == "sub-listed")
                .PlannedPlaces);
        Assert.AreEqual(
            200,
            plan.Pools.Single(pool =>
                pool.Pool.Key.SubscriptionId == "sub-cheap")
                .PlannedPlaces);
        var text = TextPlanFormatter.Format(plan, true);
        StringAssert.Contains(text, "voorkeurslijst in volgorde en hoeveelheid");
        Assert.IsFalse(text.Contains("preferred pool list precedes cost"));
    }

    [TestMethod]
    public void CostRotations_CanSelectThreePoolsBeforeTwo()
    {
        var plan = Planner.CreatePlan(
            Exam(100, ["region"]),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "region",
                    "1",
                    30,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "region",
                    "2",
                    40,
                    0.20m),
                PlannerTestData.Pool(
                    "sub-c",
                    "region",
                    "3",
                    200,
                    1.00m),
                PlannerTestData.Pool(
                    "sub-d",
                    "region",
                    "4",
                    200,
                    1.20m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.6,
                minPools: 2,
                l99Seconds: 0,
                batchSizeClassLimits: [100],
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    startBasisPoints: 200)));

        Assert.AreEqual(
            3,
            plan.Pools.Count,
            string.Join(
                ", ",
                plan.Pools.Select(pool =>
                    $"{pool.Pool.Key.SubscriptionId}:{pool.PlannedPlaces}")));
        CollectionAssert.AreEquivalent(
            new[] { "sub-a", "sub-b", "sub-c" },
            plan.Pools
                .Select(pool => pool.Pool.Key.SubscriptionId)
                .ToArray());
    }

    [TestMethod]
    public void CalculatedMode_UsesConstrainedQuotaMinimum()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    500),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    590),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.Calculated)));

        // scipy beta-binomial convolution for 500/500:
        // split 0/89 = 0.9998937048740433;
        // split 0/90 = 0.9999071679912965.
        Assert.AreEqual(90, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            0.9999071679912965,
            plan.Buffer.SuccessProbability,
            1e-11);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
    }

    [TestMethod]
    public void CompositionComparison_AppliesTargetBeforeTolerance()
    {
        // Independent two-host SciPy values from round 2:
        // cheap split 0.998629702969105 (below target);
        // alternative 0.998629702969689 (above target). Their distance is
        // inside the 1e-12 floating-point equality tolerance.
        const double target = 0.998629702969370;
        Assert.AreEqual(
            1,
            Planner.CompareCompositionProbability(
                0.998629702969689,
                0.998629702969105,
                target));
        Assert.AreEqual(
            -1,
            Planner.CompareCompositionProbability(
                0.998629702969105,
                0.998629702969689,
                target));
    }

    [TestMethod]
    public void FixedCount_ClampsBeforeProbabilityForOneAndTwoPools()
    {
        var pools = new PoolCapacityAnswer[]
        {
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                2_000),
            PlannerTestData.Pool(
                "sub-b",
                "swedencentral",
                "2",
                2_000),
        };
        var parameters = new PlannerParameters(
            l99Seconds: 0,
            maxVmsPerExam: 150,
            planningTimeUtc: new DateTimeOffset(
                2034,
                12,
                1,
                0,
                0,
                0,
                TimeSpan.Zero),
            buffer: new BufferParameters(
                BufferMode.FixedPercentage,
                fixedExtraVms: long.MaxValue));

        var single = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [pools[0]],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: parameters.L99Seconds,
                maxVmsPerExam: parameters.MaxVmsPerExam,
                planningTimeUtc: parameters.PlanningTimeUtc,
                buffer: parameters.Buffer));
        var multi = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            pools,
            parameters: parameters);

        Assert.AreEqual(50, single.Buffer.ExtraVms);
        Assert.AreEqual(50, multi.Buffer.ExtraVms);
        Assert.IsTrue(single.IsReleased);
        Assert.IsTrue(multi.IsReleased);
        Assert.AreEqual(150, single.Pools.Sum(pool => pool.AttemptVms));
        Assert.AreEqual(150, multi.Pools.Sum(pool => pool.AttemptVms));
        Assert.IsEmpty(single.LimitViolations);
        Assert.IsEmpty(multi.LimitViolations);
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => BufferPolicy.Calculate(
                100,
                BufferEvidence.None,
                parameters.Buffer));
    }

    [TestMethod]
    public void BatchClass_UsesPlacesButProbabilityUsesHosts()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                50,
                placesPerHost: 2),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        25,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(5_000, 0)),
            ],
            new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                batchSizeFraction: 1,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: 2),
                belowTargetAction: BelowTargetAction.Block));

        // PI-69 uses 50 places, hence class 26-100 and no evidence.
        // SciPy beta-binomial CDF(2; 27 host trials; a=2,b=98):
        // 0.969315499606592. The wrong 1-25/5,000-success posterior is
        // 0.9999964142490446.
        Assert.AreEqual(
            0.969315499606592,
            plan.Buffer.SuccessProbability,
            1e-12);
        Assert.IsFalse(plan.Buffer.MeetsTarget);
        Assert.IsFalse(plan.IsReleased);
    }

    [TestMethod]
    public void BatchClass_UsesOneToTwentyFiveWhenPlacesAreInClass()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                25,
                placesPerHost: 1),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        25,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(5_000, 0)),
            ],
            new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                batchSizeFraction: 1,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: 2)));

        Assert.AreEqual(
            0.9999964142490446,
            plan.Buffer.SuccessProbability,
            1e-12);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsTrue(plan.IsReleased);
    }

    [TestMethod]
    public void ScheduledSpread_CarriesQueueAndTokensWithinScope()
    {
        var pool = new PoolKey(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var batches = new[]
        {
            new PlannedBatch(1, 1, pool, 100, 100, 0, null),
            new PlannedBatch(2, 2, pool, 100, 100, 20, null),
        };

        // ARM calls: 700 at t=0 consume the 160-token burst and leave
        // 540/8=67.5 s of work. At t=20, 700 more calls join the queue,
        // so the final completion is 155 s, not 87.5 s with a reset burst.
        Assert.AreEqual(
            155,
            Planner.CalculateScheduledSpreadSeconds(batches),
            1e-10);

        var isolated = batches
            .Select((batch, index) => batch with
            {
                Pool = index == 0
                    ? pool
                    : new PoolKey(
                        "sub-b",
                        pool.Region,
                        pool.Zone,
                        pool.VmSize),
            })
            .ToArray();
        Assert.AreEqual(
            87.5,
            Planner.CalculateScheduledSpreadSeconds(isolated),
            1e-10);

        var reviewerBatches = new[]
        {
            new PlannedBatch(1, 1, pool, 208, 208, 0, null),
            new PlannedBatch(
                2,
                2,
                pool,
                340,
                340,
                183.218,
                null),
        };
        Assert.AreEqual(
            460.718,
            Planner.CalculateScheduledSpreadSeconds(
                reviewerBatches),
            1e-10);
    }

    [TestMethod]
    public void ScheduledSpread_FullBucketAfterIdleMatchesOldBound()
    {
        var pool = new PoolKey(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var batches = new[]
        {
            new PlannedBatch(1, 1, pool, 100, 100, 0, null),
            new PlannedBatch(2, 2, pool, 100, 100, 100, null),
        };

        Assert.AreEqual(
            167.5,
            Planner.CalculateScheduledSpreadSeconds(batches),
            1e-10);
    }

    [TestMethod]
    public void CompositionStrategies_DoNotAbortOtherFeasibleDistributions()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                300,
                regions: ["westeurope", "swedencentral", "centraleurope"]),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    101,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    200,
                    0.20m),
                PlannerTestData.Pool(
                    "sub-c",
                    "centraleurope",
                    "3",
                    100,
                    0.30m),
            ],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "swedencentral",
                        "Standard_D4s_v5",
                        75,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(25, 9)),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.33333334,
                minPools: 3,
                maxHostsPerPool: 100,
                maxHostPoolsPerWorkspace: 4,
                l99Seconds: 0,
                belowTargetAction: BelowTargetAction.Block,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(43, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            100,
            plan.Pools.Single(pool =>
                pool.Pool.Key.SubscriptionId == "sub-a").RequiredVms);
        // SciPy: 25 observations with 9 failures give posterior (11,114).
        // With 43 extras in B, independent 100/143/100 host cohorts have
        // probability 0.9999120487544707; k=42 is below 0.9999.
        Assert.AreEqual(
            143,
            plan.Pools.Single(pool =>
                pool.Pool.Key.SubscriptionId == "sub-b").AttemptVms);
        Assert.AreEqual(
            0.9999120487544707,
            plan.Buffer.SuccessProbability,
            1e-11);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsEmpty(plan.LimitViolations);
    }

    [TestMethod]
    public void CompositionStrategies_BlockWhenNoStrategyFits()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                300,
                regions: ["westeurope", "swedencentral", "centraleurope"]),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    101),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    101),
                PlannerTestData.Pool(
                    "sub-c",
                    "centraleurope",
                    "3",
                    101),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.33333334,
                minPools: 3,
                maxHostsPerPool: 100,
                maxHostPoolsPerWorkspace: 4,
                l99Seconds: 0,
                belowTargetAction: BelowTargetAction.Block,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(1, plan.Buffer.ExtraVms);
        Assert.IsFalse(plan.Buffer.MeetsTarget);
        Assert.IsFalse(plan.IsReleased);
    }

    [TestMethod]
    public void TargetSearch_IncreasesBufferToMeetStartTime()
    {
        var plan = CreateTimingConstrainedBufferPlan(110);

        // SciPy: the 53-total minimum reaches target but its S is 115.135s.
        // At 55, split 7/48 reaches 0.9999251 and S is 109.5s.
        Assert.AreEqual(55, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            7,
            plan.Pools.Single(pool =>
                pool.Pool.Key.Region == "westeurope").ExtraVms);
        Assert.AreEqual(
            48,
            plan.Pools.Single(pool =>
                pool.Pool.Key.Region == "swedencentral").ExtraVms);
        Assert.AreEqual(
            0.9999251,
            plan.Buffer.SuccessProbability,
            1e-7);
        Assert.AreEqual(109.5, plan.Spread.SpreadSeconds, 1e-10);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsTrue(plan.IsReleased);
    }

    [TestMethod]
    public void TargetSearch_KeepsMinimumWhenLeadTimeFits()
    {
        var plan = CreateTimingConstrainedBufferPlan(116);

        Assert.AreEqual(53, plan.Buffer.ExtraVms);
        Assert.AreEqual(
            115.1348814229249,
            plan.Spread.SpreadSeconds,
            1e-10);
        Assert.IsTrue(plan.Buffer.MeetsTarget);
        Assert.IsTrue(plan.IsReleased);
    }

    [TestMethod]
    public void BaseAllocation_ReservesHostsForMinPools()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                1_000,
                placesPerHost: 4),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    1_000,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    1_000,
                    0.20m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.999,
                minPools: 2,
                maxVmsPerExam: 250,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        CollectionAssert.AreEqual(
            new long[] { 996, 4 },
            plan.Pools
                .OrderBy(pool =>
                    pool.Pool.Key.SubscriptionId,
                    StringComparer.Ordinal)
                .Select(pool => pool.PlannedPlaces)
                .ToArray());
        Assert.AreEqual(0, plan.UnassignedPlaces);
        Assert.AreEqual(
            250,
            plan.Pools.Sum(pool => pool.RequiredVms));
    }

    [TestMethod]
    public void BaseAllocation_LeavesPlacesUnassignedWhenHostReserveCannotFit()
    {
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(
                1_000,
                placesPerHost: 4),
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    1_000,
                    0.10m),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    1_000,
                    0.20m),
            ],
            parameters: new PlannerParameters(
                maxPoolShare: 0.999,
                minPools: 2,
                maxVmsPerExam: 249,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero)));

        Assert.AreEqual(4, plan.UnassignedPlaces);
        Assert.AreEqual(
            249,
            plan.Pools.Sum(pool => pool.RequiredVms));
        Assert.IsFalse(plan.IsReleased);
    }

    [TestMethod]
    public void NearMaximumFixedCount_ClampsBeforeProbabilityWork()
    {
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                200)],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                maxVmsPerExam: 150,
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: long.MaxValue - 100)));
        stopwatch.Stop();

        Assert.AreEqual(50, plan.Buffer.ExtraVms);
        Assert.AreEqual(50, plan.Buffer.SinglePoolPolicyResult?.ExtraVms);
        Assert.IsLessThan(5, stopwatch.Elapsed.TotalSeconds);
        Assert.IsEmpty(plan.LimitViolations);
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => BufferPolicy.Calculate(
                100,
                BufferEvidence.None,
                new BufferParameters(
                    BufferMode.FixedPercentage,
                    fixedExtraVms: long.MaxValue - 100)));
    }

    private static ExaminationPlan CreateTimingConstrainedBufferPlan(
        long availableSeconds)
    {
        var specification = PlannerTestData.Exam(
            200,
            regions: ["westeurope", "swedencentral"]);
        return Planner.CreatePlan(
            specification,
            [
                PlannerTestData.Pool(
                    "sub-a",
                    "westeurope",
                    "1",
                    200,
                    validitySeconds: 315_360_000),
                PlannerTestData.Pool(
                    "sub-b",
                    "swedencentral",
                    "2",
                    200,
                    validitySeconds: 315_360_000),
            ],
            [
                new CohortStatistics(
                    CohortKey.ForBatchSize(
                        "westeurope",
                        "Standard_D4s_v5",
                        100,
                        utcDay: new DateOnly(2035, 1, 1)),
                    new BufferEvidence(40, 30)),
            ],
            new PlannerParameters(
                maxPoolShare: 0.5,
                minPools: 2,
                batchSizeFraction: 0.5,
                l99Seconds: 0,
                planningTimeUtc: specification.DeadlineUtc
                    .AddSeconds(
                        -(specification.PreBufferSeconds
                            + availableSeconds))));
    }

    private static ExaminationPlan CreateFixedTwoPercentPlan(
        BelowTargetAction belowTargetAction)
    {
        return Planner.CreatePlan(
            PlannerTestData.Exam(100),
            [
                PlannerTestData.Pool("sub-a", "westeurope", "1", 200),
                PlannerTestData.Pool("sub-b", "swedencentral", "2", 200),
            ],
            parameters: new PlannerParameters(
                l99Seconds: 0,
                planningTimeUtc: new DateTimeOffset(
                    2034,
                    12,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                buffer: new BufferParameters(
                    BufferMode.FixedPercentage,
                    startBasisPoints: 200),
                belowTargetAction: belowTargetAction));
    }

    private static PlannerParameters TestParameters(
        IEnumerable<string>? preferredPools = null)
    {
        return new PlannerParameters(
            l99Seconds: 0,
            planningTimeUtc: new DateTimeOffset(
                2034,
                12,
                1,
                0,
                0,
                0,
                TimeSpan.Zero),
            preferredPools: preferredPools);
    }

    private static ExamSpecification Exam(
        long places,
        string[] regions)
    {
        return new ExamSpecification(
            "exam-v11",
            places,
            1,
            new DateTimeOffset(2035, 1, 15, 9, 0, 0, TimeSpan.Zero),
            7_200,
            1_800,
            1_200,
            "Europe/Amsterdam",
            regions,
            "EU",
            new ExamImageProfile(
                "rise-exam-windows",
                "1.0.0",
                "C:\\RISE\\probe.ps1"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000777",
            [new SeatGroup("all", places)]);
    }
}
