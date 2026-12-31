using System.Globalization;
using Rise.App.Contracts;

namespace Rise.App.Demo;

internal sealed record Profiel(
    string Id,
    string Naam,
    bool Gpu,
    IReadOnlyList<string> Apps,
    int Vcpu = 4,
    int GeheugenGb = 16,
    string ImageVersie = "2026.12.4",
    IReadOnlyList<ProfielRegel>? Regels = null,
    bool GpuPool = false,
    DateTimeOffset? Aangemaakt = null,
    string? AangemaaktDoor = null);

/// <summary>Een netwerk van de instelling. <c>Aangewezen</c> is de beginstand; wat er daarna gebeurt staat in de wereld.</summary>
internal sealed record Netwerk(
    string Id,
    string Naam,
    string Regio,
    string Subnet,
    int VrijeAdressen,
    int Plekken,
    bool Aangewezen,
    IReadOnlyList<BeperkingsFactor> BeperktDoor,
    int QuotumVcpu)
{
    public const int VcpuPerPlek = 4;

    public int QuotumTekortVcpu => Math.Max(0, (Plekken * VcpuPerPlek) - QuotumVcpu);
}

/// <summary>Een verzoek aan het netwerkteam om een netwerk voor examens in te richten.</summary>
internal sealed record Netwerkverzoek(string Id, string NetwerkId, DateOnly Gemaakt);

/// <summary>Een zaal of cohort; de bureaubladen van een groep komen in één netwerk.</summary>
internal sealed record Groep(string Naam, int Plekken, string NetwerkId);

internal sealed record Examen(
    string Id,
    string Naam,
    DateOnly Dag,
    TimeOnly Start,
    int DuurMinuten,
    int Studenten,
    int Reserve,
    string ProfielId,
    double Doel,
    string Eigenaar,
    IReadOnlyList<string> Netwerken)
{
    public int Plekken => Studenten + Reserve;

    /// <summary>De kans uit het voorbeeldrooster; het model verschuift hem als het rooster verandert.</summary>
    public double? Basis { get; init; }

    public bool Concept { get; init; }

    public bool Geannuleerd { get; init; }

    public string? AangevraagdDoor { get; init; }

    public IReadOnlyList<Groep> Groepen { get; init; } = [];

    public bool Gepubliceerd => !Concept && !Geannuleerd;

    public TimeOnly Einde => Start.AddMinutes(DuurMinuten);

    public DateTimeOffset Begin => Demotijd.Op(Dag, Start);

    public DateTimeOffset Eind => Begin.AddMinutes(DuurMinuten);
}

internal sealed record Logregel(string ExamenId, DateTimeOffset Tijdstip, string? Door, BerichtDto Bericht);

internal sealed record Voorziening(
    string Id,
    string ExamenId,
    string Groep,
    int Plekken,
    VoorzieningSoort Soort,
    int ExtraProcent,
    string? Hulpmiddel,
    DateOnly Aangeleverd,
    bool Verwerkt);

/// <summary>De verzonnen instelling: mensen, profielen, netwerken en het rooster van week 2 van 2027.</summary>
internal static class Voorbeeldinstelling
{
    public const string Coordinator = "Marloes Bakker";
    public const string Platform = "Noor Verhoeven";
    public const string Examinator = "Jan de Vries";
    public const string Begeleider = "Sanne Vos";
    public const string AppBeheerder = "Kees van Dam";
    public const string Security = "Ahmed Bouzid";

    public const string Betawetenschappen = "Bètawetenschappen";
    public const string Techniek = "Techniek";
    public const string EconomieEnRecht = "Economie en recht";

    public static readonly IReadOnlyList<string> Faculteiten = [Betawetenschappen, Techniek, EconomieEnRecht];

    private static readonly IReadOnlyDictionary<string, string> Codes = new Dictionary<string, string>(StringComparer.Ordinal)
    {
        [Coordinator] = "M-011",
        [Platform] = "M-012",
        [Examinator] = "M-013",
        [Begeleider] = "M-021",
        [AppBeheerder] = "M-031",
        [Security] = "M-041",
    };

