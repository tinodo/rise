using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Een app in de catalogus; een nieuwe app komt pas op een bureaublad via een nieuwe imageversie.</summary>
internal sealed record CatalogusApp(
    string Naam,
    string Versie,
    LicentieVorm Licentie,
    bool VoertCodeUit,
    string? LicentieNaam = null,
    bool Licentieserver = false,
    int? Poort = null,
    Installatiemethode? Methode = null,
    bool NamedUserBevestigd = false,
    DateTimeOffset? Aangevraagd = null)
{
    public string Volledig => Versie.Length == 0 ? Naam : $"{Naam} {Versie}";

    /// <summary>Profielen noemen een app met of zonder versie.</summary>
    public bool Is(string profielApp) => profielApp == Naam || profielApp == Volledig;
}

/// <summary>Een opgegeven aantal licenties; RISE meet het niet.</summary>
internal sealed record LicentieOpgave(string Licentie, int Aantal, string Door, DateTimeOffset Tijdstip);

internal sealed record Uitzondering(HardwareKlasse Klasse, string Persoon, DateOnly Dag);

internal sealed record Imageversie(
    string Versie,
    string Door,
    DateTimeOffset Aangevraagd,
    string? Wijziging = null,
    IReadOnlyList<HardwareKlasse>? Hardware = null,
    Uitzondering? Uitzondering = null);

internal sealed record Intrekking(string Versie, string Door, string Reden, DateTimeOffset Tijdstip);

internal sealed record Versiekeuze(string ProfielId, string Versie, string Door, DateTimeOffset Tijdstip);

internal sealed record Akkoordregel(
    GoedkeurDoel Doel,
    string Onderwerp,
    GoedkeurRol Rol,
    string Persoon,
    DateTimeOffset Tijdstip,
    bool Gegeven,
    string? Opmerking = null);

internal sealed record Proef(string ProfielId, DateTimeOffset Gestart, string Door);

internal sealed record Proefvink(string ProfielId, ProefPunt Punt, string? Onderwerp, bool Afgevinkt, string Door, DateTimeOffset Tijdstip);

/// <summary>Wat er in het Atelier is vastgelegd; een vastlegging telt vanaf haar tijdstip.</summary>
internal sealed record AtelierStaat(
    IReadOnlyList<CatalogusApp> Apps,
    IReadOnlyList<LicentieOpgave> Licenties,
    IReadOnlyList<Imageversie> Versies,
    IReadOnlyList<Intrekking> Intrekkingen,
    IReadOnlyList<Versiekeuze> Keuzes,
    IReadOnlyList<Akkoordregel> Akkoorden,
    IReadOnlyList<Proef> Proeven,
    IReadOnlyList<Proefvink> Vinken,
    IReadOnlyList<Profiel> Profielen);

internal sealed class Atelierboek
{
    public List<CatalogusApp> Apps { get; } = [.. Atelierbegin.Apps];

    public List<LicentieOpgave> Licenties { get; } = [.. Atelierbegin.Licenties];

    public List<Imageversie> Versies { get; } = [.. Atelierbegin.Versies];

    public List<Intrekking> Intrekkingen { get; } = [.. Atelierbegin.Intrekkingen];

    public List<Versiekeuze> Keuzes { get; } = [];

    public List<Akkoordregel> Akkoorden { get; } = [.. Atelierbegin.Akkoorden];

    public List<Proef> Proeven { get; } = [.. Atelierbegin.Proeven];

    public List<Proefvink> Vinken { get; } = [.. Atelierbegin.Vinken];

    public List<Profiel> Profielen { get; } = [.. Voorbeeldinstelling.Profielen];

    public AtelierStaat Kopie() => new(
        [.. Apps],
        [.. Licenties],
        [.. Versies],
        [.. Intrekkingen],
        [.. Keuzes],
        [.. Akkoorden],
        [.. Proeven],
        [.. Vinken],
        [.. Profielen]);
}

/// <summary>Het verzonnen verleden en de afgesproken proefzittingen van de voorbeeldinstelling.</summary>
internal static class Atelierbegin
{
    public static readonly IReadOnlyList<CatalogusApp> Apps =
    [
        new("MATLAB", "R2026b", LicentieVorm.Netwerk, true, "MATLAB", Licentieserver: true, Poort: 27000),
        new("Signal Processing Toolbox", "", LicentieVorm.Netwerk, true, "MATLAB"),
        new("SPSS", "31", LicentieVorm.Netwerk, true, "SPSS", Licentieserver: true),
        new("R", "4.5", LicentieVorm.Geen, true),
        new("RStudio", "", LicentieVorm.Geen, true),
        new("Python", "3.13", LicentieVorm.Geen, true),
        new("Jupyter", "", LicentieVorm.Geen, true),
        new("AutoCAD", "2027", LicentieVorm.NamedUser, false, NamedUserBevestigd: true),
        new("ArcGIS Pro", "3.6", LicentieVorm.Netwerk, false, Licentieserver: true),
        new("ChemDraw", "23", LicentieVorm.Offline, false),
        new("Visual Studio", "2026", LicentieVorm.NamedUser, true, NamedUserBevestigd: true),
        new("Git", "", LicentieVorm.Geen, true),
        new("Word", "", LicentieVorm.NamedUser, false, NamedUserBevestigd: true),
        new("Excel", "", LicentieVorm.NamedUser, false, NamedUserBevestigd: true),
        new("Calculator", "", LicentieVorm.Geen, false),
    ];

