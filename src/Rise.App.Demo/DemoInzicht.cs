using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>
/// Inzicht op de voorbeeldwereld: rapport, kosten, opruimcertificaten, leren en audit. Tijden komen uit het draaiboek van
/// de voorbeeldweek en bedragen zijn ramingen; niets is op Azure gemeten.
/// </summary>
public sealed class DemoInzicht(DemoWereld wereld) : IInzichtBron
{
    private const string Informatica = "e-informatica";
    private const string Incidentapp = "MATLAB";
    private const decimal VasteKosten = 6.50m;
    private const int VertragingDagen = 2;
    private const int Drempel = 30;
    private const double EerstePogingen = 0.973;
    private const int EerderBeginnen = 10;

    private static readonly DateOnly RapportVan = new(2026, 12, 1);
    private static readonly DateOnly RapportTot = new(2027, 1, 31);
    private static readonly DateOnly Kostenmaand = new(2027, 1, 1);

    /// <summary>Het toetssysteem bevestigt het werk van één plek van Informatica pas zaterdag, tenzij iemand eerder opnieuw vraagt.</summary>
    private static readonly DateTimeOffset LateBevestiging = Demotijd.Op(new(2027, 1, 16), new(9, 0));

    private static readonly IReadOnlyList<VoorbeeldMomentDto> Certificaatmomenten =
    [
        Moment(BerichtSoort.VoorbeeldCertificaat, new(2027, 1, 14), new(13, 21)),
        Moment(BerichtSoort.VoorbeeldOpslag, new(2027, 1, 15), new(13, 25)),
    ];

    public ValueTask<RapportDto> RapportAsync(Gebruiker lezer, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var alleenLezen = AlleenCommissie(lezer);
        var van = RapportVan;
        var tot = stand.Vandaag < RapportTot ? stand.Vandaag : RapportTot;
        if (alleenLezen && ActieveLeesrollen(stand) is { Count: > 0 } rollen)
        {
            var eerste = rollen.Min(r => r.Van);
            var laatste = rollen.Max(r => r.Tot);
            van = eerste > van ? eerste : van;
            tot = laatste < tot ? laatste : tot;
        }

        var examens = Zichtbaar(stand, lezer).Where(e => e.Dag >= van && e.Dag <= tot).ToList();
        var opruimingen = examens.Where(e => e.Eind <= stand.Nu).Select(e => Opruiming.Van(stand, e)).ToList();
        var afgerond = opruimingen.Where(o => o.Begonnen).Select(o => o.Examen).ToList();
        var teLaat = afgerond
            .OrderBy(e => e.Begin)
            .Select(e => TeLaatBericht(stand, e))
            .OfType<BerichtDto>()
            .ToList();
        var voorzieningen = stand.Beeld.Voorzieningen.Where(v => afgerond.Any(e => e.Id == v.ExamenId)).ToList();
        var plekken = voorzieningen.Sum(v => v.Plekken);
        var aangetoond = voorzieningen.Where(v => v.Verwerkt).Sum(v => v.Plekken);
        var vangrails = stand.Beeld.Beheer.Vangrails;

        var regels = new List<RapportRegelDto>();
        if (plekken > 0)
        {
            regels.Add(Voorzieningenregel(voorzieningen, plekken, aangetoond));
        }

        if (afgerond.Count > 0)
        {
            regels.Add(new(
                RapportOnderdeel.GelijkeVoorwaarden,
                RegelStand.Goed,
                BerichtDto.Van(BerichtSoort.RapportVanTotaal, afgerond.Count, afgerond.Count),
                [BerichtDto.Van(BerichtSoort.RapportBevroren)]));
            regels.Add(Incidentregel(stand, afgerond));
        }

        if (opruimingen.Count > 0)
        {
            regels.Add(Opruimregel(stand, opruimingen, vangrails.LogboekDagen));
        }

        return ValueTask.FromResult(new RapportDto(
            van,
            tot,
            afgerond.Count,
            examens.Count,
            afgerond.Count(e => Toegang(stand, e) <= KlaarMoment(e)),
            teLaat,
            plekken,
            aangetoond,
            afgerond.Count,
            regels,
            alleenLezen,
            vangrails.RapportmailDagen,
            [Moment(BerichtSoort.VoorbeeldRapport, new(2027, 2, 1), new(8, 0))]));
    }

