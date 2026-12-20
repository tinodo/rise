using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class BufferPolicyGoldenVectorTests
{
    [TestMethod]
    public void Calculate_GoldenVectors_MatchPythonReference()
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "GoldenVectors",
            "buffer.json");
        var document = JsonSerializer.Deserialize<GoldenDocument>(
            File.ReadAllText(path),
            new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
        Assert.IsNotNull(document);
        Assert.IsGreaterThanOrEqualTo(300, document.Vectors.Count);
        Assert.IsTrue(document.Vectors.Any(vector =>
            vector.Id.StartsWith("legacy-adaptive-10-percent-", StringComparison.Ordinal)));
        Assert.IsTrue(document.Vectors.Any(vector =>
            vector.Id.StartsWith("fixed-10-percent-", StringComparison.Ordinal)));
        Assert.IsTrue(document.Vectors.Any(vector =>
            vector.Id.StartsWith("calculated-", StringComparison.Ordinal)));

        foreach (var vector in document.Vectors)
        {
            var parameters = new BufferParameters(
                ParseMode(vector.Input.Mode),
                vector.Input.StartBasisPoints,
                vector.Input.FloorBasisPoints,
                vector.Input.TargetProbability,
                vector.Input.PriorFailureProbability,
                vector.Input.PriorStrength,
                vector.Input.StrengthCap,
                vector.Input.ProbeWeight,
                vector.Input.SensitivityMode);
            var evidence = new BufferEvidence(
                vector.Input.FirstAttempts,
                vector.Input.FirstFailures,
                vector.Input.ProbeAttempts,
                vector.Input.ProbeFailures);

            var actual = BufferPolicy.Calculate(
                vector.Input.NeededVms,
                evidence,
                parameters);

            Assert.AreEqual(
                vector.Expected.K,
                actual.ExtraVms,
                $"{vector.Id}: extra VMs");
            Assert.AreEqual(
                vector.Expected.CalculatedK,
                actual.CalculatedExtraVms,
                $"{vector.Id}: calculated buffer");
            Assert.AreEqual(
                vector.Expected.StartK,
                actual.StartExtraVms,
                $"{vector.Id}: start buffer");
            Assert.AreEqual(
                vector.Expected.FloorK,
                actual.FloorExtraVms,
                $"{vector.Id}: floor buffer");
            Assert.AreEqual(
                vector.Expected.Probability,
                actual.Probability.Probability,
                1e-9,
                $"{vector.Id}: probability");
            Assert.AreEqual(
                vector.Expected.DistanceToTarget,
                actual.Probability.DistanceToTarget,
                1e-9,
                $"{vector.Id}: distance to target");
        }
    }

    private static BufferMode ParseMode(string mode)
    {
        return mode switch
        {
            "adaptive" => BufferMode.Adaptive,
            "calculated" => BufferMode.Calculated,
            "fixedPercentage" => BufferMode.FixedPercentage,
            _ => throw new AssertFailedException($"Unknown buffer mode '{mode}'."),
        };
    }

    private sealed record GoldenDocument(
        GoldenModel Model,
        List<GoldenVector> Vectors);

    private sealed record GoldenModel(string Reference, int Count, List<string> Notes);

    private sealed record GoldenVector(
        string Id,
        GoldenInput Input,
        GoldenExpected Expected);

    private sealed record GoldenInput(
        string Mode,
        long NeededVms,
        long FirstAttempts,
        long FirstFailures,
        long ProbeAttempts,
        long ProbeFailures,
        double ProbeWeight,
        int? StartBasisPoints,
        int FloorBasisPoints,
        double TargetProbability,
        double PriorFailureProbability,
        double PriorStrength,
        double StrengthCap,
        bool SensitivityMode);

    private sealed record GoldenExpected(
        long K,
        long CalculatedK,
        long StartK,
        long FloorK,
        double Probability,
        double DistanceToTarget,
        string Policy);
}
