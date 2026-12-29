using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Simulation;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class PriorityScenarioTests
{
    [TestMethod]
    public async Task PoolOutage_UsesLadderAndReachesDeadline()
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create("pool-outage"),
            23);

        Assert.IsTrue(report.MetDeadline, Summary(report));
        Assert.IsTrue(report.LadderSteps.Any(item => item.Count > 0));
        Assert.IsFalse(
            report.LadderSteps.Any(item => item.Step == 1));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task LateSuccess_AdoptsUncertainPutWithoutDuplicate()
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create("late-success"),
            29);

        Assert.IsTrue(report.MetDeadline, Summary(report));
        Assert.IsTrue(report.LadderSteps.Any(
            item => item.Step == 1 && item.Count > 0));
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task RestartMidway_PreservesStateWithoutDuplicate()
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create("restart-midway"),
            31);

        Assert.IsTrue(report.MetDeadline, Summary(report));
        Assert.IsNotNull(report.RunnerRestartAtUtc);
        Assert.AreEqual(0, report.DuplicateVmCount);
    }

    [TestMethod]
    public async Task OneHangingHost_DoesNotDelayTheExam()
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create("hanging-host", withReserves: false),
            23);

        Assert.IsTrue(report.MetDeadline, Summary(report));
    }

    [TestMethod]
    [DataRow("restart-hangs-20")]
    [DataRow("observation-loss")]
    public async Task GuestTrouble_NeitherStopsTheWaveNorReplacesHosts(string scenario)
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create(scenario, withReserves: false),
            23);

        Assert.IsTrue(report.MetDeadline, Summary(report));
        Assert.IsFalse(HasWaveStop(report), Summary(report));
        Assert.IsFalse(report.LadderSteps.Any(item => item.Step >= 7 && item.Count > 0), Summary(report));
    }

    [TestMethod]
    public async Task BadImage_StopsTheWave()
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create("bad-image"),
            23);

        Assert.IsTrue(HasWaveStop(report), Summary(report));
        Assert.AreEqual(0, report.ReadyAtDeadline, Summary(report));
    }

    private static bool HasWaveStop(SimulationReport report) =>
        report.HumanNotifications.Any(notification =>
            notification.ReasonCode.Contains("wave stop", StringComparison.Ordinal));

    private static string Summary(SimulationReport report) =>
        $"Ready={report.ReadyAtDeadline}; "
        + $"events={report.Events.Count}; "
        + $"calls={string.Join(",", report.CallsByKind.Select(item => $"{item.Kind}:{item.Count}"))}; "
        + $"states={string.Join(",", report.FinalStateCounts.Select(item => $"{item.State}/{item.Phase}:{item.Count}"))}; "
        + $"actions={string.Join(",", report.Events.GroupBy(item => item.Action).OrderBy(group => group.Key).Select(group => $"{group.Key}:{group.Count()}"))}; "
        + $"governor={string.Join(",", report.GovernorBuckets.Select(item => $"{item.Kind}:{item.AvailableTokens:F1}@{item.RetryAfterUtc:o}"))}; "
        + $"failures={string.Join(",", report.Events.Where(item => item.Failure is not null).GroupBy(item => item.Failure!.Signal?.Code ?? item.Failure.Reason?.ToString() ?? "unknown").Select(group => $"{group.Key}:{group.Count()}"))}; "
        + $"rules={string.Join(",", report.Events.Select(item => item.RuleOrParameter).Distinct().TakeLast(20))}; "
        + $"last={string.Join(",", report.ReadyPerMinute.TakeLast(5).Select(item => $"{item.AtUtc:o}:{item.Ready}"))}";

}
