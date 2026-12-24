namespace Rise.App.Domain;

/// <summary>
/// De ring telt negens: een lineaire ring is bij 97 % en bij 99,9 % bijna even vol.
/// vulling = (negens - 1) / 3, met negens = -log10(1 - kans). Vier negens is een volle ring.
/// </summary>
public static class Negens
{
    public const double VolleRingNegens = 4;

    public static double Van(double kans)
    {
        if (double.IsNaN(kans) || kans < 0 || kans > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(kans), "Een kans ligt tussen 0 en 1.");
        }

        return kans >= 1 ? double.PositiveInfinity : -Math.Log10(1 - kans);
    }

    public static double Vulling(double kans) =>
        Math.Clamp((Van(kans) - 1) / (VolleRingNegens - 1), 0, 1);
}
