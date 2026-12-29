using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Simulation;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class FuzzTests
{
    [TestMethod]
    [TestCategory("Fuzz")]
    public async Task Fuzz_200Seeds_CoverAllRuntimeInvariants()
    {
        var report = await new ExamFuzzer()
            .RunAsync(
                200,
                1,
                verifyDeterminism: false);

        Assert.AreEqual(200, report.Runs.Count);
        Assert.AreEqual(
            Enum.GetValues<FuzzInvariant>().Length,
            report.Invariants.Count);
        Assert.AreEqual(
            0,
            report.Invariants.Single(
                item =>
                    item.Invariant
                        == FuzzInvariant
                            .AttemptIdentity).Violations);
        Assert.AreEqual(
            0,
            report.Invariants.Single(
                item =>
                    item.Invariant
                        == FuzzInvariant
                            .ReadyVmPreservation).Violations);
        Assert.AreEqual(
            0,
            report.Invariants.Single(
                item =>
                    item.Invariant
                        == FuzzInvariant.CreationBound).Violations);
        Assert.AreEqual(
            0,
            report.Invariants.Single(
                item =>
                    item.Invariant
                        == FuzzInvariant
                            .NoUnexpectedException).Violations);
        Assert.AreEqual(
            0,
            report.Invariants.Single(
                item =>
                    item.Invariant
                        == FuzzInvariant
                            .GovernorPrevents429).Violations);
        foreach (var invariant in new[]
        {
            FuzzInvariant.QuiescentCompletion,
            FuzzInvariant.DefinitivePoolRejection,
            FuzzInvariant.DeterministicTrace,
            FuzzInvariant.TickBudget,
        })
        {
            Assert.AreEqual(
                0,
                report.Invariants.Single(
                    item => item.Invariant == invariant).Violations,
                $"{invariant} produced a violation.");
        }

        Assert.AreEqual(
            0,
            report.FaultClasses.Count,
            "Resolved fuzz fault classes reappeared: "
            + string.Join(
                ", ",
                report.FaultClasses.Select(item =>
                    item.Code)));
        Assert.IsTrue(
            report.Runs.Any(run => run.CrashCount > 0),
            "The crash plan did not reach a crash point.");
        Assert.IsTrue(
            report.Runs.Any(run => run.Injected429Count > 0),
            "The fault plan did not inject a 429.");
    }

    [TestMethod]
    [TestCategory("Fuzz")]
    public async Task Fuzz_SameSeedReproducesTrace()
    {
        var report = await new ExamFuzzer()
            .RunAsync(
                2,
                101,
                verifyDeterminism: true);

        Assert.AreEqual(
            0,
            report.Invariants.Single(
                item =>
                    item.Invariant
                        == FuzzInvariant
                            .DeterministicTrace).Violations,
            string.Join(
                Environment.NewLine,
                report.Runs
                    .Where(run =>
                        run.Violations.Any(item =>
                            item.Invariant
                                == FuzzInvariant
                                    .DeterministicTrace))
                    .Select(run =>
                        $"seed {run.Seed}: {run.TraceHash}")));
    }

    [TestMethod]
    [TestCategory("Slow")]
    [TestCategory("Fuzz")]
    public async Task Fuzz_20000Seeds_Completes()
    {
        if (!string.Equals(
            Environment.GetEnvironmentVariable(
                "RISE_RUN_SLOW_FUZZ"),
            "1",
            StringComparison.Ordinal))
        {
            Assert.Inconclusive(
                "Set RISE_RUN_SLOW_FUZZ=1 to run 20,000 fuzz seeds.");
        }

        var report = await new ExamFuzzer()
            .RunAsync(
                20_000,
                1,
                verifyDeterminism: false);

        Assert.AreEqual(20_000, report.Runs.Count);
    }
}

[TestClass]
public sealed class FuzzKnownIssueTests
{
    [TestMethod]
    [DataRow(1235)]
    [DataRow(1848)]
    [DataRow(788)]
    [DataRow(703)]
    [DataRow(510)]
    [DataRow(79)]
    [DataRow(1288)]
    [DataRow(235)]
    [DataRow(752)]
    public async Task KnownCoreSeed_Reproduces(int seed)
    {
        var report = await new ExamFuzzer()
            .RunAsync(1, seed, true);

        Assert.AreEqual(
            0,
            report.TotalViolations,
            $"Seed {seed}: "
            + string.Join(
                "; ",
                report.Runs.Single().Violations.Select(
                    violation =>
                        $"{violation.Invariant}: "
                        + violation.Detail)));
    }
}
