namespace Rise.App.Demo;

/// <summary>Een uitlegbaar rekenmodel voor de voorbeeldomgeving; geen meting en niet gekalibreerd.</summary>
internal static class Capaciteitsmodel
{
    public const int GpuPool = 70;
    public const int GpuBuffer = 4;

    // Vraag gedeeld door aanbod, tegen de kans dat alle bureaubladen op tijd klaarstaan.
    private static readonly (double X, double Y)[] Gewoon =
        [(0.40, 0.998), (0.60, 0.997), (0.90, 0.995), (1.00, 0.990), (1.07, 0.982), (1.14, 0.952), (1.225, 0.914), (1.50, 0.800)];

    private static readonly (double X, double Y)[] MetGpu =
        [(0.50, 0.998), (0.80, 0.993), (0.90, 0.985), (0.943, 0.978), (1.00, 0.950), (1.10, 0.700)];

    private static readonly (double X, double Y)[] Spreiding =
        [(0, 1), (15, 0.93), (30, 0.82), (45, 0.66), (60, 0.45), (90, 0.15), (120, 0)];

    public static double Kans(double druk, double aanbod, bool gpu) => Interpoleer(gpu ? MetGpu : Gewoon, druk / aanbod);

    /// <summary>Hoe zwaar een overlappend examen meeweegt: hoe later het start, hoe minder de aanvragen samenvallen.</summary>
    public static double Gewicht(double verschilInMinuten) => Interpoleer(Spreiding, Math.Abs(verschilInMinuten));

    private static double Interpoleer((double X, double Y)[] punten, double x)
    {
        if (x <= punten[0].X)
        {
            return punten[0].Y;
        }

        for (var i = 1; i < punten.Length; i++)
        {
            var (links, rechts) = (punten[i - 1], punten[i]);
            if (x <= rechts.X)
            {
                return links.Y + (x - links.X) / (rechts.X - links.X) * (rechts.Y - links.Y);
            }
        }

        return punten[^1].Y;
    }
}
