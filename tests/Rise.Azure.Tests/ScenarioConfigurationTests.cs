using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Runner;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class ScenarioConfigurationTests
{
    private const string PublicSubscription =
        "00000000-0000-0000-0000-000000000000";

    private static readonly DateTimeOffset Now =
        new(
            2026,
            12,
            20,
            0,
            0,
            0,
            TimeSpan.Zero);

    [TestMethod]
    public void HealthyExample_SplitsEightVmsAcrossBothRegions()
    {
        var plan = Plan(
            "example-healthy.json");

        Assert.IsNotNull(plan.Start.StartUtc);
        Assert.IsTrue(
            plan.Start.StartUtc <= Now);
        Assert.IsTrue(
            Now - plan.Start.StartUtc
                <= TimeSpan.FromSeconds(5));
        Assert.AreEqual(
            8,
            plan.Pools.Sum(pool => pool.AttemptVms));
        Assert.AreEqual(
            4,
            plan.Pools
                .Where(pool =>
                    pool.Pool.Key.Region == "westeurope")
                .Sum(pool => pool.AttemptVms));
        Assert.AreEqual(
            4,
            plan.Pools
                .Where(pool =>
                    pool.Pool.Key.Region == "swedencentral")
                .Sum(pool => pool.AttemptVms));
        Assert.AreEqual(
            8,
            MaximumUniqueVmNames(
                plan,
                expectedFailedVmCount: 0));
    }

    [TestMethod]
    public void PolicyDenyExample_SelectsAllInitialVmsInCheaperRegion()
    {
        var fault = new RunnerFault(
            RunnerFaultKind.PolicyDeny,
            "swedencentral");
        var plan = Plan(
            "example-policy-deny.json",
            fault);

        Assert.AreEqual(
            8,
            plan.Pools
                .Where(pool =>
                    pool.Pool.Key.Region == "swedencentral")
                .Sum(pool => pool.AttemptVms));
        Assert.IsFalse(plan.Pools.Any(pool =>
            pool.Pool.Key.Region == "westeurope"
            && pool.AttemptVms > 0));
        Assert.AreEqual(2, plan.Pools.Count);
        Assert.AreEqual(
            16,
            MaximumUniqueVmNames(
                plan,
                expectedFailedVmCount: 8));
    }

    [TestMethod]
    public void OverstateQuotaExample_PlansTwelveVmsInWesteurope()
    {
        var fault = new RunnerFault(
            RunnerFaultKind.OverstateQuota,
            "westeurope",
            40);
        var plan = Plan(
            "example-overstate-quota.json",
            fault);

        Assert.AreEqual(
            12,
            plan.Pools
                .Where(pool =>
                    pool.Pool.Key.Region == "westeurope")
                .Sum(pool => pool.AttemptVms));
        Assert.IsFalse(plan.Pools.Any(pool =>
            pool.Pool.Key.Region == "swedencentral"
            && pool.AttemptVms > 0));
        Assert.AreEqual(
            6,
            plan.Pools.Single(pool =>
                    pool.Pool.Key.Region == "westeurope"
                    && pool.Pool.Key.Zone == "1")
                .AttemptVms);
        Assert.AreEqual(
            6,
            plan.Pools.Single(pool =>
                    pool.Pool.Key.Region == "westeurope"
                    && pool.Pool.Key.Zone == "2")
                .AttemptVms);
        Assert.AreEqual(
            14,
            MaximumUniqueVmNames(
                plan,
                expectedFailedVmCount: 2));
    }

    private static Rise.Core.ExaminationPlan Plan(
        string fileName,
        RunnerFault? fault = null)
    {
        var config = RunConfigurationReader.Read(
            Path.Combine(
                AppContext.BaseDirectory,
                fileName));
        RunnerSafetyPolicy.Validate(
            config,
            new HashSet<string>(
                [PublicSubscription],
                StringComparer.Ordinal),
            fault);
        var capacity = RunPlanner.DryRunCapacity(
            config,
            Now,
            fault);
        return RunPlanner.CreatePlan(
            config,
            capacity,
            Now);
    }

    private static long MaximumUniqueVmNames(
        Rise.Core.ExaminationPlan plan,
        int expectedFailedVmCount) =>
        plan.Pools.Sum(pool => pool.AttemptVms)
        + expectedFailedVmCount;
}
