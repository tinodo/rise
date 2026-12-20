using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core;

namespace Rise.Simulation.Tests;

[TestClass]
[TestCategory("Slow")]
public sealed class MonteCarloControlTests
{
    [TestMethod]
    public void PosteriorBinomialControl_CalculatedShortageInside95PercentInterval()
    {
        if (!string.Equals(
            Environment.GetEnvironmentVariable(
                "RISE_RUN_SLOW_TESTS"),
            "1",
            StringComparison.Ordinal))
        {
            Assert.Inconclusive(
                "Set RISE_RUN_SLOW_TESTS=1 to run the Monte-Carlo control.");
        }

        var parameters = new BufferParameters(
            mode: BufferMode.Calculated,
            floorBasisPoints: 0,
            targetProbability: 0.95);
        var cases = new[]
        {
            (
                RequiredVms: 12L,
                Evidence: new BufferEvidence(
                    firstAttempts: 100,
                    firstFailures: 2),
                Seed: 0x1A2B3C4DL),
            (
                RequiredVms: 24L,
                Evidence: new BufferEvidence(
                    firstAttempts: 200,
                    firstFailures: 8),
                Seed: 0x5E6F7788L),
            (
                RequiredVms: 36L,
                Evidence: new BufferEvidence(
                    firstAttempts: 500,
                    firstFailures: 10),
                Seed: 0x9ABCDEF0L),
        };
        const long examinationsPerCase = 2_000_000;
        foreach (var @case in cases)
        {
            var result = BufferPolicy.Calculate(
                @case.RequiredVms,
                @case.Evidence,
                parameters);
            var posterior = BufferPolicy.PosteriorParameters(
                @case.Evidence,
                parameters);
            var random = new MonteCarloRandom(@case.Seed);
            var shortages = 0L;
            var trials = checked(
                @case.RequiredVms + result.ExtraVms);
            for (var exam = 0; exam < examinationsPerCase; exam++)
            {
                var q = random.NextBeta(
                    posterior.Alpha,
                    posterior.Beta);
                var failures = random.NextBinomial(trials, q);
                if (failures > result.ExtraVms)
                {
                    shortages++;
                }
            }

            var empirical = (double)shortages / examinationsPerCase;
            var calculated = 1 - result.Probability.Probability;
            var (lower, upper) = WilsonInterval(
                shortages,
                examinationsPerCase);
            Assert.IsTrue(
                calculated >= lower && calculated <= upper,
                $"N={@case.RequiredVms}; evidence="
                + $"{@case.Evidence.FirstAttempts}/"
                + $"{@case.Evidence.FirstFailures}; k={result.ExtraVms}; "
                + $"calculated={calculated:R}; empirical={empirical:R}; "
                + $"CI=[{lower:R},{upper:R}].");
        }
    }

    private static (double Lower, double Upper) WilsonInterval(
        long successes,
        long trials)
    {
        const double z = 1.959963984540054;
        var p = (double)successes / trials;
        var z2 = z * z;
        var denominator = 1 + z2 / trials;
        var center = (p + z2 / (2 * trials)) / denominator;
        var radius = z * Math.Sqrt(
            p * (1 - p) / trials
            + z2 / (4d * trials * trials))
            / denominator;
        return (
            Math.Max(0, center - radius),
            Math.Min(1, center + radius));
    }
}

file sealed class MonteCarloRandom
{
    private ulong state;

    public MonteCarloRandom(long seed)
    {
        state = unchecked((ulong)seed);
    }

    public double NextBeta(double alpha, double beta)
    {
        var x = NextGamma(alpha);
        var y = NextGamma(beta);
        return x / (x + y);
    }

    public long NextBinomial(long trials, double probability)
    {
        var failures = 0L;
        for (long index = 0; index < trials; index++)
        {
            if (NextDouble() < probability)
            {
                failures++;
            }
        }

        return failures;
    }

    private double NextGamma(double shape)
    {
        if (shape < 1)
        {
            return NextGamma(shape + 1)
                * Math.Pow(NextOpenDouble(), 1 / shape);
        }

        var d = shape - 1d / 3;
        var c = 1 / Math.Sqrt(9 * d);
        while (true)
        {
            var x = NextNormal();
            var value = 1 + c * x;
            if (value <= 0)
            {
                continue;
            }

            var v = value * value * value;
            var u = NextOpenDouble();
            if (u < 1 - 0.0331 * x * x * x * x
                || Math.Log(u)
                    < 0.5 * x * x
                    + d * (1 - v + Math.Log(v)))
            {
                return d * v;
            }
        }
    }

    private double NextNormal()
    {
        var magnitude = Math.Sqrt(
            -2 * Math.Log(NextOpenDouble()));
        var angle = 2 * Math.PI * NextDouble();
        return magnitude * Math.Cos(angle);
    }

    private double NextOpenDouble() =>
        Math.Max(NextDouble(), double.Epsilon);

    private double NextDouble()
    {
        var value = NextUInt64() >> 11;
        return value * (1.0 / (1UL << 53));
    }

    private ulong NextUInt64()
    {
        state += 0x9E3779B97F4A7C15UL;
        var value = state;
        value = unchecked((value ^ (value >> 30))
            * 0xBF58476D1CE4E5B9UL);
        value = unchecked((value ^ (value >> 27))
            * 0x94D049BB133111EBUL);
        return value ^ (value >> 31);
    }
}
