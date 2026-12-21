using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Distribution;
using Rise.Core.Selection;
using static Rise.Core.Tests.Selection.SelectionTestData;

namespace Rise.Core.Tests.Distribution;

[TestClass]
public sealed class PlanInputBuilderTests
{
    private static readonly WorkloadRequirements FourCores = new(4, 8, 16, 32);

    [TestMethod]
    public void Build_SharedLimits_BecomeOneBudgetEach()
    {
        var subnet = Subnet(
            "sweden",
            "swedencentral",
            egressPath: "hub-sweden",
            concurrentVms: 300,
            maxVms: 120,
            ipLimit: 251,
            ipCurrent: 11);
        var quota = Quota(
            "swedencentral",
            regionalLimit: 100,
            regionalCurrent: 20,
            families: [(DsFamily, 60, 10), (DasFamily, 40, 0)]);
        var set = CandidateBuilder.Build(
            FourCores,
            [subnet],
            [
                Catalog(
                    "swedencentral",
                    SubscriptionA,
                    Size("Standard_D4s_v5"),
                    Size("Standard_D8s_v5", vCpus: 8, memoryGiB: 32),
                    Size("Standard_D4as_v5", DasFamily)),
            ],
            [quota],
            [
                Prices(
                    "swedencentral",
                    ("Standard_D4s_v5", 0.2m),
                    ("Standard_D8s_v5", 0.4m),
                    ("Standard_D4as_v5", 0.19m)),
            ]);

        var (candidates, budgets) = PlanInputBuilder.Build(set, [quota]);

        Assert.AreEqual(9, candidates.Count);
        var byId = budgets.ToDictionary(budget => budget.Id);
        Assert.AreEqual(6, budgets.Count);
        Assert.AreEqual(80, byId[$"quota-region|{SubscriptionA}|swedencentral"].Capacity);
        Assert.AreEqual(50, byId[$"quota-family|{SubscriptionA}|swedencentral|{DsFamily.ToLowerInvariant()}"].Capacity);
        Assert.AreEqual(40, byId[$"quota-family|{SubscriptionA}|swedencentral|{DasFamily.ToLowerInvariant()}"].Capacity);
        Assert.AreEqual(227, byId[$"subnet-ips|{subnet.StableId}"].Capacity);
        Assert.AreEqual(120, byId[$"subnet-max|{subnet.StableId}"].Capacity);
        Assert.AreEqual(300, byId["egress|hub-sweden"].Capacity);

        var d8 = candidates.First(candidate => candidate.VmSize == "standard_d8s_v5");
        Assert.AreEqual(
            8,
            d8.Uses.Single(use => use.BudgetId.StartsWith("quota-region", StringComparison.Ordinal)).WeightPerVm);
        Assert.AreEqual(
            1,
            d8.Uses.Single(use => use.BudgetId.StartsWith("subnet-ips", StringComparison.Ordinal)).WeightPerVm);
        Assert.IsTrue(candidates.All(candidate => candidate.EgressEnvelopeKnown));

        var request = new PlanRequest(
            10,
            candidates,
            budgets,
            new PlannerSettings(8));
        Assert.AreEqual(9, request.Candidates.Count);
    }

