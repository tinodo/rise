namespace Rise.App.Web.Onderdelen;

using Rise.App.Contracts;

/// <summary>De paden binnen de app, relatief ten opzichte van de basis van de site.</summary>
public static class Paden
{
    public const string Rooster = "rooster";
    public const string Week = "rooster/week";
    public const string Nieuw = "rooster/nieuw";
    public const string Importeren = "rooster/importeren";
    public const string Voorzieningen = "rooster/voorzieningen";
    public const string Capaciteit = "capaciteit";
    public const string Netwerken = "capaciteit/netwerken";
    public const string Quotum = "capaciteit/quotum";

    public static string Netwerkverzoek(string id) => "capaciteit/netwerkverzoek/" + Uri.EscapeDataString(id);

    public static string Examen(string id) => "rooster/examen/" + Uri.EscapeDataString(id);

    public static string WatAls(string id) => "rooster/watals/" + Uri.EscapeDataString(id);

    /// <summary>De app waar een pad (relatief ten opzichte van de basis) bij hoort.</summary>
    public static RiseApp? AppVan(string pad)
    {
        ArgumentNullException.ThrowIfNull(pad);
        var eerste = pad.Split('/', '?', '#')[0];
        return eerste switch
        {
            "rooster" => RiseApp.Rooster,
            "capaciteit" or "agenda" => RiseApp.Capaciteit,
            _ => null,
        };
    }
}
