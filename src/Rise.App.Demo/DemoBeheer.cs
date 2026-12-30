using System.Text.RegularExpressions;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>
/// Beheer op de voorbeeldwereld: de inrichting van begin december, de vangrails, gezondheid en koppelingen.
/// Wijzigingen veranderen alleen het geheugen en komen met code en tijd in het logboek.
/// </summary>
public sealed partial class DemoBeheer(DemoWereld wereld) : IBeheerBron
{
    private static readonly DateOnly Inrichtdag = new(2026, 12, 7);

    private static readonly (StartStap Stap, int Minuten)[] Stappen =
    [
        (StartStap.Verbinden, 6),
        (StartStap.Rechten, 4),
        (StartStap.Ontdekken, 4),
        (StartStap.Netwerken, 16),
        (StartStap.Plan, 5),
        (StartStap.Proef, 10),
    ];

    private static readonly double[] Doelen = [0.99, DemoRooster.StandaardDoel, 0.999];

    private static readonly IReadOnlyList<(string Rol, string[] Medewerkers)> Toewijzingen =
    [
        (Rollen.Toetscoordinator, ["M-011"]),
        (Rollen.Examenleider, ["M-011"]),
        (Rollen.Examenregisseur, ["M-012"]),
        (Rollen.Surveillant, ["M-021", "M-022"]),
        (Rollen.Servicedesk, ["M-023"]),
        (Rollen.Studentbegeleider, ["M-021"]),
        (Rollen.Examinator, ["M-013"]),
        (Rollen.ApplicatieBeheerder, ["M-031"]),
        (Rollen.Platformbeheerder, ["M-012"]),
        (Rollen.SecurityPrivacy, ["M-041"]),
        (Rollen.Commissie, ["M-051"]),
        (Rollen.Netwerkteam, ["M-061"]),
    ];

    public ValueTask<BeheerStartDto> StartAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var stappen = new List<StartStapDto>();
        var klaar = Demotijd.Op(Inrichtdag, new(9, 0));
        var huidige = 0;
        var teGaan = 0;
        foreach (var (stap, minuten) in Stappen)
        {
            klaar = klaar.AddMinutes(minuten);
            var gedaan = stand.Nu >= klaar;
            if (!gedaan)
            {
                huidige = huidige == 0 ? stappen.Count + 1 : huidige;
                teGaan += Math.Min(minuten, (int)Math.Ceiling((klaar - stand.Nu).TotalMinutes));
            }

            stappen.Add(new(
                stap,
                gedaan ? (stap == StartStap.Proef ? StapStand.Bewezen : StapStand.Gedaan)
                    : huidige == stappen.Count + 1 ? StapStand.Nu : StapStand.Gepland,
                gedaan ? Resultaat(stap, stand) : null,
                minuten,
                gedaan ? klaar : null));
        }

        var netwerkenKlaar = stappen[(int)StartStap.Netwerken].Gedaan is not null;
        IReadOnlyList<StartVoorwaardeDto> voorwaarden =
        [
            new(StartVoorwaarde.Toestemming, stand.Nu >= Demotijd.Op(Inrichtdag, new(9, 2)), 2),
            new(StartVoorwaarde.Rollen, stand.Nu >= Demotijd.Op(Inrichtdag, new(11, 30)), 10),
            new(StartVoorwaarde.Netwerken, netwerkenKlaar, 16),
            new(StartVoorwaarde.Privacy, stand.Nu >= Demotijd.Op(new(2026, 12, 10), new(10, 0)), 15),
            new(StartVoorwaarde.Dienstrooster, stand.Nu >= Demotijd.Op(new(2026, 12, 11), new(10, 0)), 10),
            new(StartVoorwaarde.Teams, stand.Nu >= Demotijd.Op(new(2026, 12, 11), new(10, 30)), 5),
        ];