    /// <summary>De medewerkercode bij een voorbeeldnaam; wat al een code is, blijft zoals het is.</summary>
    public static string Code(string wie) => Codes.GetValueOrDefault(wie, wie);

    public static readonly IReadOnlyList<Profiel> Profielen =
    [
        new("wiskunde", "Wiskunde met MATLAB", false, ["MATLAB R2026b", "Signal Processing Toolbox"]),
        new("wiskunde-basis", "Wiskunde basis", false, ["Calculator"]),
        new("basis", "Basis Windows 11", false, ["Word", "Excel"]),
        new("statistiek", "Statistiek met SPSS en R", false, ["SPSS 31", "R 4.5", "RStudio"]),
        new("natuurkunde", "Natuurkunde met Python", false, ["Python 3.13", "Jupyter"]),
        new("scheikunde", "Scheikunde met ChemDraw", false, ["ChemDraw 23"]),
        new("informatica", "Informatica met Visual Studio", false, ["Visual Studio 2026", "Git"]),
        new("tekenen", "Technisch Tekenen", true, ["AutoCAD 2027", "ArcGIS Pro 3.6"], GeheugenGb: 28, GpuPool: true),
    ];

    public static readonly IReadOnlyList<Netwerk> Netwerken =
    [
        new("n-west", "West", "westeurope", "/21", 612, 380, true, [BeperkingsFactor.Adressen, BeperkingsFactor.Quotum], 1520),
        new("n-noord", "Noord", "northeurope", "/21", 540, 340, true, [BeperkingsFactor.Quotum], 1400),
        new("n-zweden", "Zweden", "swedencentral", "/22", 1019, 260, false, [BeperkingsFactor.Quotum], 920),
    ];

    /// <summary>Gezien, maar te klein voor een groep: telt nergens mee.</summary>
    public static readonly IReadOnlyList<Netwerk> TeKleineNetwerken =
    [
        new("n-duitsland", "Duitsland", "germanywestcentral", "/27", 21, 0, false, [BeperkingsFactor.Adressen], 0),
    ];

    private const int PerZaal = 48;

    private static readonly string[] Zalen =
    [
        "A1.12", "A1.14", "C0.10", "C0.12", "D2.01", "D2.03", "E1.11", "E1.13", "E1.15", "F0.02", "F0.04",
        "F0.06", "F0.08", "G1.01", "G1.03", "G1.05", "H2.02", "H2.04", "H2.06", "H2.08", "H2.10",
    ];

    public static readonly IReadOnlyList<Examen> Examens = Rooster();

    public static readonly IReadOnlyList<Voorziening> Voorzieningen =
    [
        new("v-1", "e-wiskunde-b", "A1.12", 25, VoorzieningSoort.ExtraTijd, 25, null, new(2026, 12, 18), true),
        new("v-2", "e-wiskunde-b", "C0.10", 3, VoorzieningSoort.Hulpmiddel, 0, "schermvergroting", new(2026, 12, 18), true),
        new("v-3", "e-statistiek-1", "B3.04", 12, VoorzieningSoort.ExtraTijd, 25, null, new(2026, 12, 21), false),
        new("v-4", "e-biologie", "A1.14", 7, VoorzieningSoort.ExtraTijd, 15, null, new(2026, 12, 22), true),
    ];

    public static readonly IReadOnlyList<Logregel> Logboek = Geschiedenis();

    public static Profiel? ZoekProfiel(string id) => Profielen.FirstOrDefault(p => p.Id == id);

    public static Profiel Profiel(string id) => ZoekProfiel(id) ?? throw new InvalidOperationException($"Onbekend profiel: {id}");

    public static Netwerk Netwerk(string id) => Netwerken.First(n => n.Id == id);

