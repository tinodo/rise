using Rise.App.Contracts;

namespace Rise.App.Api;

public enum BeleidUitkomst
{
    Toegestaan,
    NietIngelogd,
    GeenRol,
}

/// <summary>
/// Beleid per eindpunt: de rollen die een eindpunt mogen aanroepen. Een eindpunt zonder beleid bestaat niet.
/// Een weigering geeft altijd dezelfde neutrale melding, zonder gegevens.
/// </summary>
public sealed record Beleid(string Naam, IReadOnlySet<string> ToegestaneRollen, bool Anoniem = false)
{
    public static readonly Beleid Open = new("anoniem", new HashSet<string>(), Anoniem: true);

    /// <summary>Elke aangemelde gebruiker, ook zonder rol: voor de eigen gegevens van de schil.</summary>
    public static readonly Beleid Aangemeld = new("aangemeld", new HashSet<string>()) { ElkeGebruiker = true };

    public static readonly Beleid CapaciteitLezen = Lezen(RiseApp.Capaciteit);

    public static readonly Beleid RoosterLezen = Lezen(RiseApp.Rooster);

    public static readonly Beleid RoosterPlannen = Schrijven("rooster.plannen", RolToegang.Plannen);

    public static readonly Beleid ExamenAnnuleren = Schrijven("examen.annuleren", RolToegang.Annuleren);

    public static readonly Beleid VoorzieningenSchrijven = Schrijven("voorzieningen.schrijven", RolToegang.Voorzieningen);

    public static readonly Beleid NetwerkenSchrijven = Schrijven("netwerken.schrijven", RolToegang.Netwerken);

    public bool ElkeGebruiker { get; init; }

    public static Beleid Lezen(RiseApp app) =>
        new($"{app.ToString().ToLowerInvariant()}.lezen", new HashSet<string>(RolToegang.VoorApp(app), StringComparer.Ordinal));

    private static Beleid Schrijven(string naam, IReadOnlyList<string> rollen) =>
        new(naam, new HashSet<string>(rollen, StringComparer.Ordinal));

    public BeleidUitkomst Toets(Gebruiker? gebruiker)
    {
        if (Anoniem)
        {
            return BeleidUitkomst.Toegestaan;
        }

        if (gebruiker is null)
        {
            return BeleidUitkomst.NietIngelogd;
        }

        return ElkeGebruiker || gebruiker.Rollen.Overlaps(ToegestaneRollen) ? BeleidUitkomst.Toegestaan : BeleidUitkomst.GeenRol;
    }

    public static ApiAntwoord Weiger(BeleidUitkomst uitkomst) => uitkomst switch
    {
        BeleidUitkomst.NietIngelogd => ApiAntwoord.Fout(401, MeldingCode.NietIngelogd),
        _ => ApiAntwoord.Fout(403, MeldingCode.GeenRol),
    };
}
