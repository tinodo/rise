using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Een licentie die voor een examen niet of met een te laag aantal is opgegeven.</summary>
internal sealed record Licentietekort(string Naam, int? Aantal, int Nodig);

/// <summary>Wat er op een moment uit het Atelier volgt: versies, goedkeuringen, licenties en vriesdatums.</summary>
internal sealed class Atelierstand(AtelierStaat staat, IReadOnlyList<Examen> gepubliceerd, DateTimeOffset nu)
{
    public const int BouwMinuten = 90;
    public const int Tests = 5;
    public const int TestMinuten = 20;
    public const int Regios = 3;
    public const int ReplicatieMinuten = 15;
    public const int ProefMinuten = 60;
    public const decimal ProefKosten = 0.30m;
    public const int BevriesDagen = 7;

    public static readonly IReadOnlyList<GoedkeurRol> Versierollen = [GoedkeurRol.ApplicatieBeheerder, GoedkeurRol.Security];

    public AtelierStaat Staat => staat;

    public DateTimeOffset Nu => nu;

    public DateOnly Vandaag => Demotijd.Dag(nu);

    /// <summary>De controlepunten van een proefzitting volgen uit de apps van het profiel.</summary>
    public static IEnumerable<(ProefPunt Punt, string? Onderwerp)> Controlepunten(Profiel profiel, IReadOnlyList<CatalogusApp> apps)
    {
        yield return (ProefPunt.Aanmelden, null);
        foreach (var (naam, i) in profiel.Apps.Select((naam, i) => (naam, i)))
        {
            var app = apps.FirstOrDefault(a => a.Is(naam));
            var punt = i > 0 ? ProefPunt.Onderdelen
                : app is { Licentie: not LicentieVorm.Geen } ? ProefPunt.ProgrammaStartMetLicentie
                : ProefPunt.ProgrammaStart;
            yield return (punt, app?.Naam ?? naam);
        }

        yield return (ProefPunt.Voorbeeldopgave, null);
        if (profiel.Regels?.Contains(ProfielRegel.GeenInternet) != false)
        {
            yield return (ProefPunt.GeenInternet, null);
        }

        yield return (ProefPunt.Opslaan, null);
    }

    public IReadOnlyList<Profiel> Profielen =>
        [.. staat.Profielen.Where(p => p.Aangemaakt is not { } op || op <= nu)];

    public Profiel? ZoekProfiel(string? id) => Profielen.FirstOrDefault(p => p.Id == id);

    /// <summary>Het profiel van een examen; dat verwijst altijd naar een bestaand profiel.</summary>
    public Profiel Profiel(string id) => staat.Profielen.First(p => p.Id == id);

    public CatalogusApp? App(string profielApp) => staat.Apps.FirstOrDefault(a => a.Is(profielApp));

    public IEnumerable<Examen> Komende(string profielId) =>
        gepubliceerd.Where(e => e.ProfielId == profielId && e.Eind > nu).OrderBy(e => e.Begin);

    /// <summary>Een week voor het eerste komende examen bevriezen versie en profiel.</summary>
    public DateOnly? Vriesdatum(string profielId) =>
        Komende(profielId).Select(e => (DateOnly?)e.Dag.AddDays(-BevriesDagen)).Min();

    public bool Bevroren(string profielId) => Vriesdatum(profielId) is { } dag && dag <= Vandaag;

    public IReadOnlyList<Imageversie> Versies =>
        [.. staat.Versies.Where(v => v.Aangevraagd <= nu).OrderByDescending(v => Version.Parse(v.Versie))];

    public Imageversie? Versie(string versie) => Versies.FirstOrDefault(v => v.Versie == versie);

    public Intrekking? Intrekking(string versie, DateTimeOffset? moment = null) =>
        staat.Intrekkingen.FirstOrDefault(i => i.Versie == versie && i.Tijdstip <= (moment ?? nu));

    public Akkoordregel? Akkoord(GoedkeurDoel doel, string onderwerp, GoedkeurRol rol, DateTimeOffset? moment = null, DateTimeOffset? vanaf = null) =>
        Laatste(
            staat.Akkoorden.Where(a => a.Doel == doel && a.Onderwerp == onderwerp && a.Rol == rol
                && a.Tijdstip <= (moment ?? nu) && a.Tijdstip >= (vanaf ?? DateTimeOffset.MinValue)),
            a => a.Tijdstip);