    /// <summary>De faculteit van een examen; een examen dat je zelf maakt telt in het voorbeeld bij de bètawetenschappen.</summary>
    public static string Faculteit(string examenId) => examenId switch
    {
        "e-mechanica" or "e-tekenen" or "e-informatica" => Techniek,
        "e-recht-1" or "e-economie" or "e-engels-a" or "e-marketing-1" or "e-geschiedenis" or "e-bedrijfskunde" => EconomieEnRecht,
        _ => Betawetenschappen,
    };

    /// <summary>De standaardreserve: 5 %, en 10 % bij GPU omdat daar minder ruimte te winnen is.</summary>
    public static int ReserveVoor(int studenten, bool gpu = false) => gpu ? (studenten + 9) / 10 : (studenten + 19) / 20;

    /// <summary>Groepen van hoogstens 48 plekken, verdeeld over de netwerken naar hun omvang.</summary>
    public static IReadOnlyList<Groep> Verdeel(int studenten, IReadOnlyList<string> netwerkIds)
    {
        var groepen = new List<Groep>();
        var totaal = netwerkIds.Sum(id => Netwerk(id).Plekken);
        var (netwerk, ruimte, geplaatst) = (0, studenten * Netwerk(netwerkIds[0]).Plekken / totaal, 0);
        for (var i = 0; geplaatst < studenten; i++)
        {
            var grootte = Math.Min(PerZaal, studenten - geplaatst);
            if (geplaatst >= ruimte && netwerk < netwerkIds.Count - 1)
            {
                netwerk++;
                ruimte += studenten * Netwerk(netwerkIds[netwerk]).Plekken / totaal;
            }

            groepen.Add(new(i < Zalen.Length ? Zalen[i] : $"Zaal {i + 1}", grootte, netwerkIds[netwerk]));
            geplaatst += grootte;
        }

        return groepen;
    }

    private static List<Examen> Rooster()
    {
        var ma = new DateOnly(2027, 1, 11);
        DateOnly di = ma.AddDays(1), wo = ma.AddDays(2), don = ma.AddDays(3), vr = ma.AddDays(4);
        return
        [
            Nieuw("e-algebra-1", "Algebra 1", ma, "09:00", 120, 120, "wiskunde-basis", 0.998),
            Nieuw("e-scheikunde-2", "Scheikunde 2", ma, "13:30", 120, 90, "scheikunde", 0.997),
            Nieuw("e-mechanica", "Mechanica", ma, "13:30", 120, 70, "natuurkunde", 0.996),
            Nieuw("e-biologie", "Biologie", di, "09:00", 150, 150, "basis", 0.998),
            Nieuw("e-anatomie", "Anatomie", di, "09:00", 90, 110, "basis", 0.997),
            Nieuw("e-recht-1", "Recht 1", di, "13:30", 180, 200, "basis", 0.997),
            Nieuw("e-economie", "Economie", wo, "09:00", 120, 180, "basis", 0.997),
            Nieuw("e-organische-chemie", "Organische chemie", wo, "09:00", 120, 80, "scheikunde", 0.998),
            Nieuw("e-engels-a", "Engels A", wo, "13:30", 90, 60, "basis", 0.998),
            Nieuw("e-wiskunde-b", "Wiskunde B", don, "09:00", 180, 240, "wiskunde", 0.914) with
            {
                AangevraagdDoor = Examinator,
                Groepen =
                [
                    new("A1.12", 48, "n-west"), new("A1.14", 48, "n-west"), new("C0.10", 24, "n-west"),
                    new("B2.01", 60, "n-noord"), new("B2.03", 60, "n-noord"),
                ],
            },
            Nieuw("e-tekenen", "Technisch Tekenen", don, "09:00", 180, 60, "tekenen", 0.978) with
            {
                Doel = 0.99,
                Eigenaar = Platform,
                Netwerken = ["n-west"],
                Groepen = [new("A2.01", 30, "n-west"), new("A2.03", 30, "n-west")],
            },
            Nieuw("e-statistiek-1", "Statistiek 1", don, "09:00", 180, 600, "statistiek", null) with
            {
                Eigenaar = Examinator,
                Groepen =
                [
                    new("B3.04", 48, "n-noord"), new("B3.06", 48, "n-noord"), new("B3.08", 48, "n-noord"),
                    new("B3.10", 48, "n-noord"), new("C2.01", 48, "n-noord"), new("C2.03", 48, "n-noord"),
                    new("C2.05", 48, "n-noord"), new("D1.01", 48, "n-west"), new("D1.02", 48, "n-west"),
                    new("D1.03", 48, "n-west"), new("E0.05", 48, "n-west"), new("E0.07", 48, "n-west"),
                    new("E0.09", 24, "n-west"),
                ],
            },
            Nieuw("e-natuurkunde-2", "Natuurkunde 2", don, "13:30", 120, 140, "natuurkunde", 0.995),
            Nieuw("e-marketing-1", "Marketing 1", vr, "09:00", 120, 220, "basis", 0.996),
            Nieuw("e-informatica", "Informatica", vr, "09:00", 180, 100, "informatica", 0.998),
            Nieuw("e-geschiedenis", "Geschiedenis", vr, "13:30", 90, 80, "basis", 0.997),
            Nieuw("e-bedrijfskunde", "Bedrijfskunde", vr, "13:30", 120, 130, "basis", 0.997),
        ];
    }

