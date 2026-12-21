using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class IndependentOracleTests
{
    [TestMethod]
    public void MultiPoolBuffer_IndependentSciPyOracle_OneThousandPlaces()
    {
        // SciPy: convolve scipy.stats.betabinom(n + k, 2, 98).pmf for
        // (500 + 44, 500 + 45) trials and sum failures <= 89.
        var inputs = new[]
        {
            new PoolBufferInput(
                new PoolKey("sub-a", "westeurope", "1", "Standard_D4s_v5"),
                500,
                BufferEvidence.None,
                44),
            new PoolBufferInput(
                new PoolKey("sub-b", "swedencentral", "2", "Standard_D4s_v5"),
                500,
                BufferEvidence.None,
                45),
        };
        var previous = inputs
            .Select((input, index) => new PoolBufferInput(
                input.Pool,
                input.RequiredVms,
                input.Evidence,
                input.ExtraVms - (index == 1 ? 1 : 0)))
            .ToArray();

        Assert.AreEqual(
            0.9999015415643396,
            MultiPoolBufferCalculator.CalculateProbability(inputs),
            1e-11);
        Assert.AreEqual(
            0.9998868833181467,
            MultiPoolBufferCalculator.CalculateProbability(previous),
            1e-11);
    }

    [TestMethod]
    public void MultiPoolBuffer_IndependentSciPyOracle_FiveThousandPlaces()
    {
        // SciPy: beta-binomial convolution with alpha=2, beta=98.
        // k=422 gives 0.9998973051039929; k=423 gives
        // 0.999900322347409 for an even 2,500/2,500 split.
        var atTarget = Inputs(2_500, 211, 2_500, 212);
        var belowTarget = Inputs(2_500, 211, 2_500, 211);

        Assert.AreEqual(
            0.999900322347409,
            MultiPoolBufferCalculator.CalculateProbability(atTarget),
            1e-11);
        Assert.AreEqual(
            0.9998973051039929,
            MultiPoolBufferCalculator.CalculateProbability(belowTarget),
            1e-11);
    }

    [TestMethod]
    public void PlannerSample_IndependentArmOracle()
    {
        // 1,089 attempts over two subscriptions: each group has 544/545 VMs.
        // ARM at 80%: (545*7 - 160) / 8 = 456.875 seconds.
        var sample = ThroughputEstimator.Estimate(
            [
                new PoolAttemptLoad(
                    new PoolKey("sub-a", "westeurope", "1", "Standard_D4s_v5"),
                    544),
                new PoolAttemptLoad(
                    new PoolKey("sub-b", "swedencentral", "2", "Standard_D4s_v5"),
                    545),
            ]);
        Assert.AreEqual(456.875, sample.SpreadSeconds, 1e-12);
        Assert.AreEqual("ArmWrites:sub-b", sample.BindingLimit);

        // 5,423 attempts over two subscriptions: 2,711/2,712 VMs.
        var large = ThroughputEstimator.Estimate(
            [
                new PoolAttemptLoad(
                    new PoolKey("sub-a", "westeurope", "1", "Standard_D8s_v5"),
                    2_711),
                new PoolAttemptLoad(
                    new PoolKey("sub-b", "swedencentral", "2", "Standard_D8s_v5"),
                    2_712),
            ]);
        Assert.AreEqual(2_353, large.SpreadSeconds, 1e-12);
        Assert.AreEqual("ArmWrites:sub-b", large.BindingLimit);
    }

    [TestMethod]
    public void Throughput_IndependentSection71Columns()
    {
        // Section 7.1 arithmetic, independently reproduced:
        // one 80% ARM bucket: (calls - 160) / 8.
        var oneThousand = ThroughputEstimator.Estimate(
            [Load("sub-a", 1_132)]);
        var fiveThousand = ThroughputEstimator.Estimate(
            [Load("sub-b", 5_639)]);
        Assert.AreEqual(970.5, oneThousand.SpreadSeconds, 1e-12);
        Assert.AreEqual(4_914.125, fiveThousand.SpreadSeconds, 1e-12);

        var twoSubscriptions = ThroughputEstimator.Estimate(
            [Load("sub-a", 566), Load("sub-b", 566)]);
        var fourSubscriptions = ThroughputEstimator.Estimate(
            [
                Load("sub-a", 283),
                Load("sub-b", 283),
                Load("sub-c", 283),
                Load("sub-d", 283),
            ]);
        Assert.AreEqual(
            7.920833333333333,
            twoSubscriptions.SpreadSeconds / 60,
            1e-12);
        Assert.AreEqual(
            3.79375,
            fourSubscriptions.SpreadSeconds / 60,
            1e-12);
    }

    [TestMethod]
    public void PlannerSample_IndependentStartTimeOracle()
    {
        // 09:00Z - (1,800 prebuffer + 900 L99 + 456.875 S)
        // = 08:07:23.125Z.
        var exam = PlannerTestData.Exam();
        var pools = new[]
        {
            PlannerTestData.Pool("sub-a", "westeurope", "1", 2_000),
            PlannerTestData.Pool("sub-b", "swedencentral", "2", 2_000),
        };
        var plan = Planner.CreatePlan(
            exam,
            pools,
            parameters: new PlannerParameters(l99Seconds: 900));

        Assert.AreEqual(89, plan.Buffer.ExtraVms);
        Assert.AreEqual(456.875, plan.Spread.SpreadSeconds, 1e-12);
        Assert.AreEqual(
            new DateTimeOffset(
                2035,
                1,
                15,
                8,
                7,
                23,
                TimeSpan.Zero).AddMilliseconds(125),
            plan.Start.StartUtc);
    }

    [TestMethod]
    public void BufferPolicy_IndependentSciPyPoorEvidenceOracle()
    {
        // SciPy beta-binomial with a=12, b=188: k=172 gives probability
        // 0.9998990253678373 and k=173 gives 0.999908443975466.
        var evidence = new BufferEvidence(100, 10);
        var result = BufferPolicy.Calculate(1_000, evidence);

        Assert.AreEqual(173, result.ExtraVms);
        Assert.AreEqual(
            0.999908443975466,
            result.Probability.Probability,
            1e-11);
        Assert.AreEqual(
            0.9998990253678373,
            BufferPolicy.CalculateProbability(
                1_000,
                172,
                evidence).Probability,
            1e-11);
    }

    private static PoolAttemptLoad Load(
        string subscription,
        long vms)
    {
        return new PoolAttemptLoad(
            new PoolKey(
                subscription,
                "westeurope",
                "1",
                "Standard_D4s_v5"),
            vms);
    }

    private static PoolBufferInput[] Inputs(
        long firstRequired,
        long firstExtra,
        long secondRequired,
        long secondExtra)
    {
        return
        [
            new PoolBufferInput(
                new PoolKey("sub-a", "westeurope", "1", "Standard_D4s_v5"),
                firstRequired,
                BufferEvidence.None,
                firstExtra),
            new PoolBufferInput(
                new PoolKey("sub-b", "swedencentral", "2", "Standard_D4s_v5"),
                secondRequired,
                BufferEvidence.None,
                secondExtra),
        ];
    }
}
