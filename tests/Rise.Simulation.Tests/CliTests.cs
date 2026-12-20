using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Sim;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class CliTests
{
    [TestMethod]
    public async Task JsonOutput_UsesEnglishCamelCaseKeys()
    {
        using var output = new StringWriter();
        using var error = new StringWriter();

        var exit = await RiseSimApplication.RunAsync(
            [
                "--scenario",
                "infeasible-deadline",
                "--seeds",
                "1",
                "--format",
                "json",
            ],
            output,
            error);

        Assert.AreEqual(0, exit, error.ToString());
        using var json = JsonDocument.Parse(output.ToString());
        var root = json.RootElement;
        Assert.AreEqual(
            "infeasible-deadline",
            root.GetProperty("scenario").GetString());
        Assert.AreEqual(
            1,
            root.GetProperty("seedCount").GetInt32());
        Assert.IsTrue(root.TryGetProperty(
            "deadlineSuccessFraction",
            out _));
        Assert.IsTrue(root.TryGetProperty("ladderSteps", out _));
        Assert.IsFalse(root.TryGetProperty("scenarioNaam", out _));
    }

    [TestMethod]
    public async Task TextOutput_IsDutchAndShowsDistribution()
    {
        using var output = new StringWriter();
        using var error = new StringWriter();

        var exit = await RiseSimApplication.RunAsync(
            [
                "--scenario",
                "throttle-storm",
                "--seeds",
                "1",
            ],
            output,
            error);

        Assert.AreEqual(0, exit, error.ToString());
        StringAssert.Contains(
            output.ToString(),
            "Gereed op deadline:");
        StringAssert.Contains(output.ToString(), "Laddertrappen:");
        StringAssert.Contains(output.ToString(), "Aantal dubbele VM's:");
    }

    [TestMethod]
    public async Task InvalidArguments_ReturnTwoAndWriteDutchError()
    {
        using var output = new StringWriter();
        using var error = new StringWriter();

        var exit = await RiseSimApplication.RunAsync(
            [
                "--scenario",
                "healthy",
                "--seeds",
                "0",
            ],
            output,
            error);

        Assert.AreEqual(2, exit);
        StringAssert.Contains(error.ToString(), "positief geheel getal");
        Assert.AreEqual(string.Empty, output.ToString());
    }

    [TestMethod]
    [TestCategory("Fuzz")]
    public async Task FuzzJson_UsesEnglishInvariantSummaryKeys()
    {
        using var output = new StringWriter();
        using var error = new StringWriter();

        var exit = await RiseSimApplication.RunAsync(
            [
                "--fuzz",
                "--seeds",
                "1",
                "--seed-start",
                "123",
                "--format",
                "json",
            ],
            output,
            error);

        Assert.AreEqual(0, exit, error.ToString());
        using var json = JsonDocument.Parse(output.ToString());
        var root = json.RootElement;
        Assert.AreEqual(
            123,
            root.GetProperty("seedStart").GetInt64());
        Assert.AreEqual(
            9,
            root.GetProperty("invariants").GetArrayLength());
        Assert.IsTrue(root.TryGetProperty(
            "failingSeeds",
            out _));
    }
}
