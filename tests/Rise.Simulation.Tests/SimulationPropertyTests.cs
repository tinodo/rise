using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core;
using Rise.Core.Runtime;
using Rise.Simulation;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class SimulationPropertyTests
{
    [TestMethod]
    public async Task LateSuccess_NeverDuplicatesOrDeletesReadyVm()
    {
        var scenarios = new[] { "late-success" };
        var reports = new List<SimulationReport>();
        foreach (var scenario in scenarios)
        {
            for (var seed = 1; seed <= 1; seed++)
            {
                reports.Add(
                    await new ExamSimulation().RunAsync(
                        SimulationScenarios.Create(scenario),
                        seed));
            }
        }

        Assert.AreEqual(
            1,
            reports.Count);
        foreach (var report in reports)
        {
            Assert.IsTrue(report.MetDeadline, PropertySummary(report));
            Assert.AreEqual(
                0,
                report.DuplicateVmCount,
                report.Scenario);
            Assert.AreEqual(
                0,
                report.ReadyVmDeleteCount,
                report.Scenario);
            Assert.IsTrue(report.CallsByKind.Count > 0);
            foreach (var seat in report.AttemptsIssued
                .GroupBy(attempt => attempt.SeatNumber))
            {
                var ordered = seat
                    .OrderBy(attempt => attempt.Attempt)
                    .ToArray();
                Assert.AreEqual(
                    true,
                    Enumerable.Range(1, ordered.Length)
                        .Select(value => (int?)value)
                        .SequenceEqual(
                            ordered.Select(attempt =>
                                (int?)attempt.Attempt)),
                    $"Attempt sequence for {report.Scenario} seat "
                    + $"{seat.Key}.");
                Assert.AreEqual(
                    ordered.Length,
                    ordered.Select(attempt => attempt.VmName)
                        .Distinct(StringComparer.Ordinal)
                        .Count(),
                    $"Names for {report.Scenario} seat {seat.Key}.");
            }
        }
    }

    [TestMethod]
    public async Task RestartMidway_PropertiesRemainStable()
    {
        var report = await new ExamSimulation().RunAsync(
            SimulationScenarios.Create("restart-midway"),
            1);

        Assert.IsTrue(report.MetDeadline, PropertySummary(report));
        Assert.AreEqual(0, report.DuplicateVmCount);
        Assert.AreEqual(0, report.ReadyVmDeleteCount);
    }

    [TestMethod]
    public async Task SameSeedAndInput_ProduceByteStableReport()
    {
        var scenario = SimulationScenarios.Create("throttle-storm");
        var simulation = new ExamSimulation();

        var first = await simulation.RunAsync(scenario, 71);
        var second = await simulation.RunAsync(scenario, 71);
        var firstJson = JsonSerializer.Serialize(first);
        var secondJson = JsonSerializer.Serialize(second);

        Assert.AreEqual(firstJson, secondJson);
    }

    [TestMethod]
    public async Task EmptyGovernor_PerformsNoGatewayCall()
    {
        var scenario = SimulationScenarios.Create("healthy");
        var plan = Planner.CreatePlan(
            scenario.Specification,
            scenario.Pools,
            parameters: scenario.PlannerParameters);
        var clock = new VirtualClock(plan.Start.StartUtc!.Value);
        var store = new InMemorySeatStore();
        await store.SeedAsync(ReconcileExamState.FromPlan(plan));
        var azure = new SimulatedAzure(
            clock,
            scenario.Pools,
            scenario.Faults,
            1);
        var events = new SimulatedEventSink();
        var runner = new TickRunner(
            clock,
            store,
            azure,
            azure,
            new SimulatedAvdGateway(
                clock,
                azure,
                scenario.Faults,
                1),
            new SimulatedProbeGateway(
                clock,
                azure,
                scenario.Faults,
                1),
            new SimulatedIdentityGateway(
                clock,
                azure,
                scenario.Faults,
                1),
            events,
            initialGovernorState: GovernorSnapshot.Empty);

        _ = await runner.RunAsync(
            new TickRequest(
                plan.ExamId,
                scenario.ReconcileParameters,
                rolloutStartedAtUtc: clock.UtcNow),
            CancellationToken.None);

        Assert.AreEqual(0, azure.CallsByKind.Sum(call => call.Count));
        Assert.AreEqual(0, events.Events.Count);
    }

    private static string PropertySummary(SimulationReport report) =>
        $"{report.Scenario}/{report.Seed}: ready={report.ReadyAtDeadline}; "
        + $"duplicates={report.DuplicateVmCount}; "
        + $"states={string.Join(",", report.FinalStateCounts.Select(item => $"{item.State}:{item.Count}"))}";
}
