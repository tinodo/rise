using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class BufferParameterValidationTests
{
    [TestMethod]
    [DataRow(0.0)]
    [DataRow(1.0)]
    public void Constructor_PriorProbabilityAtBoundary_Throws(double q0)
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new BufferParameters(priorFailureProbability: q0));
    }

    [TestMethod]
    public void Constructor_TargetAtBoundary_Throws()
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new BufferParameters(targetProbability: 1));
    }

    [TestMethod]
    public void Constructor_FloorAboveStart_Throws()
    {
        Assert.ThrowsExactly<ArgumentException>(
            () => new BufferParameters(
                startBasisPoints: 100,
                floorBasisPoints: 200));
    }

    [TestMethod]
    public void Constructor_FixedModeWithoutStart_Throws()
    {
        Assert.ThrowsExactly<ArgumentException>(
            () => new BufferParameters(BufferMode.FixedPercentage));
    }

    [TestMethod]
    public void Calculate_NegativeRequiredVms_Throws()
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => BufferPolicy.Calculate(-1, BufferEvidence.None));
    }

    [TestMethod]
    public void Evidence_FailuresExceedFirstAttempts_Throws()
    {
        Assert.ThrowsExactly<ArgumentException>(
            () => new BufferEvidence(firstAttempts: 1, firstFailures: 2));
    }
}
