namespace Rise.App.Design;

public enum LeeftijdToestand
{
    Vers,
    Aandacht,
    Onbekend,
}

/// <summary>
/// Een live waarde draagt haar leeftijd, berekend uit het moment van de bron. Een antwoord van de server
/// (ook een 304) maakt een waarde nooit vers: alleen een nieuw bronmoment doet dat.
/// </summary>
public static class Leeftijd
{
    /// <summary>Vanaf deze leeftijd krijgt een live waarde aandacht (oranje).</summary>
    public const int AandachtSeconden = 90;

    /// <summary>Vanaf deze leeftijd is een live waarde Onbekend: er staat geen getal meer. Gelijk aan StaleSeconden van de API.</summary>
    public const int VerouderdSeconden = 120;

    public static LeeftijdToestand Bepaal(DateTimeOffset bronMoment, DateTimeOffset nu) =>
        Bepaal(bronMoment, nu, AandachtSeconden, VerouderdSeconden);

    public static LeeftijdToestand Bepaal(DateTimeOffset bronMoment, DateTimeOffset nu, int aandachtSeconden, int verouderdSeconden)
    {
        var leeftijd = nu - bronMoment;
        if (leeftijd >= TimeSpan.FromSeconds(verouderdSeconden))
        {
            return LeeftijdToestand.Onbekend;
        }

        return leeftijd >= TimeSpan.FromSeconds(aandachtSeconden) ? LeeftijdToestand.Aandacht : LeeftijdToestand.Vers;
    }

    public static int Minuten(DateTimeOffset bronMoment, DateTimeOffset nu) =>
        Math.Max(1, (int)Math.Round((nu - bronMoment).TotalMinutes, MidpointRounding.AwayFromZero));
}
