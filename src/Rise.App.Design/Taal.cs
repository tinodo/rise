namespace Rise.App.Design;

/// <summary>De talen van de app. Nederlands is de eerste taal en de terugval; Engels komt erbij.</summary>
public enum Taal
{
    Nl = 0,
    En = 1,
}

public static class TaalCodes
{
    public static string Code(this Taal taal) => taal == Taal.En ? "en" : "nl";

    /// <summary>Een lege of onbekende code geeft Nederlands; "en" en "en-GB" geven Engels.</summary>
    public static Taal Uit(string? code) =>
        code is not null && string.Equals(code.Trim().Split('-')[0], "en", StringComparison.OrdinalIgnoreCase) ? Taal.En : Taal.Nl;
}

/// <summary>
/// De gekozen taal van deze gebruiker. De host zet haar bij het starten uit de browseropslag; wisselen laat de
/// pagina opnieuw laden, dus de taal verandert niet terwijl een pagina openstaat.
/// </summary>
public sealed class TaalKeuze
{
    /// <summary>De sleutel in de lokale opslag van de browser.</summary>
    public const string OpslagSleutel = "rise.taal";

    /// <summary>
    /// De naam van de parameter in het adres (<c>?taal=en</c>) die de taal voor deze pagina vastlegt als de opslag van de
    /// browser niet te gebruiken is. Staat er een geldige waarde, dan gaat die voor de opslag.
    /// </summary>
    public const string AdresSleutel = "taal";

    public Taal Huidig { get; set; } = Taal.Nl;
}
