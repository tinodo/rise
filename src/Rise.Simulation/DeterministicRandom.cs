namespace Rise.Simulation;

internal sealed class DeterministicRandom
{
    private ulong state;

    public DeterministicRandom(long seed, string operation)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operation);
        state = unchecked(
            (ulong)seed
            ^ Fnv1A64(operation)
            ^ 0xA0761D6478BD642FUL);
        if (state == 0)
        {
            state = 0x9E3779B97F4A7C15UL;
        }
    }

    public double NextDouble()
    {
        var value = NextUInt64() >> 11;
        return value * (1.0 / (1UL << 53));
    }

    public double NextLogNormal(double medianSeconds, double sigma)
    {
        if (medianSeconds <= 0)
        {
            return 0;
        }

        var u1 = Math.Max(NextDouble(), double.Epsilon);
        var u2 = NextDouble();
        var standard = Math.Sqrt(-2 * Math.Log(u1))
            * Math.Cos(2 * Math.PI * u2);
        return Math.Max(
            0.001,
            medianSeconds * Math.Exp(sigma * standard));
    }

    public TimeSpan LogNormalDelay(
        double medianSeconds,
        double sigma)
    {
        var seconds = NextLogNormal(medianSeconds, sigma);
        return TimeSpan.FromMilliseconds(
            Math.Ceiling(seconds * 1_000));
    }

    public ulong NextUInt64()
    {
        state += 0x9E3779B97F4A7C15UL;
        var value = state;
        value = unchecked((value ^ (value >> 30))
            * 0xBF58476D1CE4E5B9UL);
        value = unchecked((value ^ (value >> 27))
            * 0x94D049BB133111EBUL);
        return value ^ (value >> 31);
    }

    private static ulong Fnv1A64(string value)
    {
        const ulong offset = 0xCBF29CE484222325UL;
        const ulong prime = 0x100000001B3UL;
        var hash = offset;
        foreach (var character in value)
        {
            hash = unchecked(hash ^ character);
            hash = unchecked(hash * prime);
        }

        return hash;
    }
}