    public AkkoordDto Akkoordstand(GoedkeurDoel doel, string onderwerp, GoedkeurRol rol, DateTimeOffset? vanaf = null, DateTimeOffset? moment = null)
    {
        var regel = Akkoord(doel, onderwerp, rol, moment, vanaf);
        var stand = regel is null ? AkkoordStand.Open : regel.Gegeven ? AkkoordStand.Akkoord : AkkoordStand.Afgewezen;
        return new(doel, rol, regel?.Persoon, regel?.Tijdstip, stand, regel?.Opmerking);
    }

    public bool Goedgekeurd(string versie, DateTimeOffset? moment = null) =>
        Versierollen.All(rol => Akkoord(GoedkeurDoel.Imageversie, versie, rol, moment) is { Gegeven: true });

    public DateTimeOffset? GoedgekeurdOp(string versie) =>
        Goedgekeurd(versie) ? Versierollen.Max(rol => Akkoord(GoedkeurDoel.Imageversie, versie, rol)!.Tijdstip) : null;

    /// <summary>De versie die een profiel op een moment gebruikt: de laatste wissel, anders de afgesproken versie.</summary>
    public string VersieVan(Profiel profiel, DateTimeOffset? moment = null)
    {
        var op = moment ?? nu;
        if (Laatste(staat.Keuzes.Where(k => k.ProfielId == profiel.Id && k.Tijdstip <= op), k => k.Tijdstip) is { } keuze)
        {
            return keuze.Versie;
        }

        if (Goedgekeurd(profiel.ImageVersie, op))
        {
            return profiel.ImageVersie;
        }

        return staat.Versies
            .Where(v => v.Aangevraagd <= op && Goedgekeurd(v.Versie, op) && Intrekking(v.Versie, op) is null)
            .OrderByDescending(v => Version.Parse(v.Versie))
            .Select(v => v.Versie)
            .FirstOrDefault() ?? profiel.ImageVersie;
    }

    /// <summary>Goedkeuringen van een profiel en proefzitting gelden vanaf de laatste versiewissel.</summary>
    public DateTimeOffset Gewisseld(string profielId, DateTimeOffset? moment = null) =>
        staat.Keuzes.Where(k => k.ProfielId == profielId && k.Tijdstip <= (moment ?? nu)).Select(k => k.Tijdstip).DefaultIfEmpty(DateTimeOffset.MinValue).Max();

    public IReadOnlyList<AkkoordDto> Versieakkoorden(string versie, DateTimeOffset? moment = null) =>
        [.. Versierollen.Select(rol => Akkoordstand(GoedkeurDoel.Imageversie, versie, rol, moment: moment))];

    /// <summary>De goedkeuringen van het image en het profiel zoals ze op dat moment golden; zonder moment nu.</summary>
    public IReadOnlyList<AkkoordDto> Profielakkoorden(Profiel profiel, DateTimeOffset? moment = null)
    {
        var vanaf = Gewisseld(profiel.Id, moment);
        return
        [
            .. Versieakkoorden(VersieVan(profiel, moment), moment),
            Akkoordstand(GoedkeurDoel.Profiel, profiel.Id, GoedkeurRol.Examinator, vanaf, moment),
            Akkoordstand(GoedkeurDoel.Profiel, profiel.Id, GoedkeurRol.Security, vanaf, moment),
            Akkoordstand(GoedkeurDoel.Proefzitting, profiel.Id, GoedkeurRol.Examinator, vanaf, moment),
        ];
    }

    public bool ImageInOrde(Profiel profiel)
    {
        var versie = VersieVan(profiel);
        return Goedgekeurd(versie) && Intrekking(versie) is null && Profielakkoorden(profiel).All(a => a.Stand != AkkoordStand.Afgewezen);
    }

    public bool IsGebouwd(Imageversie versie) => nu >= versie.Aangevraagd.AddMinutes(BouwMinuten);

    public int AantalTests(Imageversie versie) =>
        Math.Clamp((int)((nu - versie.Aangevraagd.AddMinutes(BouwMinuten)).TotalMinutes / TestMinuten), 0, Tests);

    public int Replicas(Imageversie versie) =>
        Intrekking(versie.Versie) is null && GoedgekeurdOp(versie.Versie) is { } op
            ? Math.Clamp((int)((nu - op).TotalMinutes / ReplicatieMinuten), 0, Regios)
            : 0;

