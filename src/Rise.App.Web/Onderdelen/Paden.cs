namespace Rise.App.Web.Onderdelen;

using Rise.App.Contracts;
using Rise.App.Web.Services;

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
    public const string Regie = "regie";
    public const string Zaal = "regie/zaal";
    public const string Besluit = "regie/besluit";
    public const string Zoeken = "regie/zoeken";
    public const string Groep = "regie/groep";
    public const string Muur = "regie/muur";
    public const string Zak = "regie/zak";
    public const string Examenmap = "regie/map";
    public const string Atelier = "atelier";
    public const string AtelierApps = "atelier/apps";
    public const string AtelierVersies = "atelier/versies";
    public const string AtelierAanvragen = "atelier/aanvragen";
    public const string AtelierProefzitting = "atelier/proefzitting";
    public const string MijnExamen = "mijnexamen";
    public const string Inzicht = "inzicht";
    public const string InzichtKosten = "inzicht/kosten";
    public const string InzichtBewijs = "inzicht/bewijs";
    public const string InzichtLeren = "inzicht/leren";
    public const string InzichtAudit = "inzicht/audit";
    public const string Beheer = "beheer";
    public const string BeheerRollen = "beheer/rollen";
    public const string BeheerGezondheid = "beheer/gezondheid";
    public const string BeheerKoppelingen = "beheer/koppelingen";
    public const string BeheerTaal = "beheer/taal";

    /// <summary>Waar de Regiekamer begint: de regie ziet het overzicht, de servicedesk zoekt, de surveillant zijn groep.</summary>
    public static string RegieStart(GebruikerInfo gebruiker)
    {
        ArgumentNullException.ThrowIfNull(gebruiker);
        if (gebruiker.Mag(RolToegang.RegieOverzicht))
        {
            return Regie;
        }

        return gebruiker.Mag(RolToegang.RegieZoeken) ? Zoeken : Groep;
    }

    public static string Netwerkverzoek(string id) => "capaciteit/netwerkverzoek/" + Uri.EscapeDataString(id);

    public static string Examen(string id) => "rooster/examen/" + Uri.EscapeDataString(id);

    public static string WatAls(string id) => "rooster/watals/" + Uri.EscapeDataString(id);

    public static string Certificaat(string id) => "inzicht/certificaat/" + Uri.EscapeDataString(id);

    /// <summary>De app waar een pad (relatief ten opzichte van de basis) bij hoort.</summary>
    public static RiseApp? AppVan(string pad)
    {
        ArgumentNullException.ThrowIfNull(pad);
        var eerste = pad.Split('/', '?', '#')[0];
        return eerste switch
        {
            "rooster" => RiseApp.Rooster,
            "capaciteit" or "agenda" => RiseApp.Capaciteit,
            "regie" => RiseApp.Regiekamer,
            "atelier" => RiseApp.Atelier,
            "mijnexamen" => RiseApp.MijnExamen,
            "inzicht" => RiseApp.Inzicht,
            "beheer" => RiseApp.Beheer,
            _ => null,
        };
    }
}
