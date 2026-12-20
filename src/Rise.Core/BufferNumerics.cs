namespace Rise.Core;

internal static class BufferNumerics
{
    private static readonly double[] LanczosCoefficients =
    [
        676.5203681218851,
        -1259.1392167224028,
        771.3234287776531,
        -176.6150291621406,
        12.507343278686905,
        -0.13857109526572012,
        9.984369578019572e-6,
        1.5056327351493116e-7,
    ];

    public static double LogBeta(double alpha, double beta)
    {
        return LogGamma(alpha)
            + LogGamma(beta)
            - LogGamma(alpha + beta);
    }

    public static double LogGamma(double value)
    {
        if (!double.IsFinite(value) || value <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(value));
        }

        if (value < 0.5)
        {
            return Math.Log(Math.PI)
                - Math.Log(Math.Sin(Math.PI * value))
                - LogGamma(1 - value);
        }

        var shifted = value - 1;
        var sum = 0.9999999999998099;
        for (var index = 0; index < LanczosCoefficients.Length; index++)
        {
            sum += LanczosCoefficients[index] / (shifted + index + 1);
        }

        var baseValue = shifted + 7.5;
        return 0.5 * Math.Log(2 * Math.PI)
            + ((shifted + 0.5) * Math.Log(baseValue))
            - baseValue
            + Math.Log(sum);
    }

    public static double LogAdd(double left, double right)
    {
        if (left < right)
        {
            (left, right) = (right, left);
        }

        return left + Log1p(Math.Exp(right - left));
    }

    public static double Log1p(double value)
    {
        if (value < -1 || double.IsNaN(value))
        {
            throw new ArgumentOutOfRangeException(nameof(value));
        }

        if (value == -1)
        {
            return double.NegativeInfinity;
        }

        if (Math.Abs(value) > 0.5)
        {
            return Math.Log(1 + value);
        }

        var term = value;
        var sum = value;
        for (var order = 2; order <= 100; order++)
        {
            term *= -value * (order - 1) / order;
            var next = sum + term;
            if (next == sum)
            {
                break;
            }

            sum = next;
        }

        return sum;
    }

    public static double Expm1(double value)
    {
        if (double.IsNaN(value))
        {
            throw new ArgumentOutOfRangeException(nameof(value));
        }

        if (Math.Abs(value) > 0.5)
        {
            return Math.Exp(value) - 1;
        }

        var term = value;
        var sum = value;
        for (var order = 2; order <= 100; order++)
        {
            term *= value / order;
            var next = sum + term;
            if (next == sum)
            {
                break;
            }

            sum = next;
        }

        return sum;
    }
}
