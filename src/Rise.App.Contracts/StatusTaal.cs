namespace Rise.App.Contracts;

/// <summary>
/// De vijf uitkomsten van de statustaal. Groen hoort er niet bij: groen is alleen bewijs.
/// </summary>
public enum StatusTaal
{
    /// <summary>De geraamde kans is minstens het doel en alle verplichte voorwaarden zijn in orde.</summary>
    OpDoel = 0,

    /// <summary>Alle voorwaarden zijn in orde, maar de geraamde kans ligt onder het doel.</summary>
    OnderDoel = 1,

    /// <summary>Een verplichte voorwaarde ontbreekt of faalt; er is geen kans te berekenen.</summary>
    NietGekwalificeerd = 2,

    /// <summary>Er is niet genoeg adres- of quotumruimte, wat je ook probeert.</summary>
    Onhaalbaar = 3,

    /// <summary>Geen verse gegevens of geen geschiedenis: geen getal, nooit groen.</summary>
    Onbekend = 4,
}

public static class StatusTaalTekst
{
    public static string Woord(this StatusTaal status) => status switch
    {
        StatusTaal.OpDoel => "Op doel",
        StatusTaal.OnderDoel => "Onder doel",
        StatusTaal.NietGekwalificeerd => "Niet gekwalificeerd",
        StatusTaal.Onhaalbaar => "Onhaalbaar",
        StatusTaal.Onbekend => "Onbekend",
        _ => throw new ArgumentOutOfRangeException(nameof(status)),
    };
}
