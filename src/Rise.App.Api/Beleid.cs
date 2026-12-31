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

    public static readonly Beleid RegieOverzicht = Schrijven("regie.overzicht", RolToegang.RegieOverzicht);

    public static readonly Beleid Zaalstand = Schrijven("regie.zaalstand", RolToegang.Zaalstand);

    public static readonly Beleid RegieZoeken = Schrijven("regie.zoeken", RolToegang.RegieZoeken);

    public static readonly Beleid PlekVervangen = Schrijven("regie.vervangen", RolToegang.PlekVervangen);

    public static readonly Beleid ExamenmapBevestigen = Schrijven("regie.examenmap", RolToegang.ExamenmapBevestigen);

    public static readonly Beleid Verlengen = Schrijven("regie.verlengen", RolToegang.Verlengen);

    public static readonly Beleid VerlengingVoorstellen = Schrijven("regie.verlengvoorstel", RolToegang.VerlengingVoorstellen);

    public static readonly Beleid Beslissen = Schrijven("regie.beslissen", RolToegang.Beslissen);

    public static readonly Beleid AtelierLezen = Lezen(RiseApp.Atelier);

    public static readonly Beleid AtelierBeheren = Schrijven("atelier.beheren", RolToegang.AtelierBeheren);

    public static readonly Beleid AtelierIntrekken = Schrijven("atelier.intrekken", RolToegang.AtelierIntrekken);

    public static readonly Beleid AtelierLicentie = Schrijven("atelier.licentie", RolToegang.AtelierLicentie);

    public static readonly Beleid AtelierGoedkeuren = Schrijven("atelier.goedkeuren", RolToegang.AtelierGoedkeuren);

    public static readonly Beleid Proefzitting = Schrijven("atelier.proefzitting", RolToegang.Proefzitting);

    public static readonly Beleid MijnExamenLezen = Lezen(RiseApp.MijnExamen);

    public static readonly Beleid InzichtLezen = Lezen(RiseApp.Inzicht);

    public static readonly Beleid InzichtCijfers = Schrijven("inzicht.cijfers", RolToegang.InzichtCijfers);

    public static readonly Beleid InzichtAudit = Schrijven("inzicht.audit", RolToegang.InzichtAudit);

    public static readonly Beleid InzichtBeheren = Schrijven("inzicht.beheren", RolToegang.InzichtBeheren);

    public static readonly Beleid ApparatenOpruimen = Schrijven("inzicht.apparaten", RolToegang.ApparatenOpruimen);

    public static readonly Beleid BeheerLezen = Lezen(RiseApp.Beheer);

    public static readonly Beleid Beheren = Schrijven("beheer.beheren", RolToegang.Beheren);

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
