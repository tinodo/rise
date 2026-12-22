using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Distribution;
using Rise.Core.Selection;
using Rise.Core.Tests.Selection;

namespace Rise.Core.Tests.Distribution;

[TestClass]
public sealed class CandidatePlannerTests
{
    [TestMethod]
    public void Plan_AmpleCapacity_MeetsTheTargetAndSpreadsTheRisk()
    {
        var world = new World();
        foreach (var region in new[] { "swedencentral", "germanywestcentral" })
        {
            world.Pool(region, "s1", 0.20m);
            world.Pool(region, "s2", 0.21m);
            world.Pool(region, "s3", 0.22m);
            world.Pool(region, "s4", 0.23m);
        }

        var request = world.Request(40);
        var plan = CandidatePlanner.Plan(request);

        Assert.AreEqual(PlanOutcome.FeasibleWithTarget, plan.Outcome);
        Assert.IsTrue(plan.Probability >= plan.TargetProbability);
        Assert.IsTrue(plan.TotalVms > 40);
        AssertWithinBudgets(request, plan);
        var regions = plan.Allocations
            .GroupBy(item => item.Candidate.Region)
            .ToDictionary(group => group.Key, group => group.Sum(item => item.Vms));
        var sizes = plan.Allocations
            .GroupBy(item => item.Candidate.VmSize)
            .ToDictionary(group => group.Key, group => group.Sum(item => item.Vms));
        Assert.AreEqual(2, regions.Count);
        Assert.IsTrue(sizes.Count >= 3);
        Assert.IsTrue(regions.Values.All(vms => vms <= Math.Ceiling(0.5 * plan.TotalVms)));
        Assert.IsTrue(sizes.Values.All(vms => vms <= Math.Ceiling(0.4 * plan.TotalVms)));
        Assert.IsFalse(plan.Findings.Any(finding =>
            finding.Kind is PlanFindingKind.RegionShareLapsed
                or PlanFindingKind.SizeShareLapsed
                or PlanFindingKind.PackingOrderFallback));
        Assert.IsTrue(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.NotProvenAtScale));
    }

    [TestMethod]
    public void Plan_ZonesOfOneSize_GetAnEvenShare()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("germanywestcentral", "s1", 0.20m);
        var settings = new PlannerSettings(8, maxSizeShare: 1);

        var plan = CandidatePlanner.Plan(world.Request(20, settings));

        foreach (var region in plan.Allocations.GroupBy(item => item.Candidate.Region))
        {
            var perZone = region.Select(item => item.Vms).ToArray();
            Assert.AreEqual(3, perZone.Length);
            Assert.IsTrue(perZone.Max() - perZone.Min() <= 1);
        }
    }

    [TestMethod]
    public void Plan_Prices_FillTheCheapestRegionsUpToTheShareCeiling()
    {
        var world = new World();
        world.Pool("regionx", "x1", 0.10m);
        world.Pool("regiony", "y1", 0.20m);
        world.Pool("regionz", "z1", 0.30m);

        var plan = CandidatePlanner.Plan(world.Request(
            30,
            new PlannerSettings(8, maxSizeShare: 1)));

        var regions = plan.Allocations
            .GroupBy(item => item.Candidate.Region)
            .ToDictionary(group => group.Key, group => group.Sum(item => item.Vms));
        Assert.IsFalse(regions.ContainsKey("regionz"));
        Assert.AreEqual((long)Math.Ceiling(0.5 * plan.TotalVms), regions["regionx"]);
        Assert.AreEqual(plan.TotalVms - regions["regionx"], regions["regiony"]);
        Assert.IsFalse(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.RegionShareLapsed));
    }

    [TestMethod]
    public void Plan_ListsTheAllocationsCheapestFirst_NotByName()
    {
        var world = new World();
        world.Pool("regiona", "a1", 0.20m);
        world.Pool("regionb", "b1", 0.30m);
        world.Pool("regionc", "c1", 0.10m);

        var plan = CandidatePlanner.Plan(world.Request(
            30,
            new PlannerSettings(8, maxSizeShare: 1)));

        CollectionAssert.AreEqual(
            new[]
            {
                ("regionc", "1"), ("regionc", "2"), ("regionc", "3"),
                ("regiona", "1"), ("regiona", "2"), ("regiona", "3"),
            },
            plan.Allocations
                .Select(item => (item.Candidate.Region, item.Candidate.Zone))
                .ToArray());
        var prices = plan.Allocations
            .Select(item => item.Candidate.ExpectedPricePerHour)
            .ToArray();
        CollectionAssert.AreEqual(prices.Order().ToArray(), prices);
    }

    [TestMethod]
    public void Plan_FailureEvidence_MakesASizeLessAttractive()
    {
        var world = new World();
        world.Pool("region1", "s1", 0.20m);
        world.Pool(
            "region2",
            "s2",
            0.20m,
            evidence: new BufferEvidence(100, 50));
        world.Pool("region3", "s3", 0.20m);

        var plan = CandidatePlanner.Plan(world.Request(
            30,
            new PlannerSettings(8, maxSizeShare: 1)));

        CollectionAssert.AreEquivalent(
            new[] { "region1", "region3" },
            plan.Allocations
                .Select(item => item.Candidate.Region)
                .Distinct()
                .ToArray());
    }

    [TestMethod]
    public void Plan_OneRegionOnly_LapsesTheRegionShareAndSaysSo()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("swedencentral", "s2", 0.21m);
        world.Pool("swedencentral", "s3", 0.22m);

        var plan = CandidatePlanner.Plan(world.Request(20));

        Assert.AreEqual(PlanOutcome.FeasibleWithTarget, plan.Outcome);
        Assert.IsTrue(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.RegionShareLapsed));
        Assert.IsFalse(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.SizeShareLapsed));
    }

    [TestMethod]
    public void Plan_OneSizeOnly_LapsesTheSizeShareAndSaysSo()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("germanywestcentral", "s1", 0.20m);

        var plan = CandidatePlanner.Plan(world.Request(20));

        Assert.AreEqual(PlanOutcome.FeasibleWithTarget, plan.Outcome);
        Assert.IsTrue(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.SizeShareLapsed));
        Assert.IsFalse(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.RegionShareLapsed));
    }

    [TestMethod]
    public void Plan_NotEnoughCapacity_IsInfeasibleAndNamesTheMaximum()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m, regionVCpus: 40);
        world.Pool("germanywestcentral", "s1", 0.20m, regionVCpus: 40);

        var request = world.Request(50);
        var plan = CandidatePlanner.Plan(request);

        Assert.AreEqual(PlanOutcome.Infeasible, plan.Outcome);
        Assert.AreEqual(20, plan.MaximumByFilling);
        Assert.AreEqual(20, plan.TotalVms);
        Assert.AreEqual(0, plan.ExtraVms);
        Assert.AreEqual(30, plan.ShortfallVms);
        Assert.IsFalse(plan.CanStartWithoutDecision);
        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.MaximumBelowRequired);
        Assert.AreEqual(20, finding.Value);
        Assert.AreEqual(50, finding.OtherValue);
        AssertWithinBudgets(request, plan);
    }

    [TestMethod]
    public void Plan_CrossingLimits_FindsTheMaximumThatOneFillingOrderMisses()
    {
        // A uses both limits, B only the first and C only the second.
        // Placing A first would leave B and C without room.
        var budgets = new[]
        {
            new CapacityBudget("fam1", BudgetKind.FamilyVCpus, 40),
            new CapacityBudget("fam2", BudgetKind.FamilyVCpus, 1_000),
            new CapacityBudget("ip1", BudgetKind.SubnetAddresses, 10),
            new CapacityBudget("ip2", BudgetKind.SubnetAddresses, 1_000),
        };
        var candidates = new[]
        {
            Raw("a", 0.10m, [("fam1", 4), ("ip1", 1)]),
            Raw("b", 0.20m, [("fam1", 4), ("ip2", 1)]),
            Raw("c", 0.20m, [("fam2", 4), ("ip1", 1)]),
        };

        var request = new PlanRequest(
            15,
            candidates,
            budgets,
            new PlannerSettings(8));
        var plan = CandidatePlanner.Plan(request);

        Assert.AreEqual(20, plan.MaximumByFilling);
        Assert.AreNotEqual(PlanOutcome.Infeasible, plan.Outcome);
        AssertWithinBudgets(request, plan);
    }

    [TestMethod]
    public void Plan_UnprovenSubnetThatIsNeeded_IsNotQualified()
    {
        // The proven region holds 10 VMs. The 20 VMs need the unproven one.
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m, proven: false);
        world.Pool("germanywestcentral", "s1", 0.20m, regionVCpus: 40);

        var plan = CandidatePlanner.Plan(world.Request(
            15,
            new PlannerSettings(8, maxSizeShare: 1)));

        Assert.AreEqual(PlanOutcome.NotQualified, plan.Outcome);
        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.SubnetNotProven);
        Assert.AreEqual("swedencentral-avd", finding.Subject);
        Assert.IsFalse(plan.CanStartWithoutDecision);
    }

    [TestMethod]
    public void Plan_UnprovenSubnetThatIsNotNeeded_IsLeftOut()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.10m, proven: false);
        world.Pool("germanywestcentral", "s1", 0.20m);
        world.Pool("northeurope", "s1", 0.30m);

        var plan = CandidatePlanner.Plan(world.Request(
            20,
            new PlannerSettings(8, maxSizeShare: 1, provenScaleVms: 1_000)));

        Assert.AreEqual(PlanOutcome.FeasibleWithTarget, plan.Outcome);
        Assert.IsTrue(plan.CanStartWithoutDecision);
        Assert.IsFalse(plan.Allocations.Any(item =>
            item.Candidate.Region == "swedencentral"));
        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.UnqualifiedCandidatesLeftOut);
        Assert.AreEqual(1, finding.Value);
        Assert.AreEqual("swedencentral-avd", finding.Subject);
    }

    [TestMethod]
    public void Plan_PathWithoutEnvelopeThatIsNeeded_IsNotQualified()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m, envelope: false);
        world.Pool("germanywestcentral", "s1", 0.20m, regionVCpus: 40);

        var plan = CandidatePlanner.Plan(world.Request(
            15,
            new PlannerSettings(8, maxSizeShare: 1)));

        Assert.AreEqual(PlanOutcome.NotQualified, plan.Outcome);
        Assert.AreEqual(
            "egress-swedencentral",
            plan.Findings.Single(item =>
                item.Kind == PlanFindingKind.EgressEnvelopeMissing).Subject);
    }

    [TestMethod]
    public void Plan_AdditionalGap_IsNotQualified()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("germanywestcentral", "s1", 0.20m);
        var request = new PlanRequest(
            20,
            world.Candidates,
            world.Budgets,
            new PlannerSettings(8, maxSizeShare: 1),
            [new PlanFinding(PlanFindingKind.MissingPrerequisite, "image")]);

        var plan = CandidatePlanner.Plan(request);

        Assert.AreEqual(PlanOutcome.NotQualified, plan.Outcome);
        Assert.IsTrue(plan.Findings.Any(finding =>
            finding is { Kind: PlanFindingKind.MissingPrerequisite, Subject: "image" }));
    }

    [TestMethod]
    public void Plan_CostCeiling_HoldsThePlanBelowTheTarget()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("germanywestcentral", "s1", 0.20m);
        var settings = new PlannerSettings(
            8,
            maxSizeShare: 1,
            costCeiling: 50m);

        var plan = CandidatePlanner.Plan(world.Request(20, settings));

        // The conservative price is 0.30 an hour: 20 VMs cost 48 and a
        // 21st would pass the ceiling.
        Assert.AreEqual(PlanOutcome.FeasibleBelowTarget, plan.Outcome);
        Assert.AreEqual(20, plan.TotalVms);
        Assert.IsTrue(plan.Probability < plan.TargetProbability);
        Assert.IsTrue(plan.Findings.Any(finding =>
            finding.Kind == PlanFindingKind.BelowTargetByCost));
        Assert.AreEqual(48m, plan.ConservativeCost);
    }

    [TestMethod]
    public void Plan_CostCeilingBelowTheRequiredVms_IsOverTheCeiling()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("germanywestcentral", "s1", 0.20m);
        var settings = new PlannerSettings(
            8,
            maxSizeShare: 1,
            costCeiling: 47m);

        var plan = CandidatePlanner.Plan(world.Request(20, settings));

        Assert.AreEqual(PlanOutcome.FeasibleBelowTarget, plan.Outcome);
        Assert.AreEqual(20, plan.TotalVms);
        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.CostCeilingExceeded);
        Assert.AreEqual(4_800, finding.Value);
        Assert.AreEqual(4_700, finding.OtherValue);
        Assert.IsFalse(plan.CanStartWithoutDecision);
    }

    [TestMethod]
    public void Plan_CostCeilingThatOnlyTrimsTheExtraVms_StillMeetsTheTarget()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool("germanywestcentral", "s1", 0.20m);
        var settings = new PlannerSettings(
            8,
            new BufferParameters(BufferMode.FixedPercentage, startBasisPoints: 10_000),
            maxSizeShare: 1,
            costCeiling: 70m);

        var plan = CandidatePlanner.Plan(world.Request(20, settings));

        // The policy wants 20 extra VMs (40 in total). 29 VMs cost 69.6
        // and a 30th would pass the ceiling.
        Assert.AreEqual(PlanOutcome.FeasibleWithTarget, plan.Outcome);
        Assert.AreEqual(29, plan.TotalVms);
        Assert.IsTrue(plan.Probability >= plan.TargetProbability);
        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.CostCeilingLimitsExtraVms);
        Assert.AreEqual(29, finding.Value);
        Assert.AreEqual(40, finding.OtherValue);
        Assert.IsFalse(plan.Findings.Any(item =>
            item.Kind is PlanFindingKind.BelowTargetByCost
                or PlanFindingKind.CostCeilingExceeded));
    }

    [TestMethod]
    public void Plan_PlacesWithoutObservations_SayThatTheProbabilityUsesThePrior()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        world.Pool(
            "germanywestcentral",
            "s1",
            0.20m,
            evidence: new BufferEvidence(500, 5));

        var plan = CandidatePlanner.Plan(world.Request(
            20,
            new PlannerSettings(8, maxSizeShare: 1)));

        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.NoObservations);
        Assert.AreEqual(1, finding.Value);
        Assert.AreEqual(2, finding.OtherValue);

        var observed = new World();
        observed.Pool("swedencentral", "s1", 0.20m, evidence: new BufferEvidence(500, 5));
        observed.Pool("germanywestcentral", "s1", 0.20m, evidence: new BufferEvidence(500, 5));
        var covered = CandidatePlanner.Plan(observed.Request(
            20,
            new PlannerSettings(8, maxSizeShare: 1)));
        Assert.IsFalse(covered.Findings.Any(item =>
            item.Kind == PlanFindingKind.NoObservations));
    }

    [TestMethod]
    public void Plan_ZonesOfTwoSubscriptionsInOneRegion_AssumeTheWorstCase()
    {
        var world = new World();
        world.Pool("swedencentral", "a", 0.20m);
        world.Pool(
            "swedencentral",
            "b",
            0.20m,
            subscription: SelectionTestData.SubscriptionB);

        var plan = CandidatePlanner.Plan(world.Request(
            30,
            new PlannerSettings(8, maxRegionShare: 1, maxSizeShare: 0.5)));

        var largestPerSubscription = plan.Allocations
            .GroupBy(item => item.Candidate.SubscriptionId)
            .Select(group => group
                .GroupBy(item => item.Candidate.Zone)
                .Max(zone => zone.Sum(item => item.Vms)))
            .Sum();
        var zone = plan.Scenarios.Single(item => item.Level == ScenarioLevel.Zone);
        Assert.AreEqual(2, plan.Allocations.Select(item => item.Candidate.SubscriptionId).Distinct().Count());
        Assert.AreEqual("swedencentral|?", zone.Domain);
        Assert.AreEqual(largestPerSubscription, zone.LostVms);
        Assert.IsTrue(plan.Findings.Any(item =>
            item.Kind == PlanFindingKind.ZoneMappingUnknown));
    }

    [TestMethod]
    public void Plan_UsedSizeWithoutConservativePrice_SaysSo()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m, conservative: false);
        world.Pool("germanywestcentral", "s2", 0.20m);

        var plan = CandidatePlanner.Plan(world.Request(
            20,
            new PlannerSettings(8, maxSizeShare: 1)));

        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.ConservativePriceMissing);
        Assert.AreEqual("s1", finding.Subject);
        Assert.AreEqual(1, finding.Value);
        Assert.IsNull(plan.ConservativeCost);
        Assert.IsTrue(plan.ExpectedCost > 0);
    }

    [TestMethod]
    public void Plan_CostCeilingWithAUsedSizeWithoutConservativePrice_IsNotQualified()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m, conservative: false);
        world.Pool("germanywestcentral", "s2", 0.20m);

        var plan = CandidatePlanner.Plan(world.Request(
            20,
            new PlannerSettings(8, maxSizeShare: 1, costCeiling: 1_000m)));

        Assert.AreEqual(PlanOutcome.NotQualified, plan.Outcome);
        Assert.IsTrue(plan.Findings.Any(item =>
            item.Kind == PlanFindingKind.ConservativePriceMissing));
    }

    [TestMethod]
    public void Plan_ProbeAttemptsThatWeighNothing_AreNoObservations()
    {
        var world = new World();
        world.Pool(
            "swedencentral",
            "s1",
            0.20m,
            evidence: new BufferEvidence(0, 0, 100, 1));
        world.Pool(
            "germanywestcentral",
            "s1",
            0.20m,
            evidence: new BufferEvidence(500, 5));

        var weightless = CandidatePlanner.Plan(world.Request(
            20,
            new PlannerSettings(
                8,
                new BufferParameters(probeWeight: 0),
                maxSizeShare: 1)));
        var weighted = CandidatePlanner.Plan(world.Request(
            20,
            new PlannerSettings(
                8,
                new BufferParameters(probeWeight: 0.5),
                maxSizeShare: 1)));

        var finding = weightless.Findings.Single(item =>
            item.Kind == PlanFindingKind.NoObservations);
        Assert.AreEqual(1, finding.Value);
        Assert.AreEqual(2, finding.OtherValue);
        Assert.IsFalse(weighted.Findings.Any(item =>
            item.Kind == PlanFindingKind.NoObservations));
    }

    [TestMethod]
    public void Plan_MoreVmsInARegionThanTheImageLimit_IsAFindingAndNoRefusal()
    {
        var world = new World();
        world.Pool("swedencentral", "s1", 0.20m);
        var limited = new PlannerSettings(
            8,
            maxRegionShare: 1,
            maxSizeShare: 1,
            maxVmsPerRegionAndImage: 20);
        var unlimited = new PlannerSettings(
            8,
            maxRegionShare: 1,
            maxSizeShare: 1);

        var plan = CandidatePlanner.Plan(world.Request(30, limited));
        var small = CandidatePlanner.Plan(world.Request(30, unlimited));

        Assert.AreNotEqual(PlanOutcome.Infeasible, plan.Outcome);
        Assert.IsTrue(plan.TotalVms >= 30);
        var finding = plan.Findings.Single(item =>
            item.Kind == PlanFindingKind.ImageLimitPerRegion);
        Assert.AreEqual("swedencentral", finding.Subject);
        Assert.AreEqual(plan.TotalVms, finding.Value);
        Assert.AreEqual(20, finding.OtherValue);
        Assert.IsFalse(small.Findings.Any(item =>
            item.Kind == PlanFindingKind.ImageLimitPerRegion));
    }

    [TestMethod]
    public void Plan_SpareZonesOfAnotherSubscription_AreAPossibleOverlap()
    {
        var world = new World();
        world.Pool("swedencentral", "a", 0.20m);
        world.Pool(
            "swedencentral",
            "b",
            0.90m,
            subscription: SelectionTestData.SubscriptionB);

        var plan = CandidatePlanner.Plan(world.Request(
            12,
            new PlannerSettings(8, maxRegionShare: 1, maxSizeShare: 1)));

        Assert.AreEqual(
            1,
            plan.Allocations.Select(item => item.Candidate.SubscriptionId).Distinct().Count());
        Assert.IsTrue(plan.Findings.Any(item =>
            item.Kind == PlanFindingKind.ZoneMappingUnknown));
    }

    [TestMethod]
    public void Plan_Scenarios_ShowWhatEachDomainTakes()
    {
        var world = new World();
        world.Pool("swedencentral", "a", 0.20m);
        world.Pool("germanywestcentral", "b", 0.20m);

        var plan = CandidatePlanner.Plan(world.Request(
            30,
            new PlannerSettings(8, maxSizeShare: 1)));

        var regionCap = (long)Math.Ceiling(0.5 * plan.TotalVms);
        var region = plan.Scenarios.Single(item => item.Level == ScenarioLevel.Region);
        var zone = plan.Scenarios.Single(item => item.Level == ScenarioLevel.Zone);
        var size = plan.Scenarios.Single(item => item.Level == ScenarioLevel.SizeInRegion);
        Assert.AreEqual(regionCap, region.LostVms);
        Assert.AreEqual(plan.TotalVms - regionCap, region.RemainingVms);
        Assert.AreEqual(2, region.DomainsBreachingTheRequirement);
        Assert.IsFalse(region.SurvivesWithoutHeadroom);
        Assert.IsTrue(region.RecoverableWithinQuota);
        Assert.AreEqual((long)Math.Ceiling(regionCap / 3.0), zone.LostVms);
        Assert.AreEqual(regionCap, size.LostVms);
    }

    [TestMethod]
    public void Plan_SameRequest_GivesTheSamePlan()
    {
        var world = new World();
        foreach (var region in new[] { "swedencentral", "germanywestcentral", "northeurope" })
        {
            world.Pool(region, "s1", 0.20m);
            world.Pool(region, "s2", 0.20m);
            world.Pool(region, "s3", 0.21m);
        }

        var first = CandidatePlanner.Plan(world.Request(37));
        var second = CandidatePlanner.Plan(world.Request(37));

        Assert.AreEqual(first.Outcome, second.Outcome);
        Assert.AreEqual(first.TotalVms, second.TotalVms);
        Assert.AreEqual(first.Probability, second.Probability);
        CollectionAssert.AreEqual(
            first.Allocations.Select(item => (item.Candidate.Id, item.Vms)).ToArray(),
            second.Allocations.Select(item => (item.Candidate.Id, item.Vms)).ToArray());
    }

    [TestMethod]
    public void Plan_RandomWorlds_KeepToTheLimitsAndTheirOwnClaims()
    {
        var random = new Random(20261221);
        for (var round = 0; round < 120; round++)
        {
            var world = new World();
            var regionCount = random.Next(1, 5);
            for (var region = 0; region < regionCount; region++)
            {
                var sizeCount = random.Next(1, 5);
                var regionVCpus = random.Next(8, 400);
                var ips = random.Next(2, 200);
                for (var size = 0; size < sizeCount; size++)
                {
                    world.Pool(
                        $"region{region}",
                        $"size{size}",
                        0.10m + (random.Next(0, 20) / 100m),
                        regionVCpus: regionVCpus,
                        sizeVCpus: random.Next(4, 300),
                        ips: ips,
                        vCpus: random.Next(1, 4) * 2,
                        zones: random.Next(0, 3) == 0
                            ? new[] { "none" }
                            : new[] { "1", "2", "3" },
                        proven: random.Next(0, 5) != 0);
                }
            }

            var required = random.Next(1, 120);
            var request = world.Request(required);
            var plan = CandidatePlanner.Plan(request);
            var again = CandidatePlanner.Plan(request);
            var label = $"round {round}";

            AssertWithinBudgets(request, plan);
            Assert.AreEqual(plan.TotalVms, again.TotalVms, label);
            Assert.IsTrue(plan.MaximumByFilling <= plan.MaximumUpperBound, label);
            if (plan.Outcome == PlanOutcome.Infeasible)
            {
                Assert.IsTrue(plan.MaximumByFilling < required, label);
                continue;
            }

            Assert.IsTrue(plan.TotalVms >= required, label);
            Assert.IsTrue(plan.TotalVms <= plan.MaximumByFilling, label);
            Assert.IsTrue(
                plan.Probability >= plan.TargetProbability - 1e-9
                    || plan.Findings.Any(finding =>
                        finding.Kind is PlanFindingKind.BelowTargetByCapacity
                            or PlanFindingKind.BelowTargetByBufferPolicy
                            or PlanFindingKind.BelowTargetByCost),
                label);
        }
    }

    [TestMethod]
    public void Plan_SmallRandomProblems_TheMaximumLiesBetweenTheBounds()
    {
        var random = new Random(731);
        var below = 0;
        for (var round = 0; round < 200; round++)
        {
            var problem = RandomProblem(random);
            var request = new PlanRequest(
                1,
                problem.Candidates,
                problem.Budgets,
                new PlannerSettings(8));

            var plan = CandidatePlanner.Plan(request);
            var truth = BruteForceMaximum(problem.Candidates, problem.Budgets);

            Assert.IsTrue(
                plan.MaximumByFilling <= truth,
                $"round {round}: filling {plan.MaximumByFilling}, truth {truth}");
            Assert.IsTrue(
                truth <= plan.MaximumUpperBound,
                $"round {round}: truth {truth}, upper {plan.MaximumUpperBound}");
            if (plan.MaximumByFilling < truth)
            {
                below++;
            }
        }

        // The filling is a heuristic: it may stay below the true maximum, but not often.
        Assert.IsTrue(below <= 10, $"the filling stayed below the true maximum in {below} of 200 problems");
    }

    [TestMethod]
    public void PlanRequest_InconsistentInput_IsRejected()
    {
        var budget = new CapacityBudget("fam", BudgetKind.FamilyVCpus, 100);
        var other = new CapacityBudget("fam2", BudgetKind.FamilyVCpus, 100);
        var settings = new PlannerSettings(8);

        // The same candidate twice.
        Assert.ThrowsExactly<ArgumentException>(() => new PlanRequest(
            1,
            [Raw("a", 0.1m, [("fam", 4)]), Raw("a", 0.1m, [("fam", 4)])],
            [budget],
            settings));

        // A budget that does not exist.
        Assert.ThrowsExactly<ArgumentException>(() => new PlanRequest(
            1,
            [Raw("a", 0.1m, [("missing", 4)])],
            [budget],
            settings));

        // Two budgets of one kind for one candidate.
        Assert.ThrowsExactly<ArgumentException>(() => new PlanRequest(
            1,
            [Raw("a", 0.1m, [("fam", 4), ("fam2", 4)])],
            [budget, other],
            settings));

        // One cohort with two different pieces of evidence.
        Assert.ThrowsExactly<ArgumentException>(() => new PlanRequest(
            1,
            [
                Raw("a", 0.1m, [("fam", 4)]),
                Raw("b", 0.1m, [("fam", 4)], new BufferEvidence(10, 1), "a"),
            ],
            [budget],
            settings));

        // The zones of one size in one subnet with different prices.
        Assert.ThrowsExactly<ArgumentException>(() => new PlanRequest(
            1,
            [
                Raw("a", 0.1m, [("fam", 4)]),
                Raw("c", 0.2m, [("fam", 4)], null, "a"),
            ],
            [budget],
            settings));

        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() => new PlanRequest(
            0,
            [Raw("a", 0.1m, [("fam", 4)])],
            [budget],
            settings));
    }

    private static PlanCandidate Raw(
        string name,
        decimal price,
        (string Budget, long Weight)[] uses,
        BufferEvidence? evidence = null,
        string? sameSizeAs = null)
    {
        var size = sameSizeAs ?? name;
        return new PlanCandidate(
            "candidate-" + name,
            "subnet-" + size,
            SelectionTestData.SubscriptionA,
            "swedencentral",
            "none",
            "size-" + size,
            "family-" + size,
            4,
            price,
            price,
            "USD",
            evidence ?? BufferEvidence.None,
            false,
            "path",
            true,
            uses.Select(use => new BudgetUse(use.Budget, use.Weight)));
    }

    private static (List<PlanCandidate> Candidates, List<CapacityBudget> Budgets)
        RandomProblem(Random random)
    {
        var regions = random.Next(1, 3);
        var budgets = new List<CapacityBudget>();
        var perRegionFamily = new List<string>[regions];
        var perRegionIp = new List<string>[regions];
        for (var region = 0; region < regions; region++)
        {
            perRegionFamily[region] = [];
            perRegionIp[region] = [];
            for (var index = 0; index < random.Next(1, 3); index++)
            {
                var id = $"fam-{region}-{index}";
                budgets.Add(new CapacityBudget(id, BudgetKind.FamilyVCpus, random.Next(0, 24)));
                perRegionFamily[region].Add(id);
            }

            for (var index = 0; index < random.Next(1, 3); index++)
            {
                var id = $"ip-{region}-{index}";
                budgets.Add(new CapacityBudget(id, BudgetKind.SubnetAddresses, random.Next(0, 10)));
                perRegionIp[region].Add(id);
            }
        }

        var egress = new List<string>();
        for (var index = 0; index < random.Next(1, 3); index++)
        {
            var id = $"egress-{index}";
            budgets.Add(new CapacityBudget(id, BudgetKind.EgressConcurrentVms, random.Next(0, 10)));
            egress.Add(id);
        }

        var candidates = new List<PlanCandidate>();
        var count = random.Next(2, 6);
        for (var index = 0; index < count; index++)
        {
            var region = random.Next(0, regions);
            var weight = random.Next(1, 4) * 2;
            var uses = new List<BudgetUse>
            {
                new(perRegionFamily[region][random.Next(perRegionFamily[region].Count)], weight),
            };
            if (random.Next(0, 4) != 0)
            {
                uses.Add(new BudgetUse(perRegionIp[region][random.Next(perRegionIp[region].Count)], 1));
            }

            if (random.Next(0, 3) == 0)
            {
                uses.Add(new BudgetUse(egress[random.Next(egress.Count)], 1));
            }

            candidates.Add(new PlanCandidate(
                $"candidate-{index}",
                $"subnet-{index}",
                SelectionTestData.SubscriptionA,
                $"region{region}",
                "none",
                $"size-{index}",
                $"family-{index}",
                weight,
                0.1m + (index / 100m),
                0.1m + (index / 100m),
                "USD",
                BufferEvidence.None,
                false,
                "path",
                true,
                uses));
        }

        return (candidates, budgets);
    }

    private static long BruteForceMaximum(
        IReadOnlyList<PlanCandidate> candidates,
        IReadOnlyList<CapacityBudget> budgets)
    {
        var remaining = budgets.ToDictionary(
            budget => budget.Id,
            budget => budget.Capacity,
            StringComparer.Ordinal);
        return Search(0, 0);

        long Search(int index, long placed)
        {
            if (index == candidates.Count)
            {
                return placed;
            }

            var candidate = candidates[index];
            var most = long.MaxValue;
            foreach (var use in candidate.Uses)
            {
                most = Math.Min(most, remaining[use.BudgetId] / use.WeightPerVm);
            }

            long best = 0;
            for (var vms = 0L; vms <= most; vms++)
            {
                foreach (var use in candidate.Uses)
                {
                    remaining[use.BudgetId] -= vms * use.WeightPerVm;
                }

                best = Math.Max(best, Search(index + 1, placed + vms));
                foreach (var use in candidate.Uses)
                {
                    remaining[use.BudgetId] += vms * use.WeightPerVm;
                }
            }

            return best;
        }
    }

    private static void AssertWithinBudgets(
        PlanRequest request,
        CandidatePlan plan)
    {
        var used = new Dictionary<string, long>(StringComparer.Ordinal);
        foreach (var allocation in plan.Allocations)
        {
            Assert.IsTrue(allocation.Vms > 0);
            foreach (var use in allocation.Candidate.Uses)
            {
                used[use.BudgetId] = used.GetValueOrDefault(use.BudgetId)
                    + (allocation.Vms * use.WeightPerVm);
            }
        }

        foreach (var budget in request.Budgets)
        {
            Assert.IsTrue(
                used.GetValueOrDefault(budget.Id) <= budget.Capacity,
                $"{budget.Id}: {used.GetValueOrDefault(budget.Id)} of {budget.Capacity}");
        }

        Assert.AreEqual(plan.TotalVms, plan.Allocations.Sum(item => item.Vms));
    }

    private sealed class World
    {
        private readonly Dictionary<string, CapacityBudget> _budgets =
            new(StringComparer.Ordinal);

        public List<PlanCandidate> Candidates { get; } = [];

        public IReadOnlyCollection<CapacityBudget> Budgets => _budgets.Values;

        public World Pool(
            string region,
            string size,
            decimal price,
            long regionVCpus = 10_000,
            long sizeVCpus = 10_000,
            long ips = 10_000,
            int vCpus = 4,
            string[]? zones = null,
            bool proven = true,
            bool envelope = true,
            BufferEvidence? evidence = null,
            bool conservative = true,
            string subscription = SelectionTestData.SubscriptionA)
        {
            var tag = subscription == SelectionTestData.SubscriptionA
                ? string.Empty
                : "-b";
            var regionBudget = $"quota-region|{region}{tag}";
            var familyBudget = $"quota-family|{region}{tag}|{size}";
            var ipBudget = $"subnet-ips|{region}{tag}";
            Add(regionBudget, BudgetKind.RegionalVCpus, regionVCpus);
            Add(familyBudget, BudgetKind.FamilyVCpus, sizeVCpus);
            Add(ipBudget, BudgetKind.SubnetAddresses, ips);
            foreach (var zone in zones ?? ["1", "2", "3"])
            {
                Candidates.Add(new PlanCandidate(
                    $"{region}|avd{tag}|{zone}|{size}",
                    $"{region}-avd{tag}",
                    subscription,
                    region,
                    zone,
                    size,
                    size,
                    vCpus,
                    price,
                    conservative ? price * 1.5m : null,
                    "USD",
                    evidence ?? BufferEvidence.None,
                    !proven,
                    $"egress-{region}",
                    envelope,
                    [
                        new BudgetUse(regionBudget, vCpus),
                        new BudgetUse(familyBudget, vCpus),
                        new BudgetUse(ipBudget, 1),
                    ]));
            }

            return this;
        }

        public PlanRequest Request(long required, PlannerSettings? settings = null)
        {
            return new PlanRequest(
                required,
                Candidates,
                Budgets,
                settings ?? new PlannerSettings(8));
        }

        private void Add(string id, BudgetKind kind, long capacity)
        {
            _budgets[id] = _budgets.TryGetValue(id, out var existing)
                ? new CapacityBudget(id, kind, Math.Min(existing.Capacity, capacity))
                : new CapacityBudget(id, kind, capacity);
        }
    }
}
