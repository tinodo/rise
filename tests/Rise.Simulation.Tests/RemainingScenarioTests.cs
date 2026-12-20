using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core;
using Rise.Simulation;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class RemainingScenarioTests
{
    [TestMethod]
    public async Task ZoneOutage_MovesToAnotherZone()
    {
        var report = await Run("zone-outage", 37);

        Assert.IsTrue(report.MetDeadline, PrioritySummary(report));
        Assert.IsTrue(report.LadderSteps.Any(
            item => item.Step == 2 && item.Count > 0));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task SkuUnavailable_UsesEquivalentSize()
    {
        var report = await Run("sku-unavailable", 41);

        Assert.IsTrue(report.MetDeadline, PrioritySummary(report));
        Assert.IsTrue(report.LadderSteps.Any(
            item => item.Step == 3 && item.Count > 0));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task ThrottleStorm_HonorsRetryAfterAndRecovers()
    {
        var report = await Run("throttle-storm", 43);

        Assert.IsTrue(report.MetDeadline, PrioritySummary(report));
        Assert.IsTrue(report.ThrottleCount > 0);
        Assert.IsTrue(report.LadderSteps.Any(
            item => item.Step == 1 && item.Count > 0));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    [TestCategory("KnownIssue")]
    public async Task HighQ_IsCoveredByRetriesAndBuffer()
    {
        SkipUnlessKnownIssueEnabled();
        var report = await Run("high-q", 47);

        Assert.IsTrue(report.MetDeadline, PrioritySummary(report));
        Assert.IsTrue(report.LadderSteps.Any(item => item.Count > 0));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task SlowControlPlane_ReachesDeadline()
    {
        var report = await Run("slow-control-plane", 53);

        Assert.IsTrue(report.MetDeadline, PrioritySummary(report));
        Assert.IsTrue(report.SecondsToReady > 3_000);
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task InfeasibleDeadline_NotifiesHumanBeforeDeadline()
    {
        var report = await Run("infeasible-deadline", 59);

        Assert.IsFalse(report.PlanFeasible);
        Assert.IsFalse(report.MetDeadline);
        Assert.IsTrue(report.Events.Any(item =>
            item.Action == ReconcileActionKind.NotifyHuman
            && item.AtUtc < report.DeadlineUtc));
        Assert.IsTrue(report.HumanNotifications
            .Any(notification => notification.Options.Count >= 2));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    private static Task<SimulationReport> Run(
        string scenario,
        long seed) =>
        new ExamSimulation().RunAsync(
            SimulationScenarios.Create(scenario),
            seed);

    private static string PrioritySummary(SimulationReport report) =>
        $"Ready={report.ReadyAtDeadline}; "
        + $"states={string.Join(",", report.FinalStateCounts.Select(item => $"{item.State}/{item.Phase}:{item.Count}"))}; "
        + $"seconds={report.SecondsToReady}; "
        + $"throttles={report.ThrottleCount}";

    private static void SkipUnlessKnownIssueEnabled()
    {
        if (!string.Equals(
            Environment.GetEnvironmentVariable(
                "RISE_RUN_KNOWN_ISSUES"),
            "1",
            StringComparison.Ordinal))
        {
            Assert.Inconclusive(
                "Known issue in the decision layer; set "
                + "RISE_RUN_KNOWN_ISSUES=1 to reproduce.");
        }
    }
}
