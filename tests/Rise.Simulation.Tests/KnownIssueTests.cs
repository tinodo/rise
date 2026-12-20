using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Simulation;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class KnownIssueTests
{
    [TestMethod]
    public void Healthy_UsesOneThousandVmHosts()
    {
        var scenario = SimulationScenarios.Create("healthy");

        Assert.AreEqual(1_000, scenario.RequiredPlaces);
        Assert.AreEqual(
            1,
            scenario.Specification.PlacesPerHost);
    }

    [TestMethod]
    [TestCategory("Slow")]
    public async Task Healthy_OneVmPerPlace_ReachesDeadline()
    {
        if (!string.Equals(
            Environment.GetEnvironmentVariable(
                "RISE_RUN_SLOW_SCENARIOS"),
            "1",
            StringComparison.Ordinal))
        {
            Assert.Inconclusive(
                "Set RISE_RUN_SLOW_SCENARIOS=1 to run 1,000 VM hosts.");
        }

        var scenario = SimulationScenarios.Create("healthy");
        var report = await new ExamSimulation().RunAsync(
            scenario,
            1);

        Assert.IsTrue(
            report.MetDeadline,
            $"Ready={report.ReadyAtDeadline}; "
            + $"states={string.Join(",", report.FinalStateCounts.Select(item => $"{item.State}/{item.Phase}:{item.Count}"))}");
        Assert.AreEqual(1, report.FinalSeats
            .Where(seat => seat.Role == Rise.Core.SeatRole.Exam)
            .Select(seat => seat.SeatNumber)
            .Min());
        Assert.AreEqual(0, report.DuplicateVmCount);
    }
}