        return ValueTask.FromResult(new BeheerStartDto(
            stappen,
            huidige == 0 ? Stappen.Length : huidige,
            teGaan,
            voorwaarden,
            [
                .. stand.Netwerken.Select(n => new StartNetwerkDto(n.Naam, n.Regio, n.Subnet, n.Aangewezen, false)),
                .. Voorbeeldinstelling.TeKleineNetwerken.Select(n => new StartNetwerkDto(n.Naam, n.Regio, n.Subnet, false, true)),
            ],
            [new(BerichtDto.Van(BerichtSoort.VoorbeeldInrichten), Demotijd.Op(Inrichtdag, new(9, 20)))]));
    }

    public ValueTask<RollenDto> RollenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var beheer = stand.Beeld.Beheer;
        return ValueTask.FromResult(new RollenDto(
            [.. Toewijzingen.Select(t => new RolRegelDto(t.Rol, t.Medewerkers))],
            beheer.Vangrails,
            [
                .. beheer.Leesrollen
                    .Where(l => l.Gegeven <= stand.Nu && !(l.Ingetrokken <= stand.Nu))
                    .Select(l => new LeesrolDto(l.Id, l.Faculteit, l.Van, l.Tot, l.GeldigTot, l.Gegeven, Voorbeeldinstelling.Code(l.Door))),
            ],
            Voorbeeldinstelling.Faculteiten,
            [
                .. beheer.Privacy
                    .Where(p => p.Vastgelegd <= stand.Nu)
                    .Select(p => new PrivacyVerzoekDto(p.Id, p.Code, p.Soort, p.Ontvangen, p.Ontvangen.AddMonths(1), Uitkomst(p, stand.Nu))),
            ],
            [
                .. beheer.Wijzigingen
                    .Where(w => w.Tijdstip <= stand.Nu)
                    .OrderByDescending(w => w.Tijdstip)
                    .Select(w => new WijzigingDto(w.Tijdstip, Voorbeeldinstelling.Code(w.Door), w.Bericht)),
            ],
            []));
    }

    public ValueTask<GezondheidDto> GezondheidAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var dagen = stand.Gepubliceerd
            .GroupBy(e => e.Dag)
            .OrderBy(g => g.Key)
            .Select(g => (Dag: g.Key, Start: g.Min(e => e.Begin), Klaar: g.Max(stand.Opruimklaar)))
            .ToList();
        var vandaag = dagen.FirstOrDefault(d => d.Dag == stand.Vandaag);
        var wakker = vandaag.Dag == stand.Vandaag
            && stand.Nu >= vandaag.Start.AddMinutes(-120)
            && stand.Nu < vandaag.Klaar.AddMinutes(30);
        var volgende = dagen.FirstOrDefault(d => d.Start.AddMinutes(-120) > stand.Nu);
        var toonDag = vandaag.Dag == stand.Vandaag && stand.Nu < vandaag.Klaar.AddMinutes(30) ? vandaag : volgende;

        IReadOnlyList<WakkerStapDto> tijdlijn = toonDag.Dag == default
            ? []
            :
            [
                .. new (WakkerStap Stap, int Minuten)[]
                {
                    (WakkerStap.Wakker, -120),
                    (WakkerStap.WachterZiet, -119),
                    (WakkerStap.Opbouw, -90),
                    (WakkerStap.Examenmap, -60),
                    (WakkerStap.Proef, -39),
                    (WakkerStap.Start, 0),
                }.Select(s => new WakkerStapDto(s.Stap, toonDag.Start.AddMinutes(s.Minuten), stand.Nu >= toonDag.Start.AddMinutes(s.Minuten))),
            ];

        return ValueTask.FromResult(new GezondheidDto(
            wakker,
            toonDag.Dag == default ? null : toonDag.Dag,
            wakker || volgende.Dag == default ? null : volgende.Start.AddMinutes(-120),
            tijdlijn,
            Onderdelen(wakker, stand.Nu, vandaag.Start),
            stand.Nu,
            [new(BerichtDto.Van(BerichtSoort.VoorbeeldGezondheid), Demotijd.Op(IncidentDonderdag.Dag, new(7, 2)))]));
    }

    public ValueTask<KoppelingenDto> KoppelingenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var rapportmail = Demotijd.Op(new(2027, 2, 1), new(8, 0));
        var gemaild = stand.Nu >= rapportmail;
        return ValueTask.FromResult(new KoppelingenDto(
            [
                new(KoppelingSoort.Toetssysteem, OnderdeelStand.Gezond, stand.Nu.AddMinutes(-1), null),
                new(KoppelingSoort.Teams, OnderdeelStand.Gezond, stand.Nu.AddMinutes(-3), BerichtDto.Van(BerichtSoort.KoppelingEigenaren, 2)),
                new(KoppelingSoort.Aanmelddienst, OnderdeelStand.Onbekend, null, null),
                new(KoppelingSoort.ResourceGraph, OnderdeelStand.Gezond, stand.Nu.AddMinutes(-2), null),
                new(KoppelingSoort.Quotum, OnderdeelStand.Gezond, stand.Nu.AddMinutes(-5), BerichtDto.Van(BerichtSoort.KoppelingRegios, 3)),
                new(KoppelingSoort.CostManagement, OnderdeelStand.Verouderd, stand.Nu.AddDays(-2), BerichtDto.Van(BerichtSoort.KoppelingVertraging, 2)),
                new(KoppelingSoort.Rapportmail, gemaild ? OnderdeelStand.Gezond : OnderdeelStand.Onbekend, gemaild ? rapportmail : null, null),
            ],
            stand.Beeld.Beheer.Vangrails.ZoekKenmerk,
            []));
    }

    public ValueTask<TaalWeergaveDto> WeergaveAsync(CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Lees().Beheer.Weergave);

    public ValueTask<OpdrachtResultaat> VangrailsAsync(VangrailsDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        if (Controleer(opdracht) is { } geweigerd)
        {
            return ValueTask.FromResult(geweigerd);
        }

        return ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var oud = staat.Beheer.Vangrails;
            foreach (var wijziging in Wijzigingen(oud, opdracht))
            {
                Log(staat, nu, door, wijziging);
            }

            staat.Beheer.Vangrails = opdracht;
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanVangrails));
        }));
    }

    public ValueTask<OpdrachtResultaat> LeesrolAsync(NieuweLeesrolDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var veld = !Voorbeeldinstelling.Faculteiten.Contains(opdracht.Faculteit, StringComparer.Ordinal) ? nameof(opdracht.Faculteit)
            : opdracht.Tot < opdracht.Van ? nameof(opdracht.Tot)
            : opdracht.GeldigTot < Demotijd.Dag(nu) ? nameof(opdracht.GeldigTot)
            : null;
        if (veld is not null)
        {
            return ValueTask.FromResult(OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelLeesrol), veld));
        }

        return ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var id = FormattableString.Invariant($"lr-{staat.Beheer.Leesrollen.Count + 1}");
            staat.Beheer.Leesrollen.Add(new(id, opdracht.Faculteit, opdracht.Van, opdracht.Tot, opdracht.GeldigTot, nu, door.Code));
            Log(staat, nu, door, BerichtDto.Van(BerichtSoort.BeheerLeesrol, opdracht.Faculteit, opdracht.Van, opdracht.Tot, opdracht.GeldigTot));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanLeesrol), id);
        }));
    }

    public ValueTask<OpdrachtResultaat> LeesrolIntrekkenAsync(LeesrolIntrekkenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var index = staat.Beheer.Leesrollen.FindIndex(l => l.Id == opdracht.Id);
            if (index < 0)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            var leesrol = staat.Beheer.Leesrollen[index];
            if (leesrol.Ingetrokken is not null)
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlGedaan));
            }

            staat.Beheer.Leesrollen[index] = leesrol with { Ingetrokken = nu };
            Log(staat, nu, door, BerichtDto.Van(BerichtSoort.BeheerLeesrolIngetrokken, leesrol.Faculteit));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanLeesrolIngetrokken));
        }));

    public ValueTask<OpdrachtResultaat> PrivacyAsync(NieuwPrivacyVerzoekDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var veld = !CodePatroon().IsMatch(opdracht.Code ?? string.Empty) ? nameof(opdracht.Code)
            : opdracht.Ontvangen > Demotijd.Dag(nu) ? nameof(opdracht.Ontvangen)
            : !Enum.IsDefined(opdracht.Soort) ? nameof(opdracht.Soort)
            : null;
        if (veld is not null)
        {
            return ValueTask.FromResult(OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelPrivacyCode), veld));
        }

        return ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var id = FormattableString.Invariant($"PV-{opdracht.Ontvangen.Year}-{staat.Beheer.Privacy.Count + 1:000}");
            staat.Beheer.Privacy.Add(new(id, opdracht.Code!, opdracht.Soort, opdracht.Ontvangen, nu));
            Log(staat, nu, door, BerichtDto.Van(BerichtSoort.BeheerPrivacy, id));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanPrivacy), id);
        }));
    }

    public ValueTask<OpdrachtResultaat> PrivacyAfhandelenAsync(PrivacyAfhandelenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var index = staat.Beheer.Privacy.FindIndex(p => p.Id == opdracht.Id);
            if (index < 0)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            var verzoek = staat.Beheer.Privacy[index];
            if (verzoek.Uitkomst != PrivacyUitkomst.Open || opdracht.Uitkomst is not (PrivacyUitkomst.Afgehandeld or PrivacyUitkomst.Afgewezen))
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlGedaan));
            }

            staat.Beheer.Privacy[index] = verzoek with { Uitkomst = opdracht.Uitkomst, Afgehandeld = nu };
            var soort = opdracht.Uitkomst == PrivacyUitkomst.Afgehandeld
                ? BerichtSoort.BeheerPrivacyAfgehandeld
                : BerichtSoort.BeheerPrivacyAfgewezen;
            Log(staat, nu, door, BerichtDto.Van(soort, verzoek.Id));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanPrivacy), verzoek.Id);
        }));

    public ValueTask<OpdrachtResultaat> WeergaveOpslaanAsync(TaalWeergaveDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        if (!Enum.IsDefined(opdracht.Taal) || !Enum.IsDefined(opdracht.Groep) || !Enum.IsDefined(opdracht.Plek))
        {
            return ValueTask.FromResult(OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelZoekwaarde)));
        }

        return ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            if (staat.Beheer.Weergave != opdracht)
            {
                staat.Beheer.Weergave = opdracht;
                Log(staat, nu, door, BerichtDto.Van(BerichtSoort.BeheerTaal));
            }

            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanTaal));
        }));
    }

    private static BerichtDto? Resultaat(StartStap stap, Examenstand stand) => stap switch
    {
        StartStap.Verbinden => BerichtDto.Van(BerichtSoort.StartVerbonden, "instelling-examens"),
        StartStap.Ontdekken => BerichtDto.Van(BerichtSoort.StartOntdekt, 6, 4, 3, 3),
        StartStap.Netwerken => BerichtDto.Van(
            BerichtSoort.StartAangewezen,
            stand.Netwerken.Count(n => n.Aangewezen),
            stand.Netwerken.Count + Voorbeeldinstelling.TeKleineNetwerken.Count),
        StartStap.Plan => BerichtDto.Van(BerichtSoort.StartVoorbeeldplan, 20),
        StartStap.Proef => BerichtDto.Van(BerichtSoort.StartProef, 2),
        _ => null,
    };

    private static List<OnderdeelDto> Onderdelen(bool wakker, DateTimeOffset nu, DateTimeOffset start)
    {
        if (!wakker)
        {
            // Alles slaapt op nul; alleen de wachter staat los en meldt zich altijd.
            return
            [
                .. Enum.GetValues<GezondheidsOnderdeel>().Select(o => o == GezondheidsOnderdeel.Wachter
                    ? new OnderdeelDto(o, OnderdeelStand.Gezond, nu.AddMinutes(-1), null)
                    : new OnderdeelDto(o, OnderdeelStand.Onbekend, null, BerichtDto.Van(BerichtSoort.GezondNietGemeten))),
            ];
        }

        var boek = start.AddMinutes(-120);
        return
        [
            new(GezondheidsOnderdeel.Planner, OnderdeelStand.Gezond, nu, null),
            new(GezondheidsOnderdeel.Capaciteitsboek, OnderdeelStand.Gezond, boek, BerichtDto.Van(BerichtSoort.GezondVers, boek)),
            new(GezondheidsOnderdeel.Wachter, OnderdeelStand.Gezond, nu.AddMinutes(-1), null),
            new(GezondheidsOnderdeel.Toetssysteem, OnderdeelStand.Verouderd, nu.AddMinutes(-4), BerichtDto.Van(BerichtSoort.GezondOud, 4)),
            new(GezondheidsOnderdeel.Aanmelddienst, OnderdeelStand.Onbekend, null, BerichtDto.Van(BerichtSoort.GezondNietGemeten)),
            new(GezondheidsOnderdeel.WeesScanner, OnderdeelStand.Gezond, nu.AddMinutes(-10), BerichtDto.Van(BerichtSoort.GezondVerweesd, 0)),
        ];
    }

    private static PrivacyUitkomst Uitkomst(Privacyverzoek verzoek, DateTimeOffset nu) =>
        verzoek.Afgehandeld <= nu ? verzoek.Uitkomst : PrivacyUitkomst.Open;

    private static OpdrachtResultaat? Controleer(VangrailsDto v)
    {
        var (regel, veld) = !Doelen.Contains(v.LaagsteDoel) ? (BerichtSoort.RegelVangrailDoel, nameof(v.LaagsteDoel))
            : v.BudgetPerExamen is < 1 or > 100_000 ? (BerichtSoort.RegelVangrailBedrag, nameof(v.BudgetPerExamen))
            : v.ReservePercentage is < 1 or > 25 ? (BerichtSoort.RegelVangrailReserve, nameof(v.ReservePercentage))
            : v.LogboekDagen is < 30 or > 3650 ? (BerichtSoort.RegelVangrailDagen, nameof(v.LogboekDagen))
            : v.NaamkoppelingDagen is < 1 or > 365 ? (BerichtSoort.RegelVangrailDagen, nameof(v.NaamkoppelingDagen))
            : v.RapportmailDagen is < 1 or > 3650 ? (BerichtSoort.RegelVangrailDagen, nameof(v.RapportmailDagen))
            : v.ZoekKenmerk is { } kenmerk && !Enum.IsDefined(kenmerk) ? (BerichtSoort.RegelZoekwaarde, nameof(v.ZoekKenmerk))
            : !Enum.IsDefined(v.Autopilot) ? (BerichtSoort.RegelZoekwaarde, nameof(v.Autopilot))
            : (default(BerichtSoort), null!);
        return veld is null ? null : OpdrachtResultaat.Weiger(BerichtDto.Van(regel), veld);
    }

    private static IEnumerable<BerichtDto> Wijzigingen(VangrailsDto oud, VangrailsDto nieuw)
    {
        if (nieuw.LaagsteDoel != oud.LaagsteDoel)
        {
            yield return BerichtDto.Van(BerichtSoort.BeheerLaagsteDoel, Argument.Procent(nieuw.LaagsteDoel));
        }

        if (nieuw.BudgetPerExamen != oud.BudgetPerExamen)
        {
            yield return BerichtDto.Van(BerichtSoort.BeheerBudget, (decimal)nieuw.BudgetPerExamen);
        }

        if (nieuw.ReservePercentage != oud.ReservePercentage)
        {
            yield return BerichtDto.Van(BerichtSoort.BeheerReserve, nieuw.ReservePercentage);
        }

        if (nieuw.LogboekDagen != oud.LogboekDagen)
        {
            yield return BerichtDto.Van(BerichtSoort.BeheerLogboek, nieuw.LogboekDagen);
        }

        if (nieuw.NaamkoppelingDagen != oud.NaamkoppelingDagen)
        {
            yield return BerichtDto.Van(BerichtSoort.BeheerNaamkoppeling, nieuw.NaamkoppelingDagen);
        }

        if (nieuw.ZoekKenmerk != oud.ZoekKenmerk)
        {
            yield return BerichtDto.Van(nieuw.ZoekKenmerk switch
            {
                ZoekKenmerk.Studentnummer => BerichtSoort.BeheerZoekStudentnummer,
                ZoekKenmerk.Aanmeldnaam => BerichtSoort.BeheerZoekAanmeldnaam,
                ZoekKenmerk.MedewerkerId => BerichtSoort.BeheerZoekMedewerkerId,
                _ => BerichtSoort.BeheerZoekenUit,
            });
        }

        if (nieuw.RapportmailDagen != oud.RapportmailDagen)
        {
            yield return BerichtDto.Van(BerichtSoort.BeheerRapportmail, nieuw.RapportmailDagen);
        }

        if (nieuw.Autopilot != oud.Autopilot)
        {
            yield return BerichtDto.Van(nieuw.Autopilot switch
            {
                AutopilotNiveau.Waarnemen => BerichtSoort.BeheerAutopilotWaarnemen,
                AutopilotNiveau.Handelen => BerichtSoort.BeheerAutopilotHandelen,
                _ => BerichtSoort.BeheerAutopilotAdviseren,
            });
        }
    }

    private static void Log(Wereldstaat staat, DateTimeOffset nu, Gebruiker door, BerichtDto bericht) =>
        staat.Beheer.Wijzigingen.Add(new(nu, door.Code, bericht));

    private Examenstand Stand(DateTimeOffset nu) => new(wereld.Lees(), nu.ToOffset(Demotijd.Offset));

    [GeneratedRegex("^[A-Z]{1,2}-[0-9]{3,4}$")]
    private static partial Regex CodePatroon();
}