    public VersieStatus Status(Imageversie versie)
    {
        if (Intrekking(versie.Versie) is not null)
        {
            return VersieStatus.Ingetrokken;
        }

        if (Versierollen.Any(rol => Akkoord(GoedkeurDoel.Imageversie, versie.Versie, rol) is { Gegeven: false }))
        {
            return VersieStatus.Afgewezen;
        }

        if (AantalTests(versie) < Tests)
        {
            return VersieStatus.InOpbouw;
        }

        if (!Goedgekeurd(versie.Versie))
        {
            return VersieStatus.WachtOpAkkoord;
        }

        if (Replicas(versie) < Regios)
        {
            return VersieStatus.Repliceren;
        }

        return Gebruikers(versie.Versie).Count > 0 ? VersieStatus.InGebruik : VersieStatus.Goedgekeurd;
    }

    public bool InBehandeling(Imageversie versie) =>
        Status(versie) is VersieStatus.InOpbouw or VersieStatus.WachtOpAkkoord or VersieStatus.Repliceren;

    public IReadOnlyList<Profiel> Gebruikers(string versie) =>
        [.. Profielen.Where(p => VersieVan(p) == versie)];

    /// <summary>De vorige goedgekeurde, niet ingetrokken versie: daar kan een profiel op terugvallen.</summary>
    public string? Vorige(string versie)
    {
        var grens = Version.Parse(versie);
        return Versies.FirstOrDefault(v => Version.Parse(v.Versie) < grens && Goedgekeurd(v.Versie) && Intrekking(v.Versie) is null)?.Versie;
    }

    /// <summary>De licenties die de apps van een profiel samen nodig hebben.</summary>
    public IReadOnlyList<string> Licenties(Profiel profiel) =>
        [.. profiel.Apps.Select(naam => App(naam)?.LicentieNaam).OfType<string>().Distinct()];

    public LicentieOpgave? Opgave(string licentie) =>
        Laatste(staat.Licenties.Where(l => l.Licentie == licentie && l.Tijdstip <= nu), l => l.Tijdstip);

    public LicentieDto Licentie(string naam)
    {
        var opgave = Opgave(naam);
        return new(naam, opgave is not null, opgave?.Aantal, opgave?.Door, opgave is null ? null : Demotijd.Dag(opgave.Tijdstip));
    }

    /// <summary>De plekken van dit examen plus die van examens die tegelijk dezelfde licentie gebruiken.</summary>
    public int Nodig(string licentie, Examen examen, IReadOnlyList<Examen>? wereld = null) =>
        examen.Plekken + (wereld ?? gepubliceerd)
            .Where(a => a.Id != examen.Id && a.Begin < examen.Eind && examen.Begin < a.Eind
                && Licenties(Profiel(a.ProfielId)).Contains(licentie))
            .Sum(a => a.Plekken);

    public Licentietekort? OntbrekendeLicentie(Examen examen, IReadOnlyList<Examen>? wereld = null)
    {
        foreach (var licentie in Licenties(Profiel(examen.ProfielId)))
        {
            var nodig = Nodig(licentie, examen, wereld);
            var opgave = Opgave(licentie);
            if (opgave is null || opgave.Aantal < nodig)
            {
                return new(licentie, opgave?.Aantal, nodig);
            }
        }

        return null;
    }

    public Proef? LaatsteProef(string profielId) =>
        Laatste(staat.Proeven.Where(p => p.ProfielId == profielId && p.Gestart <= nu && p.Gestart >= Gewisseld(profielId)), p => p.Gestart);

    /// <summary>Een vinkje telt alleen binnen de laatste proefzitting.</summary>
    public Proefvink? Vink(string profielId, ProefPunt punt, string? onderwerp) =>
        LaatsteProef(profielId) is { } proef
            ? Laatste(
                staat.Vinken.Where(v => v.ProfielId == profielId && v.Punt == punt && v.Onderwerp == onderwerp
                    && v.Tijdstip >= proef.Gestart && v.Tijdstip <= nu),
                v => v.Tijdstip)
            : null;

    // Met tijdreizen krijgen meer handelingen hetzelfde moment; dan telt de laatst toegevoegde.
    private static T? Laatste<T>(IEnumerable<T> regels, Func<T, DateTimeOffset> moment)
        where T : class => regels.OrderBy(moment).LastOrDefault();
}