    private static Examen Nieuw(string id, string naam, DateOnly dag, string start, int duur, int studenten, string profielId, double? basis)
    {
        IReadOnlyList<string> netwerken = ["n-west", "n-noord"];
        var reserve = ReserveVoor(studenten, Profiel(profielId).Gpu);
        return new(id, naam, dag, TimeOnly.ParseExact(start, "HH:mm", CultureInfo.InvariantCulture), duur, studenten, reserve, profielId, 0.995, Coordinator, netwerken)
        {
            Basis = basis,
            Groepen = Verdeel(studenten, netwerken),
        };
    }

    private static List<Logregel> Geschiedenis()
    {
        var logboek = new List<Logregel>();
        var aangevraagd = Demotijd.Op(new(2026, 12, 10), new(9, 0));
        var doel = Demotijd.Op(new(2026, 12, 15), new(11, 7));
        foreach (var (examen, nummer) in Examens.Select((e, i) => (e, i)))
        {
            var door = examen.AangevraagdDoor ?? examen.Eigenaar;
            logboek.Add(new(examen.Id, aangevraagd.AddMinutes(nummer), door, BerichtDto.Van(BerichtSoort.LogAangevraagd, door)));
            logboek.Add(new(examen.Id, doel, Coordinator, BerichtDto.Van(BerichtSoort.LogDoel, Argument.Procent(examen.Doel))));
        }

        const string wiskunde = "e-wiskunde-b";
        logboek.Add(new(wiskunde, doel.AddMinutes(1), Coordinator, BerichtDto.Van(BerichtSoort.LogClaim, 132, "West")));
        logboek.Add(new(wiskunde, doel.AddMinutes(1), Coordinator, BerichtDto.Van(BerichtSoort.LogClaim, 120, "Noord")));
        logboek.Add(new(wiskunde, Demotijd.Op(new(2026, 12, 18), new(14, 0)), AppBeheerder, BerichtDto.Van(BerichtSoort.LogImage, "2026.12.4", AppBeheerder)));
        logboek.Add(new(wiskunde, Demotijd.Op(new(2026, 12, 18), new(15, 30)), Begeleider, BerichtDto.Van(BerichtSoort.LogVoorziening, 25)));
        logboek.Add(new(wiskunde, Demotijd.Op(new(2026, 12, 18), new(15, 31)), Begeleider, BerichtDto.Van(BerichtSoort.LogVoorziening, 3)));
        return logboek;
    }
}