    public ValueTask<KostenDto> KostenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var plafond = stand.Beeld.Beheer.Vangrails.BudgetPerExamen;
        var examens = stand.Gepubliceerd
            .Where(e => e.Dag.Year == Kostenmaand.Year && e.Dag.Month == Kostenmaand.Month)
            .OrderBy(e => e.Begin)
            .ThenBy(e => e.Naam, StringComparer.Ordinal)
            .Select(e => Kostenregel(stand, e, plafond))
            .ToList();
        var bijgewerkt = Demotijd.Op(stand.Vandaag, new(6, 0));
        return ValueTask.FromResult(new KostenDto(
            Kostenmaand,
            examens,
            VasteKosten,
            VertragingDagen,
            plafond,
            bijgewerkt <= stand.Nu ? bijgewerkt : bijgewerkt.AddDays(-1),
            [Moment(BerichtSoort.VoorbeeldKosten, new(2027, 1, 15), new(18, 0))]));
    }

    public ValueTask<CertificatenDto> CertificatenAsync(Gebruiker lezer, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var certificaten = Zichtbaar(stand, lezer)
            .Where(e => e.Eind <= stand.Nu)
            .OrderByDescending(e => e.Eind)
            .ThenBy(e => e.Naam, StringComparer.Ordinal)
            .Select(e => Opruiming.Van(stand, e))
            .Select(o => (Opruiming: o, Entra: EntraGebleven(stand, o)))
            .Select(x => new CertificaatKopDto(
                x.Opruiming.Examen.Id,
                x.Opruiming.Examen.Naam,
                x.Opruiming.Examen.Dag,
                x.Opruiming.Opgeruimd,
                0,
                x.Opruiming.Open,
                x.Entra,
                x.Opruiming.Schoon && x.Entra == 0 ? RegelStand.Goed : RegelStand.Aandacht))
            .ToList();
        return ValueTask.FromResult(new CertificatenDto(certificaten, Certificaatmomenten));
    }

    public ValueTask<CertificaatDto?> CertificaatAsync(string examenId, Gebruiker lezer, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var examen = Zichtbaar(stand, lezer).FirstOrDefault(e => e.Id == examenId && e.Eind <= stand.Nu);
        return ValueTask.FromResult(examen is null ? null : Certificaat(stand, Opruiming.Van(stand, examen), AlleenCommissie(lezer)));
    }

    public ValueTask<LerenDto> LerenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var examens = stand.Gepubliceerd
            .Where(e => stand.Opruimklaar(e) <= stand.Nu)
            .OrderBy(e => e.Begin)
            .Select(e => new LeerExamenDto(e.Naam, e.Dag, stand.Kans(e), Toegang(stand, e), KlaarMoment(e)))
            .ToList();
        var pogingen = DemoRooster.Pogingen;
        return ValueTask.FromResult(new LerenDto(
            examens,
            examens.Count == 0 ? 0 : examens.Average(e => e.Kans),
            examens.Count(e => e.Bewezen <= e.KlaarMoment),
            Drempel,
            examens.Count >= Drempel && pogingen >= 1000,
            pogingen,
            EerstePogingen,
            Voorstel(stand),
            [Moment(BerichtSoort.VoorbeeldLeren, new(2027, 2, 1), new(9, 30))]));
    }

    public ValueTask<AuditDto> AuditAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var bewaren = stand.Beeld.Beheer.Vangrails.LogboekDagen;
        var vanaf = stand.Nu.AddDays(-bewaren);
        var namen = stand.Beeld.Examens.ToDictionary(e => e.Id, e => e.Naam, StringComparer.Ordinal);
        var regels = Vastgelegd(stand)
            .Where(g => g.Tijdstip <= stand.Nu && g.Tijdstip >= vanaf)
            .OrderByDescending(g => g.Tijdstip)
            .Select(g => new AuditRegelDto(
                g.Tijdstip,
                g.Door is null ? null : Voorbeeldinstelling.Code(g.Door),
                g.Soort,
                MetCodes(g.Bericht),
                g.ExamenId is null ? null : namen.GetValueOrDefault(g.ExamenId),
                g.Reden,
                g.Subreden))
            .ToList();
        return ValueTask.FromResult(new AuditDto(regels, bewaren, Certificaatmomenten));
    }

    public ValueTask<OpdrachtResultaat> ApparatenOpruimenAsync(ApparatenOpruimenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var stand = Stand(staat, nu);
            if (Afgelopen(stand, opdracht.ExamenId) is not { Begonnen: true } opruiming)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (Gedaan(stand, stand.Beeld.Inzicht.Apparaten, opdracht.ExamenId))
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlGedaan));
            }

            staat.Beheer.Apparaten.Add(new(opdracht.ExamenId, stand.Nu, door.Code));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanApparaten, opruiming.Verwijderd), opdracht.ExamenId);
        }));

    public ValueTask<OpdrachtResultaat> OpslagOpnieuwAsync(OpslagOpnieuwDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var stand = Stand(staat, nu);
            if (Afgelopen(stand, opdracht.ExamenId) is not { } opruiming)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (opruiming.Vast == 0)
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlGedaan));
            }

            staat.Beheer.Opslag.Add(new(opdracht.ExamenId, stand.Nu, door.Code));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanOpslagOpnieuw), opdracht.ExamenId);
        }));

    public ValueTask<OpdrachtResultaat> LeerKeuzeAsync(LeerKeuzeDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var stand = Stand(staat, nu);
            if (Voorstel(stand) is not { } voorstel)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (voorstel.Overgenomen is not null)
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlGedaan));
            }

            staat.Beheer.Leerkeuze = new(opdracht.Overnemen, stand.Nu, door.Code);
            return OpdrachtResultaat.Klaar(BerichtDto.Van(Keuzebericht(opdracht.Overnemen)));
        }));

    public ValueTask<OpdrachtResultaat> AtelierVoorstelAsync(AtelierVoorstelDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            var stand = Stand(staat, nu);
            if (Afgelopen(stand, opdracht.ExamenId) is not { } opruiming || Leerpunt(stand, opruiming.Examen) is null)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (Gedaan(stand, stand.Beeld.Inzicht.AtelierVoorstellen, opdracht.ExamenId))
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlGedaan));
            }

            staat.Beheer.AtelierVoorstellen.Add(new(opdracht.ExamenId, stand.Nu, door.Code));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanAtelierVoorstel), opdracht.ExamenId);
        }));

    private Examenstand Stand(DateTimeOffset nu) => new(wereld.Lees(), nu.ToOffset(Demotijd.Offset));

    private static Examenstand Stand(Wereldstaat staat, DateTimeOffset nu) => new(staat.Kopie(), nu.ToOffset(Demotijd.Offset));

    private static VoorbeeldMomentDto Moment(BerichtSoort soort, DateOnly dag, TimeOnly tijd) => new(BerichtDto.Van(soort), Demotijd.Op(dag, tijd));

    /// <summary>De commissie zonder andere rol ziet alleen haar leesrol, zonder codes en redenen.</summary>
    private static bool AlleenCommissie(Gebruiker lezer) =>
        lezer.Rollen.Contains(Rollen.Commissie)
        && !lezer.Rollen.Contains(Rollen.Platformbeheerder)
        && !lezer.Rollen.Contains(Rollen.SecurityPrivacy)
        && !lezer.Rollen.Contains(Rollen.Toetscoordinator);

    private static List<Leesrol> ActieveLeesrollen(Examenstand stand) =>
        [.. stand.Beeld.Beheer.Leesrollen.Where(r => r.Gegeven <= stand.Nu && !(r.Ingetrokken <= stand.Nu) && r.GeldigTot >= stand.Vandaag)];

    private static List<Examen> Zichtbaar(Examenstand stand, Gebruiker lezer)
    {
        if (!AlleenCommissie(lezer))
        {
            return [.. stand.Gepubliceerd];
        }

        var rollen = ActieveLeesrollen(stand);
        return [.. stand.Gepubliceerd.Where(e => rollen.Any(r =>
            r.Faculteit == Voorbeeldinstelling.Faculteit(e.Id) && e.Dag >= r.Van && e.Dag <= r.Tot))];
    }

    private static Opruiming? Afgelopen(Examenstand stand, string examenId) =>
        stand.Gepubliceerd.FirstOrDefault(e => e.Id == examenId && e.Eind <= stand.Nu) is { } examen ? Opruiming.Van(stand, examen) : null;

    private static bool Gedaan(Examenstand stand, IReadOnlyList<Examenactie> acties, string examenId) =>
        acties.Any(a => a.ExamenId == examenId && a.Tijdstip <= stand.Nu);

    private static DateTimeOffset KlaarMoment(Examen examen) => examen.Begin.AddMinutes(-10);

    private static DateTimeOffset? Toegang(Examenstand stand, Examen examen) =>
        Draaiboek.Gereedtijden(examen, stand.Beeld.Regie, stand.Nu).Toegang;

    private static int MinutenTeLaat(Examenstand stand, Examen examen) =>
        Toegang(stand, examen) is { } toegang && toegang > KlaarMoment(examen)
            ? (int)Math.Ceiling((toegang - KlaarMoment(examen)).TotalMinutes)
            : 0;

    private static BerichtDto? TeLaatBericht(Examenstand stand, Examen examen)
    {
        if (Toegang(stand, examen) is null)
        {
            return BerichtDto.Van(BerichtSoort.RapportNietBewezen, examen.Naam);
        }

        var minuten = MinutenTeLaat(stand, examen);
        return minuten > 0 ? BerichtDto.Van(BerichtSoort.RapportTeLaat, examen.Naam, minuten) : null;
    }

    private static RapportRegelDto Voorzieningenregel(IReadOnlyList<Voorziening> voorzieningen, int plekken, int aangetoond)
    {
        var opmerkingen = new List<BerichtDto>();
        opmerkingen.AddRange(voorzieningen
            .Where(v => v.Soort == VoorzieningSoort.ExtraTijd)
            .GroupBy(v => v.ExtraProcent)
            .OrderByDescending(g => g.Key)
            .Select(g => BerichtDto.Van(BerichtSoort.RapportExtraTijd, g.Key, g.Sum(v => v.Plekken))));
        opmerkingen.AddRange(voorzieningen
            .Where(v => v.Soort == VoorzieningSoort.Hulpmiddel)
            .GroupBy(v => v.Hulpmiddel ?? string.Empty, StringComparer.Ordinal)
            .OrderBy(g => g.Key, StringComparer.Ordinal)
            .Select(g => BerichtDto.Van(BerichtSoort.RapportHulpmiddel, g.Key, g.Sum(v => v.Plekken))));
        opmerkingen.Add(BerichtDto.Van(BerichtSoort.RapportVierBewijzen));
        if (aangetoond < plekken)
        {
            opmerkingen.Add(BerichtDto.Van(BerichtSoort.RapportNietAangetoond, plekken - aangetoond));
        }

        return new(
            RapportOnderdeel.Voorzieningen,
            aangetoond == plekken ? RegelStand.Goed : RegelStand.Aandacht,
            BerichtDto.Van(BerichtSoort.RapportAangetoond, aangetoond, plekken),
            opmerkingen);
    }

    private static RapportRegelDto Incidentregel(Examenstand stand, IReadOnlyList<Examen> afgerond)
    {
        var regie = stand.Beeld.Regie;
        var vervangen = afgerond.Sum(e => regie.Vervangingen.Count(v => v.ExamenId == e.Id && v.Tijdstip <= stand.Nu));
        var incidenten = 0;
        var opmerkingen = new List<BerichtDto>();
        if (afgerond.FirstOrDefault(Draaiboek.IncidentSpeelt) is { } examen
            && Draaiboek.IncidentKeuze(regie, examen, stand.Nu) is { } keuze)
        {
            incidenten = 1;
            var naarReserve = keuze.Optie == IncidentOptie.NaarReserve;
            vervangen += keuze.Optie switch
            {
                IncidentOptie.PlekkenVervangen => IncidentDonderdag.Plekken,
                IncidentOptie.NaarReserve => Draaiboek.ReserveBijIncident,
                _ => 0,
            };
            var minuten = (int)Math.Ceiling((Draaiboek.HersteldOp(keuze) - IncidentDonderdag.Gezien(examen)).TotalMinutes);
            opmerkingen.Add(naarReserve
                ? BerichtDto.Van(BerichtSoort.RapportIncidentDeels, IncidentDonderdag.Id, examen.Dag, IncidentDonderdag.Plekken - Draaiboek.ReserveBijIncident)
                : BerichtDto.Van(BerichtSoort.RapportIncident, IncidentDonderdag.Id, examen.Dag, minuten));
        }

        var uitgesteld = afgerond.Count(e =>
            Draaiboek.TekortSpeelt(e) && Draaiboek.Keuze(regie, e, stand.Nu)?.Optie == BesluitOptie.StartUitstellen);
        opmerkingen.Add(uitgesteld == 0
            ? BerichtDto.Van(BerichtSoort.RapportGeenUitstel)
            : BerichtDto.Van(BerichtSoort.RapportUitgesteld, uitgesteld));

        return new(
            RapportOnderdeel.Incidenten,
            vervangen + incidenten + uitgesteld == 0 ? RegelStand.Goed : RegelStand.Aandacht,
            BerichtDto.Van(BerichtSoort.RapportIncidenten, vervangen, incidenten),
            opmerkingen);
    }

    private static RapportRegelDto Opruimregel(Examenstand stand, IReadOnlyList<Opruiming> opruimingen, int logboekDagen)
    {
        var schoon = opruimingen.Count(o => o.Schoon);
        var entra = opruimingen.Where(o => !Gedaan(stand, stand.Beeld.Inzicht.Apparaten, o.Examen.Id)).Sum(o => o.Verwijderd);
        var opmerkingen = new List<BerichtDto>
        {
            schoon == opruimingen.Count
                ? BerichtDto.Van(BerichtSoort.RapportAzureVerwijderd)
                : BerichtDto.Van(BerichtSoort.RapportNogOpen, opruimingen.Count - schoon),
        };
        if (entra > 0)
        {
            opmerkingen.Add(BerichtDto.Van(BerichtSoort.RapportEntraOver, entra));
        }

        opmerkingen.Add(BerichtDto.Van(BerichtSoort.RapportBewaard, logboekDagen));
        return new(
            RapportOnderdeel.Opruimen,
            schoon == opruimingen.Count && entra == 0 ? RegelStand.Goed : RegelStand.Aandacht,
            BerichtDto.Van(BerichtSoort.RapportOpgeruimd, schoon, opruimingen.Count, opruimingen.Sum(o => o.Open)),
            opmerkingen);
    }

    private static KostenExamenDto Kostenregel(Examenstand stand, Examen examen, int plafond)
    {
        var vooraf = Math.Round(
            examen.Plekken * ((examen.DuurMinuten / 60m) + 1) * DemoRooster.PrijsPerUurVan(stand.Gpu(examen)),
            0,
            MidpointRounding.AwayFromZero);
        var klaar = stand.Opruimklaar(examen);
        decimal? na = klaar <= stand.Nu ? RamingNa(examen, stand.Gpu(examen)) : null;

        // Een kleine vaste afwijking per examen: wat Cost Management meldt is nooit precies de raming.
        decimal? werkelijk = na is { } raming && klaar.AddDays(VertragingDagen) <= stand.Nu
            ? Math.Round(raming * (0.97m + (examen.Id.Sum(c => (int)c) % 5 * 0.01m)), 2, MidpointRounding.AwayFromZero)
            : null;
        return new(
            examen.Id,
            examen.Naam,
            examen.Dag,
            Voorbeeldinstelling.Faculteit(examen.Id),
            examen.Plekken,
            vooraf,
            na,
            werkelijk,
            vooraf > plafond);
    }

    /// <summary>De raming na afloop: de bureaubladen tijdens het examen en een half uur eromheen.</summary>
    private static decimal RamingNa(Examen examen, bool gpu) =>
        examen.Plekken * ((examen.DuurMinuten / 60m) + 0.5m) * (gpu ? 0.90m : 0.20m);

    /// <summary>De apparaten van een opgeruimd examen blijven in Entra tot iemand ze met eigen rechten verwijdert.</summary>
    private static int EntraGebleven(Examenstand stand, Opruiming opruiming) =>
        opruiming.Begonnen && !Gedaan(stand, stand.Beeld.Inzicht.Apparaten, opruiming.Examen.Id) ? opruiming.Verwijderd : 0;

    private static CertificaatDto Certificaat(Examenstand stand, Opruiming opruiming, bool zonderPersonen)
    {
        var examen = opruiming.Examen;
        var profiel = stand.Atelier.Profiel(examen.ProfielId);
        var entra = EntraGebleven(stand, opruiming);
        DateTimeOffset? controle = opruiming.Begonnen ? opruiming.Controle : null;
        var regelStand = opruiming.Schoon ? RegelStand.Goed : RegelStand.Aandacht;
        var uitleg = opruiming.Vast > 0 ? BerichtDto.Van(BerichtSoort.CertificaatOpslagNietBevestigd, opruiming.Vast) : null;
        var groepen = Examenstand.Claims(examen).Count - (opruiming.Vast > 0 ? 1 : 0);
        var tijdlijn = RondExamen(stand, examen)
            .OrderBy(g => g.Tijdstip)
            .Select(g => new TijdregelDto(
                g.Tijdstip,
                g.Bericht,
                zonderPersonen || g.Door is null ? null : Voorbeeldinstelling.Code(g.Door),
                zonderPersonen ? null : g.Reden,
                zonderPersonen ? null : g.Subreden))
            .ToList();

        return new(
            examen.Id,
            examen.Naam,
            examen.Dag,
            opruiming.Opgeruimd,
            0,
            opruiming.Open,
            opruiming.Ingetrokken,
            opruiming.Bevestigd,
            opruiming.Bevestigd is null ? OpslagStand.NietBevestigd : OpslagStand.Bevestigd,
            RamingNa(examen, stand.Gpu(examen)),
            [
                new(OpruimSoort.Bureaubladen, opruiming.Verwijderd, controle, regelStand, uitleg),
                new(OpruimSoort.Schijven, opruiming.Verwijderd, controle, regelStand, uitleg),
                new(OpruimSoort.Netwerkkaarten, opruiming.Verwijderd, controle, regelStand, uitleg),
                new(OpruimSoort.Resourcegroepen, groepen, controle, regelStand),
                new(
                    OpruimSoort.Verweesd,
                    0,
                    opruiming.Begonnen ? opruiming.Gepland.AddMinutes(-1) : null,
                    opruiming.Begonnen ? RegelStand.Goed : RegelStand.Aandacht),
                new(
                    OpruimSoort.EntraApparaten,
                    opruiming.Verwijderd,
                    controle,
                    opruiming.Begonnen && entra == 0 ? RegelStand.Goed : RegelStand.Aandacht,
                    entra > 0 ? BerichtDto.Van(BerichtSoort.CertificaatEntraGebleven) : null),
            ],
            tijdlijn,
            Leerpunt(stand, examen),
            Gedaan(stand, stand.Beeld.Inzicht.AtelierVoorstellen, examen.Id),
            stand.Beeld.Beheer.Vangrails.LogboekDagen,
            entra,
            profiel.Naam,
            stand.Atelier.VersieVan(profiel, examen.Begin),
            Keten(stand, profiel, examen, zonderPersonen),
            Certificaatmomenten);
    }

    /// <summary>Wie het image en het profiel van dit examen goedkeurde; de commissie ziet rol en tijd, geen namen.</summary>
    private static IReadOnlyList<AkkoordDto> Keten(Examenstand stand, Profiel profiel, Examen examen, bool zonderPersonen)
    {
        var akkoorden = stand.Atelier.Profielakkoorden(profiel, examen.Begin < stand.Nu ? examen.Begin : stand.Nu);
        return zonderPersonen ? [.. akkoorden.Select(a => a with { Persoon = null, Opmerking = null })] : akkoorden;
    }

    private static BerichtDto? Leerpunt(Examenstand stand, Examen examen)
    {
        if (!Draaiboek.IncidentSpeelt(examen) || stand.Nu < IncidentDonderdag.Gezien(examen))
        {
            return null;
        }

        var versie = stand.Atelier.VersieVan(stand.Atelier.Profiel(examen.ProfielId), IncidentDonderdag.Gezien(examen));
        return BerichtDto.Van(BerichtSoort.LeerpuntHardware, Incidentapp, versie);
    }

    private static LeerVoorstelStandDto? Voorstel(Examenstand stand)
    {
        var laat = stand.Gepubliceerd
            .Where(e => stand.Opruimklaar(e) <= stand.Nu)
            .OrderBy(e => e.Begin)
            .FirstOrDefault(e => MinutenTeLaat(stand, e) > 0);
        if (laat is null)
        {
            return null;
        }

        var netwerk = Draaiboek.Groepen(laat).FirstOrDefault(g => g.Naam == TekortDinsdag.Groep)?.NetwerkId ?? laat.Netwerken[0];
        var keuze = stand.Beeld.Inzicht.Leerkeuze is { } k && k.Tijdstip <= stand.Nu ? k.Overnemen : (bool?)null;
        return new(
            BerichtDto.Van(BerichtSoort.LeerAanleidingTeLaat, laat.Naam, MinutenTeLaat(stand, laat), stand.Netwerk(netwerk).Naam),
            BerichtDto.Van(BerichtSoort.LeerVoorstelEerder, EerderBeginnen),
            keuze);
    }

    private static BerichtSoort Keuzebericht(bool overnemen) =>
        overnemen ? BerichtSoort.GedaanVoorstelOvergenomen : BerichtSoort.GedaanVoorstelGenegeerd;

    /// <summary>Wat er rond een examen is gebeurd in de Regiekamer, tot en met nu.</summary>
    private static List<Gebeurtenis> RondExamen(Examenstand stand, Examen examen)
    {
        var regie = stand.Beeld.Regie;
        var regels = new List<Gebeurtenis>();
        if (Draaiboek.TekortSpeelt(examen))
        {
            regels.Add(new(TekortDinsdag.Gezien(examen), BerichtDto.Van(BerichtSoort.RegieTekortGezien, TekortDinsdag.Plekken, TekortDinsdag.Groep)));
            if (Draaiboek.Keuze(regie, examen, stand.Nu) is { } keuze)
            {
                var soort = keuze.Optie switch
                {
                    BesluitOptie.ReserveInzetten => BerichtSoort.RegieKeuzeReserve,
                    BesluitOptie.ElderVersnellen => BerichtSoort.RegieKeuzeElders,
                    BesluitOptie.StartUitstellen => BerichtSoort.RegieKeuzeUitstel,
                    _ => BerichtSoort.RegieKeuzeSplitsen,
                };
                regels.Add(new(keuze.Tijdstip, BerichtDto.Van(soort, examen.Naam), keuze.Door));
            }
        }

        if (Draaiboek.IncidentSpeelt(examen))
        {
            regels.Add(new(IncidentDonderdag.Gezien(examen), BerichtDto.Van(BerichtSoort.RegieIncidentGezien, IncidentDonderdag.Plekken, Incidentapp)));
            if (Draaiboek.IncidentKeuze(regie, examen, stand.Nu) is { } keuze)
            {
                var bericht = keuze.Optie switch
                {
                    IncidentOptie.PlekkenVervangen => BerichtDto.Van(BerichtSoort.RegieIncidentVervangen, examen.Naam, IncidentDonderdag.Plekken),
                    IncidentOptie.VorigeVersie => BerichtDto.Van(BerichtSoort.RegieIncidentVorigeVersie, examen.Naam),
                    _ => BerichtDto.Van(BerichtSoort.RegieIncidentReserve, examen.Naam),
                };
                regels.Add(new(keuze.Tijdstip, bericht, keuze.Door));

                // Met alleen de reserve blijven er plekken stuk: dan is het niet opgelost.
                if (keuze.Optie != IncidentOptie.NaarReserve)
                {
                    var opgelost = Draaiboek.HersteldOp(keuze);
                    var minuten = (int)Math.Ceiling((opgelost - IncidentDonderdag.Gezien(examen)).TotalMinutes);
                    regels.Add(new(opgelost, BerichtDto.Van(BerichtSoort.TijdIncidentOpgelost, minuten)));
                }
            }
        }

        regels.AddRange(Draaiboek.StoringenVan(examen)
            .Where(s => s.Punt == PlekPunt.VerbindingVerbroken)
            .Select(s => new Gebeurtenis(examen.Begin.AddMinutes(s.Minuten), BerichtDto.Van(BerichtSoort.RegieVerbindingVerbroken, s.Plek))));
        regels.AddRange(regie.Vervangingen
            .Where(v => v.ExamenId == examen.Id)
            .Select(v => new Gebeurtenis(
                v.Tijdstip, BerichtDto.Van(BerichtSoort.RegieVervangen, v.Plek), v.Door, v.Reden, v.Subreden)));
        regels.AddRange(regie.Verlengingen
            .Where(v => v.ExamenId == examen.Id)
            .Select(v => new Gebeurtenis(
                v.Tijdstip, BerichtDto.Van(BerichtSoort.RegieVerlengd, v.Plek, v.Minuten), v.Door, v.Reden, v.Subreden)));
        return [.. regels.Where(r => r.Tijdstip <= stand.Nu)];
    }

    /// <summary>Alles wat iemand vastlegde, voor het auditlogboek.</summary>
    private static IEnumerable<Gebeurtenis> Vastgelegd(Examenstand stand)
    {
        var beeld = stand.Beeld;
        var regie = beeld.Regie;
        var atelier = beeld.Atelier;
        var inzicht = beeld.Inzicht;

        foreach (var regel in beeld.Logboek)
        {
            yield return new(regel.Tijdstip, regel.Bericht, regel.Door, Soort: AuditSoort.Examen, ExamenId: regel.ExamenId);
        }

        foreach (var examen in stand.Gepubliceerd)
        {
            foreach (var gebeurtenis in RondExamen(stand, examen))
            {
                yield return gebeurtenis with { ExamenId = examen.Id };
            }
        }

        foreach (var voorstel in regie.Voorstellen)
        {
            yield return new(
                voorstel.Tijdstip,
                BerichtDto.Van(BerichtSoort.AuditVerlengvoorstel, voorstel.Plek, voorstel.Minuten),
                voorstel.Door,
                voorstel.Reden,
                voorstel.Subreden,
                ExamenId: voorstel.ExamenId);
        }

        foreach (var bericht in regie.Zaalberichten)
        {
            yield return new(bericht.Tijdstip, BerichtDto.Van(BerichtSoort.AuditZaalbericht, bericht.BesluitId));
        }

        foreach (var bevestiging in regie.Mapbevestigingen)
        {
            yield return new(
                bevestiging.Tijdstip,
                BerichtDto.Van(BerichtSoort.AuditExamenmapBevestigd),
                bevestiging.Door,
                ExamenId: bevestiging.ExamenId);
        }

        foreach (var zoek in regie.Zoeklog.Where(z => z.Handeling is ZoekHandeling.Gezocht or ZoekHandeling.IdentiteitGetoond))
        {
            var soort = zoek.Handeling == ZoekHandeling.Gezocht ? BerichtSoort.AuditGezocht : BerichtSoort.AuditIdentiteit;
            yield return new(zoek.Tijdstip, BerichtDto.Van(soort, zoek.Plek), zoek.Door, zoek.Reden, zoek.Subreden);
        }

        foreach (var akkoord in atelier.Akkoorden)
        {
            var onderwerp = stand.Atelier.ZoekProfiel(akkoord.Onderwerp)?.Naam ?? akkoord.Onderwerp;
            var soort = akkoord.Gegeven ? BerichtSoort.AuditAkkoord : BerichtSoort.AuditAfgewezen;
            yield return new(akkoord.Tijdstip, BerichtDto.Van(soort, onderwerp), akkoord.Persoon, Soort: AuditSoort.Atelier);
        }

        foreach (var intrekking in atelier.Intrekkingen)
        {
            yield return new(
                intrekking.Tijdstip,
                BerichtDto.Van(BerichtSoort.AuditIntrekking, intrekking.Versie),
                intrekking.Door,
                Soort: AuditSoort.Atelier);
        }

        foreach (var keuze in atelier.Keuzes)
        {
            var profiel = stand.Atelier.ZoekProfiel(keuze.ProfielId)?.Naam ?? keuze.ProfielId;
            yield return new(
                keuze.Tijdstip,
                BerichtDto.Van(BerichtSoort.AuditVersiekeuze, profiel, keuze.Versie),
                keuze.Door,
                Soort: AuditSoort.Atelier);
        }

        foreach (var versie in atelier.Versies)
        {
            yield return new(versie.Aangevraagd, BerichtDto.Van(BerichtSoort.AuditVersie, versie.Versie), versie.Door, Soort: AuditSoort.Atelier);
        }

        foreach (var profiel in atelier.Profielen.Where(p => p.Aangemaakt is not null))
        {
            yield return new(
                profiel.Aangemaakt!.Value,
                BerichtDto.Van(BerichtSoort.AuditProfielGemaakt, profiel.Naam),
                profiel.AangemaaktDoor,
                Soort: AuditSoort.Atelier);
        }

        foreach (var wijziging in beeld.Beheer.Wijzigingen)
        {
            yield return new(wijziging.Tijdstip, wijziging.Bericht, wijziging.Door, Soort: AuditSoort.Beheer);
        }

        foreach (var actie in inzicht.Apparaten)
        {
            yield return new(
                actie.Tijdstip,
                BerichtDto.Van(BerichtSoort.AuditApparatenOpgeruimd),
                actie.Door,
                Soort: AuditSoort.Opruimen,
                ExamenId: actie.ExamenId);
        }

        foreach (var actie in inzicht.Opslag)
        {
            yield return new(
                actie.Tijdstip,
                BerichtDto.Van(BerichtSoort.AuditOpslagOpnieuw),
                actie.Door,
                Soort: AuditSoort.Opruimen,
                ExamenId: actie.ExamenId);
        }

        foreach (var actie in inzicht.AtelierVoorstellen)
        {
            yield return new(
                actie.Tijdstip,
                BerichtDto.Van(BerichtSoort.GedaanAtelierVoorstel),
                actie.Door,
                Soort: AuditSoort.Atelier,
                ExamenId: actie.ExamenId);
        }

        if (inzicht.Leerkeuze is { } leerkeuze)
        {
            yield return new(leerkeuze.Tijdstip, BerichtDto.Van(Keuzebericht(leerkeuze.Overnemen)), leerkeuze.Door, Soort: AuditSoort.Beheer);
        }
    }

    /// <summary>Voorbeeldnamen in een bericht worden medewerkercodes; andere namen blijven.</summary>
    private static BerichtDto MetCodes(BerichtDto bericht) => bericht with
    {
        Argumenten = [.. bericht.Argumenten.Select(a => a.Naam is { } naam ? a with { Naam = Voorbeeldinstelling.Code(naam) } : a)],
    };

    private sealed record Gebeurtenis(
        DateTimeOffset Tijdstip,
        BerichtDto Bericht,
        string? Door = null,
        RedenCode? Reden = null,
        SubRedenCode? Subreden = null,
        AuditSoort Soort = AuditSoort.Regiekamer,
        string? ExamenId = null);

    /// <summary>Het opruimen van een afgelopen examen; niets wordt verwijderd zonder bevestiging dat het werk veilig is.</summary>
    private sealed record Opruiming(
        Examen Examen,
        DateTimeOffset Gepland,
        DateTimeOffset? Ingetrokken,
        DateTimeOffset? Bevestigd,
        bool Begonnen)
    {
        /// <summary>Plekken die na het geplande moment blijven staan.</summary>
        public int Vast => Begonnen && Bevestigd is null ? 1 : 0;

        public int Verwijderd => Examen.Plekken - Vast;

        public int Open => Begonnen ? Vast : Examen.Plekken;

        public bool Schoon => Begonnen && Vast == 0;

        public DateTimeOffset Controle =>
            Bevestigd is { } bevestigd && bevestigd.AddMinutes(5) > Gepland.AddMinutes(-2) ? bevestigd.AddMinutes(5) : Gepland.AddMinutes(-2);

        public DateTimeOffset? Opgeruimd => Schoon ? (Controle > Gepland ? Controle : Gepland) : null;

        public static Opruiming Van(Examenstand stand, Examen examen)
        {
            var gepland = stand.Opruimklaar(examen);
            var bevestigd = gepland.AddMinutes(-30);
            if (examen.Id == Informatica)
            {
                var opnieuw = stand.Beeld.Inzicht.Opslag
                    .Where(a => a.ExamenId == examen.Id)
                    .Select(a => a.Tijdstip)
                    .Append(LateBevestiging)
                    .Min();
                bevestigd = opnieuw > bevestigd ? opnieuw : bevestigd;
            }

            var ingetrokken = gepland.AddMinutes(-29);
            return new(
                examen,
                gepland,
                ingetrokken <= stand.Nu ? ingetrokken : null,
                bevestigd <= stand.Nu ? bevestigd : null,
                gepland <= stand.Nu);
        }
    }
}