    public static readonly IReadOnlyList<LicentieOpgave> Licenties =
        [new("MATLAB", 300, Voorbeeldinstelling.AppBeheerder, Op(2026, 9, 1, 9))];

    public static readonly IReadOnlyList<Imageversie> Versies =
    [
        new("2026.11.2", Voorbeeldinstelling.AppBeheerder, Op(2026, 11, 14, 8)),
        new("2026.12.3", Voorbeeldinstelling.AppBeheerder, Op(2026, 12, 1, 8)),
        new("2026.12.4", Voorbeeldinstelling.AppBeheerder, Op(2026, 12, 17, 8), Hardware: [HardwareKlasse.IntelScsi],
            Uitzondering: new(HardwareKlasse.AmdNvme, Voorbeeldinstelling.Platform, new(2026, 12, 19))),
        new("2027.01.1", Voorbeeldinstelling.AppBeheerder, Op(2026, 12, 31, 8), Wijziging: "Signal Processing Toolbox 2026b update 2"),
    ];

    public static readonly IReadOnlyList<Intrekking> Intrekkingen =
        [new("2026.12.3", Voorbeeldinstelling.AppBeheerder, "fout in Signal Processing Toolbox", Op(2026, 12, 8, 10))];

    public static readonly IReadOnlyList<Proef> Proeven =
        [.. Geplande().Select(p => new Proef(p.Profiel.Id, p.Start, Voorbeeldinstelling.Examinator))];

    public static readonly IReadOnlyList<Proefvink> Vinken =
    [
        .. Geplande().SelectMany(p => Atelierstand.Controlepunten(p.Profiel, Apps)
            .Select((punt, i) => new Proefvink(p.Profiel.Id, punt.Punt, punt.Onderwerp, true, Voorbeeldinstelling.Examinator, p.Start.AddMinutes(2 * (i + 1))))),
    ];

    public static readonly IReadOnlyList<Akkoordregel> Akkoorden =
    [
        .. Versieakkoord("2026.11.2", Op(2026, 11, 16, 10), Op(2026, 11, 17, 10)),
        .. Versieakkoord("2026.12.3", Op(2026, 12, 2, 10), Op(2026, 12, 3, 10)),
        .. Versieakkoord("2026.12.4", Op(2026, 12, 18, 14), Op(2026, 12, 19, 10)),
        .. Geplande().SelectMany(p => new Akkoordregel[]
        {
            new(GoedkeurDoel.Proefzitting, p.Profiel.Id, GoedkeurRol.Examinator, Voorbeeldinstelling.Examinator, p.Start.AddMinutes(18), true),
            new(GoedkeurDoel.Profiel, p.Profiel.Id, GoedkeurRol.Examinator, Voorbeeldinstelling.Examinator, p.Start.AddMinutes(38), true),
            new(GoedkeurDoel.Profiel, p.Profiel.Id, GoedkeurRol.Security, Voorbeeldinstelling.Security,
                Demotijd.Op(Werkdag(p.Vriesdatum.AddDays(-1)), new(16, 0)), true),
        }),
    ];

    private static DateTimeOffset Op(int jaar, int maand, int dag, int uur) => Demotijd.Op(new(jaar, maand, dag), new(uur, 0));

    private static Akkoordregel[] Versieakkoord(string versie, DateTimeOffset beheerder, DateTimeOffset security) =>
    [
        new(GoedkeurDoel.Imageversie, versie, GoedkeurRol.ApplicatieBeheerder, Voorbeeldinstelling.AppBeheerder, beheerder, true),
        new(GoedkeurDoel.Imageversie, versie, GoedkeurRol.Security, Voorbeeldinstelling.Security, security, true),
    ];

    // Elk profiel krijgt zijn proefzitting in de week vóór de eerste vriesdatum.
    private static IEnumerable<(Profiel Profiel, DateOnly Vriesdatum, DateTimeOffset Start)> Geplande() =>
        from profiel in Voorbeeldinstelling.Profielen
        let examens = Voorbeeldinstelling.Examens.Where(e => e.ProfielId == profiel.Id).ToList()
        where examens.Count > 0
        let vriesdatum = examens.Min(e => e.Dag).AddDays(-Atelierstand.BevriesDagen)
        select (profiel, vriesdatum, Demotijd.Op(Werkdag(vriesdatum.AddDays(-2)), new(15, 2)));

    private static DateOnly Werkdag(DateOnly dag)
    {
        while (dag.DayOfWeek is DayOfWeek.Saturday or DayOfWeek.Sunday || dag is { Month: 1, Day: 1 })
        {
            dag = dag.AddDays(-1);
        }

        return dag;
    }
}