    [TestMethod]
    public void Build_PathWithoutEnvelope_HasNoEgressBudgetAndIsNotKnown()
    {
        var subnet = Subnet("sweden", "swedencentral", concurrentVms: null);
        var quota = Quota("swedencentral", families: [(DsFamily, 100, 0)]);
        var set = CandidateBuilder.Build(
            FourCores,
            [subnet],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [quota],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        var (candidates, budgets) = PlanInputBuilder.Build(set, [quota]);

        Assert.IsFalse(candidates.Single().EgressEnvelopeKnown);
        Assert.IsFalse(budgets.Any(budget => budget.Kind == BudgetKind.EgressConcurrentVms));
        Assert.IsFalse(budgets.Any(budget => budget.Kind == BudgetKind.SubnetMaxVms));
    }

    [TestMethod]
    public void Build_SubnetsThatShareAPath_ShareTheEgressBudget()
    {
        var quota = Quota("swedencentral", families: [(DsFamily, 1_000, 0)]);
        var set = CandidateBuilder.Build(
            FourCores,
            [
                Subnet("one", "swedencentral", egressPath: "Hub", concurrentVms: 100),
                Subnet("two", "swedencentral", egressPath: "hub", concurrentVms: 80),
            ],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [quota],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        var (_, budgets) = PlanInputBuilder.Build(set, [quota]);

        var egress = budgets.Single(budget => budget.Kind == BudgetKind.EgressConcurrentVms);
        Assert.AreEqual("egress|hub", egress.Id);
        Assert.AreEqual(80, egress.Capacity);
        Assert.AreEqual(2, budgets.Count(budget => budget.Kind == BudgetKind.SubnetAddresses));
    }

    [TestMethod]
    public void Build_OneEnvelopeForAPath_ReachesEverySubnetOnThePath()
    {
        var quota = Quota("swedencentral", families: [(DsFamily, 1_000, 0)]);
        var set = CandidateBuilder.Build(
            FourCores,
            [
                Subnet("one", "swedencentral", egressPath: "hub", concurrentVms: 100),
                Subnet("two", "swedencentral", egressPath: "hub", concurrentVms: null),
            ],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [quota],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        var (candidates, budgets) = PlanInputBuilder.Build(set, [quota]);

        Assert.AreEqual(2, candidates.Count);
        Assert.IsTrue(candidates.All(candidate => candidate.EgressEnvelopeKnown));
        Assert.IsTrue(candidates.All(candidate =>
            candidate.Uses.Any(use => use.BudgetId == "egress|hub")));
        Assert.AreEqual(100, budgets.Single(budget => budget.Id == "egress|hub").Capacity);
    }

    [TestMethod]
    public void Build_EnvelopeWithMissingLimits_IsAGapButStillLimits()
    {
        var subnet = new DesignatedSubnet(
            SubnetId(SubscriptionA, "one"),
            "swedencentral",
            "hub",
            new EgressEnvelope(maxConcurrentVms: 100),
            null,
            SubnetProof.Proven,
            251,
            0);
        var quota = Quota("swedencentral", families: [(DsFamily, 1_000, 0)]);
        var set = CandidateBuilder.Build(
            FourCores,
            [subnet],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [quota],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        var (candidates, budgets) = PlanInputBuilder.Build(set, [quota]);

        Assert.IsFalse(candidates.Single().EgressEnvelopeKnown);
        Assert.IsTrue(budgets.Any(budget => budget.Kind == BudgetKind.EgressConcurrentVms));
    }

    [TestMethod]
    public void Build_MissingQuotaSnapshot_Throws()
    {
        var quota = Quota("swedencentral", families: [(DsFamily, 100, 0)]);
        var set = CandidateBuilder.Build(
            FourCores,
            [Subnet("sweden", "swedencentral")],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [quota],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        Assert.ThrowsExactly<ArgumentException>(() =>
            PlanInputBuilder.Build(set, []));
    }

    [TestMethod]
    public void FromRequirementsToPlan_SpreadsOverRegionsAndSizes()
    {
        var regions = new[] { "northeurope", "swedencentral", "germanywestcentral" };
        var sizes = new[]
        {
            Size("Standard_D4s_v5"),
            Size("Standard_D4as_v5", DasFamily),
            Size("Standard_D4ds_v5", "standardDDSv5Family"),
        };
        var subnets = regions.Select(region => Subnet(region, region)).ToArray();
        var catalogs = regions.Select(region =>
            Catalog(region, SubscriptionA, sizes)).ToArray();
        var quotas = regions.Select(region => Quota(
            region,
            regionalLimit: 400,
            families:
            [
                (DsFamily, 200, 0),
                (DasFamily, 200, 0),
                ("standardDDSv5Family", 200, 0),
            ])).ToArray();
        var prices = regions.Select(region => Prices(
            region,
            ("Standard_D4s_v5", 0.20m),
            ("Standard_D4as_v5", 0.18m),
            ("Standard_D4ds_v5", 0.22m))).ToArray();
        var set = CandidateBuilder.Build(FourCores, subnets, catalogs, quotas, prices);
        var (candidates, budgets) = PlanInputBuilder.Build(set, quotas);

        var plan = CandidatePlanner.Plan(new PlanRequest(
            60,
            candidates,
            budgets,
            new PlannerSettings(8)));

        Assert.AreEqual(PlanOutcome.FeasibleWithTarget, plan.Outcome);
        Assert.IsTrue(plan.Allocations.Select(item => item.Candidate.Region).Distinct().Count() >= 2);
        Assert.IsTrue(plan.Allocations.Select(item => item.Candidate.VmSize).Distinct().Count() >= 3);
        Assert.IsTrue(plan.Probability >= plan.TargetProbability);
        Assert.IsTrue(plan.ExpectedCost > 0);
    }
}
