using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class BufferPolicyTests
{
    [TestMethod]
    [DataRow(1_000, 0, 132)]
    [DataRow(1_000, 100, 66)]
    [DataRow(1_000, 300, 35)]
    [DataRow(1_000, 638, 20)]
    [DataRow(5_000, 0, 639)]
    [DataRow(5_000, 100, 310)]
    [DataRow(5_000, 300, 155)]
    [DataRow(5_000, 1_000, 100)]
    public void Calculate_D023AdaptivePolicy_MatchesDesign(
        int neededVms,
        int firstAttempts,
        long expected)
    {
        var actual = BufferPolicy.Calculate(
            neededVms,
            new BufferEvidence(firstAttempts: firstAttempts));

        Assert.AreEqual(expected, actual.ExtraVms);
    }

    [TestMethod]
    [DataRow(100, 0, 17)]
    [DataRow(100, 100, 10)]
    [DataRow(100, 300, 7)]
    [DataRow(100, 1_000, 4)]
    [DataRow(100, 3_000, 3)]
    public void Calculate_SmallExamUncappedStart_MatchesAppendix(
        int neededVms,
        int firstAttempts,
        long expected)
    {
        var actual = BufferPolicy.Calculate(
            neededVms,
            new BufferEvidence(firstAttempts: firstAttempts));

        Assert.AreEqual(expected, actual.ExtraVms);
    }

    [TestMethod]
    [DataRow(1_000, 0, 100)]
    [DataRow(1_000, 100, 66)]
    [DataRow(1_000, 300, 35)]
    [DataRow(1_000, 1_000, 20)]
    [DataRow(1_000, 3_000, 20)]
    [DataRow(5_000, 0, 500)]
    [DataRow(5_000, 100, 310)]
    [DataRow(5_000, 300, 155)]
    [DataRow(5_000, 1_000, 100)]
    public void Calculate_LegacyTenPercentPolicy_MatchesM1(
        int neededVms,
        int firstAttempts,
        long expected)
    {
        var parameters = new BufferParameters(
            BufferMode.Adaptive,
            startBasisPoints: 1_000);

        var actual = BufferPolicy.Calculate(
            neededVms,
            new BufferEvidence(firstAttempts: firstAttempts),
            parameters);

        Assert.AreEqual(expected, actual.ExtraVms);
    }

    [TestMethod]
    [DataRow(0.99, 0, 72)]
    [DataRow(0.99, 100, 36)]
    [DataRow(0.99, 300, 19)]
    [DataRow(0.99, 1_000, 8)]
    [DataRow(0.99, 3_000, 5)]
    [DataRow(0.999, 0, 102)]
    [DataRow(0.999, 100, 51)]
    [DataRow(0.999, 300, 27)]
    [DataRow(0.999, 1_000, 12)]
    [DataRow(0.999, 3_000, 8)]
    [DataRow(0.9999, 0, 132)]
    [DataRow(0.9999, 100, 66)]
    [DataRow(0.9999, 300, 35)]
    [DataRow(0.9999, 1_000, 16)]
    [DataRow(0.9999, 3_000, 11)]
    public void CalculateCalculatedBuffer_Targets_MatchM3(
        double target,
        int firstAttempts,
        long expected)
    {
        var actual = BufferPolicy.CalculateCalculatedBuffer(
            1_000,
            new BufferEvidence(firstAttempts: firstAttempts),
            new BufferParameters(targetProbability: target));

        Assert.AreEqual(expected, actual);
    }

    [TestMethod]
    public void CalculateCalculatedBuffer_FloorThresholds_MatchM6()
    {
        var beforeFloor = BufferPolicy.CalculateCalculatedBuffer(
            1_000,
            new BufferEvidence(firstAttempts: 637));
        var atFloor = BufferPolicy.CalculateCalculatedBuffer(
            1_000,
            new BufferEvidence(firstAttempts: 638));
        var lastAtFloor = BufferPolicy.CalculateCalculatedBuffer(
            1_000,
            new BufferEvidence(firstAttempts: 684));
        var belowFloor = BufferPolicy.CalculateCalculatedBuffer(
            1_000,
            new BufferEvidence(firstAttempts: 685));

        Assert.AreEqual(21, beforeFloor);
        Assert.AreEqual(20, atFloor);
        Assert.AreEqual(20, lastAtFloor);
        Assert.AreEqual(19, belowFloor);
    }

    [TestMethod]
    public void Calculate_WeightedProbesUseEffectiveCounts()
    {
        var parameters = new BufferParameters(probeWeight: 0.5);
        var evidence = new BufferEvidence(probeAttempts: 600);

        var actual = BufferPolicy.Calculate(1_000, evidence, parameters);

        Assert.AreEqual(300, actual.EffectiveAttempts);
        Assert.AreEqual(35, actual.ExtraVms);
    }

    [TestMethod]
    public void Calculate_D023HasNoImplicitCap_WhenEvidenceIsWorseThanPrior()
    {
        var result = BufferPolicy.Calculate(
            1_000,
            new BufferEvidence(
                firstAttempts: 100,
                firstFailures: 10));

        Assert.AreEqual(173, result.CalculatedExtraVms);
        Assert.AreEqual(173, result.ExtraVms);
        Assert.AreEqual(132, result.StartExtraVms);
        Assert.IsTrue(result.Probability.MeetsTarget);
    }

    [TestMethod]
    public void Calculate_AdaptiveExplicitStartCap_RemainsABindingUpperBound()
    {
        var result = BufferPolicy.Calculate(
            1_000,
            new BufferEvidence(
                firstAttempts: 100,
                firstFailures: 10),
            new BufferParameters(
                BufferMode.Adaptive,
                startBasisPoints: 1_320));

        Assert.AreEqual(173, result.CalculatedExtraVms);
        Assert.AreEqual(132, result.ExtraVms);
        Assert.IsFalse(result.Probability.MeetsTarget);
    }

    [TestMethod]
    public void Calculate_CalculatedMode_IgnoresStartAndFloor()
    {
        var calculated = BufferPolicy.Calculate(
            1_000,
            new BufferEvidence(firstAttempts: 5_000),
            new BufferParameters(
                BufferMode.Calculated,
                startBasisPoints: 1_000,
                floorBasisPoints: 200));

        Assert.AreEqual(
            calculated.CalculatedExtraVms,
            calculated.ExtraVms);
        Assert.IsLessThan(calculated.FloorExtraVms, calculated.ExtraVms);
    }

    [TestMethod]
    public void Calculate_FixedPercentage_IgnoresObservedEvidence()
    {
        var parameters = new BufferParameters(
            BufferMode.FixedPercentage,
            startBasisPoints: 700);
        var result = BufferPolicy.Calculate(
            100,
            new BufferEvidence(firstAttempts: 5_000),
            parameters);

        Assert.AreEqual(7, result.ExtraVms);
    }

    [TestMethod]
    public void Calculate_ZeroRequiredVms_ReturnsZeroAndCertainty()
    {
        var result = BufferPolicy.Calculate(0, BufferEvidence.None);

        Assert.AreEqual(0, result.ExtraVms);
        Assert.AreEqual(0, result.CalculatedExtraVms);
        Assert.AreEqual(1, result.Probability.Probability);
        Assert.AreEqual(
            1 - result.Probability.TargetProbability,
            result.Probability.DistanceToTarget);
    }

    [TestMethod]
    public void CalculateProbability_ZeroExtraVms_MatchesAppendixM2()
    {
        var result = BufferPolicy.CalculateProbability(
            1_000,
            0,
            BufferEvidence.None);

        Assert.AreEqual(0.00804, result.Probability, 0.000001);
        Assert.IsFalse(result.MeetsTarget);
    }

    [TestMethod]
    public void CalculateProbability_LargeRequiredVms_PreservesTinySuccessProbability()
    {
        var result = BufferPolicy.CalculateProbability(
            100_000_000_000,
            0,
            BufferEvidence.None);

        Assert.IsGreaterThan(0, result.Probability);
        Assert.AreEqual(9.70e-19, result.Probability, 1e-20);
    }

    [TestMethod]
    public void MultiPoolBuffer_DelegatesSinglePoolBeforeArrayLimitCheck()
    {
        var probability = MultiPoolBufferCalculator.CalculateProbability(
            [
                new PoolBufferInput(
                    new PoolKey(
                        "sub-a",
                        "westeurope",
                        "1",
                        "Standard_D4s_v5"),
                    requiredVms: 0,
                    evidence: BufferEvidence.None,
                    extraVms: 1_000_001),
            ]);

        Assert.AreEqual(1, probability);
    }

    [TestMethod]
    public void SensitivityEffectiveCounts_OverflowInsteadOfWrapping()
    {
        var parameters = new BufferParameters(
            probeWeight: 1,
            sensitivityMode: true);
        var evidence = new BufferEvidence(
            firstAttempts: long.MaxValue,
            probeAttempts: 1);

        Assert.ThrowsExactly<OverflowException>(
            () => BufferPolicy.Calculate(
                1,
                evidence,
                parameters));
    }
}
