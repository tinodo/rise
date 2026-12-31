using System.Globalization;
using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Domain;

namespace Rise.App.Demo;

/// <summary>De app Rooster op de voorbeeldwereld. Niets hiervan raakt Azure: opdrachten veranderen alleen het geheugen.</summary>
public sealed class DemoRooster(DemoWereld wereld) : IRoosterBron
{
    internal const double StandaardDoel = 0.995;
    internal const int MaxPlekken = Grenzen.MaxPlekken;
    internal const int MinDuur = Grenzen.MinDuur;
    internal const int MaxDuur = Grenzen.MaxDuur;
    internal const int MaxNaam = Grenzen.MaxNaam;
    private const int MaxHulpmiddel = Grenzen.MaxHulpmiddel;
    private const int MaxVerschuiving = Grenzen.MaxVerschuiving;
    private const int LaterMinuten = 30;
    private const int GpuNaQuotum = 80;
    internal const int Pogingen = 412;
    internal const decimal PrijsPerUur = 0.1786m;

    /// <summary>De raming per bureaublad per uur; een GPU-bureaublad kost een veelvoud.</summary>
    internal static decimal PrijsPerUurVan(bool gpu) => gpu ? 0.90m : PrijsPerUur;

    private static readonly double[] Doelen = [0.99, StandaardDoel, 0.999];
    private static readonly TimeOnly Middaggrens = new(12, 0);

    public ValueTask<RoosterOverzichtDto> OverzichtAsync(int? week, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var maandag = Maandag(week, stand);
        var zondag = maandag.AddDays(6);
        List<Examen> examens =
        [
            .. stand.Beeld.Examens
                .Where(e => e.Dag >= maandag && e.Dag <= zondag)
                .OrderBy(e => e.Dag)
                .ThenBy(e => e.Start)
                .ThenBy(e => e.Naam, StringComparer.Ordinal),
        ];
        var startcontroles = stand.Gepubliceerd
            .Select(e => Demotijd.Op(e.Dag.AddDays(-1), new(9, 0)))
            .Where(moment => moment > stand.Nu)
            .Order()
            .ToList();

        return Klaar(new RoosterOverzichtDto(
            ISOWeek.GetWeekOfYear(maandag.ToDateTime(TimeOnly.MinValue)),
            maandag,
            zondag,
            Acties(stand, examens),
            [.. examens.Select(stand.Kaart)],
            Weer(stand, maandag, examens),
            startcontroles.Count > 0 ? startcontroles[0] : null));
    }

    public ValueTask<ExamenDetailDto?> ExamenAsync(string id, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var examen = stand.Beeld.Examens.FirstOrDefault(e => e.Id == id);
        return Klaar(examen is null ? null : Detail(stand, examen));
    }

    public ValueTask<RoosterKeuzesDto> KeuzesAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        return Klaar(new RoosterKeuzesDto(
            [.. stand.Atelier.Profielen.Select(p => new ProfielKeuzeDto(p.Id, p.Naam, p.Gpu, p.Apps))],
            [.. stand.Netwerken.Select(n => new NetwerkKeuzeDto(n.Naam, n.Plekken, n.Aangewezen, n.QuotumTekortVcpu))],
            LaagsteDoel(stand),
            ToegestaneDoelen(stand),
            VroegsteDag(stand)));
    }

    public ValueTask<SchattingDto?> SchattingAsync(NieuwExamenDto examen, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        return Klaar(Controleer(stand, examen) is null ? Schatting(stand, examen) : null);
    }

    public ValueTask<WatAlsDto?> WatAlsAsync(string examenId, int minuten, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var examen = stand.Gepubliceerd.FirstOrDefault(e => e.Id == examenId);
        if (examen is null)
        {
            return Klaar<WatAlsDto?>(null);
        }

        var verschoven = examen with { Start = examen.Start.AddMinutes(minuten) };
        var straks = Verschuif(stand, examen.Id, minuten);
        var gpu = stand.Gpu(examen);
        List<EffectDto> effecten =
        [
            .. stand.Gepubliceerd
                .Where(a => a.Dag == examen.Dag && stand.Gpu(a) == gpu)
                .OrderBy(a => a.Start)
                .ThenBy(a => a.Naam, StringComparer.Ordinal)
                .Select(a =>
                {
                    var na = a.Id == examen.Id ? verschoven : a;
                    var (nuStand, straksStand) = (stand.Verwachting(a), stand.Verwachting(na, straks));
                    var effect = Effect(nuStand, straksStand, stand.Kans(na, straks) - stand.Kans(a));
                    return new EffectDto(a.Id, a.Naam, nuStand, straksStand, effect);
                }),
        ];
        return Klaar<WatAlsDto?>(new(examen.Id, examen.Naam, verschoven.Start, minuten, stand.Nu, effecten));
    }

    /// <summary>Alleen twee berekende kansen zijn te vergelijken; anders telt alleen of het onhaalbaar wordt of niet meer is.</summary>
    private static EffectSoort Effect(VerwachtingDto nu, VerwachtingDto straks, double verschil)
    {
        if (nu.Kans is not null && straks.Kans is not null)
        {
            return Math.Abs(verschil) <= 0.0005 ? EffectSoort.Geen
                : verschil > 0 ? EffectSoort.Beter
                : EffectSoort.Slechter;
        }

        var (wasOnhaalbaar, wordtOnhaalbaar) = (nu.Status == StatusTaal.Onhaalbaar, straks.Status == StatusTaal.Onhaalbaar);
        return wasOnhaalbaar == wordtOnhaalbaar ? EffectSoort.Onbekend
            : wasOnhaalbaar ? EffectSoort.Beter
            : EffectSoort.Slechter;
    }

    public ValueTask<VoorzieningenDto> VoorzieningenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var examens = stand.Beeld.Examens.ToDictionary(e => e.Id);
        List<VoorzieningRegelDto> regels =
        [
            .. stand.Beeld.Voorzieningen
                .Where(v => examens.ContainsKey(v.ExamenId))
                .Select(v => (Examen: examens[v.ExamenId], Voorziening: v))
                .OrderBy(x => x.Examen.Begin)
                .ThenBy(x => x.Voorziening.Groep, StringComparer.Ordinal)
                .Select(x => Regel(x.Examen, x.Voorziening)),
        ];
        List<ExamenKeuzeDto> keuzes =
        [
            .. stand.Gepubliceerd
                .Where(e => e.Begin > stand.Nu)
                .OrderBy(e => e.Begin)
                .ThenBy(e => e.Naam, StringComparer.Ordinal)
                .Select(e => new ExamenKeuzeDto(e.Id, e.Naam, e.Dag, e.Start, e.Einde, [.. e.Groepen.Select(g => g.Naam).Order(StringComparer.Ordinal)])),
        ];
        return Klaar(new VoorzieningenDto(regels, keuzes));
    }

    public ValueTask<ImportVoorbeeldDto> ImportVoorbeeldAsync(string tekst, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Klaar(new ImportVoorbeeldDto([.. Importlezer.Lees(tekst, Stand(nu)).Select(r => r.Regel)]));

    public ValueTask<OpdrachtResultaat> MaakExamenAsync(NieuwExamenDto examen, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (string.IsNullOrWhiteSpace(examen.Naam) || examen.Naam.Trim().Length > MaxNaam)
        {
            return Klaar(Weiger(BerichtSoort.RegelNaam, "naam"));
        }

        if (Controleer(stand, examen) is { } fout)
        {
            return Klaar(OpdrachtResultaat.Weiger(fout.Regel, fout.Veld));
        }

        var netwerken = NetwerkIds(stand, examen.Netwerken)!;
        if (!DoelPrijs(stand, examen, netwerken, examen.Doel).TeKoop)
        {
            return Klaar(Weiger(BerichtSoort.RegelNietTeKoop, "doel"));
        }

        var id = wereld.Wijzig(staat => BewaarConcept(staat, examen, netwerken, door, stand.Nu));
        return Klaar(OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanConcept), id));
    }

    public ValueTask<OpdrachtResultaat> ImporteerAsync(ImportOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var regels = Importlezer.Lees(opdracht.Tekst, stand);
        if (!opdracht.AlleenZonderFout && regels.Any(r => r.Regel.Fout))
        {
            return Klaar(Weiger(BerichtSoort.RegelImportFouten, "tekst"));
        }

        var goed = regels.Where(r => r.Aanvraag is not null).ToList();
        if (goed.Count == 0)
        {
            return Klaar(Weiger(BerichtSoort.RegelImportLeeg, "tekst"));
        }

        var aantal = wereld.Wijzig(staat =>
        {
            foreach (var regel in goed)
            {
                BewaarConcept(staat, regel.Aanvraag!, regel.Netwerken, door, stand.Nu);
            }

            return goed.Count;
        });
        return Klaar(OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanGeimporteerd, aantal)));
    }

    public ValueTask<OpdrachtResultaat> VoegVoorzieningToeAsync(NieuweVoorzieningDto voorziening, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Klaar(wereld.Wijzig(staat => Voeg(staat, voorziening, door, Stand(nu).Nu)));

    public ValueTask<OpdrachtResultaat> VoerActieUitAsync(RoosterActieDto actie, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Klaar(wereld.Wijzig(staat => Voer(staat, actie, door, Stand(nu).Nu)));

    /// <summary>
    /// De reserve die bij een doel hoort: hoe hoger het doel, hoe meer extra bureaubladen.
    /// Het reservepercentage van de instelling geldt bij het standaarddoel; hoger of GPU is het dubbele, lager een kwart.
    /// </summary>
    internal static int ReserveBijDoel(int studenten, double doel, bool gpu, int reservePercentage)
    {
        var procent = gpu || doel >= 0.999 ? reservePercentage * 2m : doel >= StandaardDoel ? reservePercentage : reservePercentage / 4m;
        return (int)Math.Ceiling(studenten * procent / 100m);
    }

    private static double LaagsteDoel(Examenstand stand) => stand.Beeld.Beheer.Vangrails.LaagsteDoel;

    private static double[] ToegestaneDoelen(Examenstand stand) => [.. Doelen.Where(d => d >= LaagsteDoel(stand))];

    /// <summary>Een aanvraag moet minstens acht dagen vooruit: dan passen proefzitting en vriesdatum nog.</summary>
    internal static DateOnly VroegsteDag(Examenstand stand) => stand.Vandaag.AddDays(8);

    internal static Examen AlsExamen(string id, NieuwExamenDto aanvraag, IReadOnlyList<string> netwerken, int reservePercentage, bool gpu) => new(
        id,
        aanvraag.Naam?.Trim() ?? string.Empty,
        aanvraag.Dag,
        aanvraag.Start,
        aanvraag.DuurMinuten,
        aanvraag.Plekken,
        ReserveBijDoel(aanvraag.Plekken, aanvraag.Doel, gpu, reservePercentage),
        aanvraag.ProfielId,
        aanvraag.Doel,
        Voorbeeldinstelling.Coordinator,
        netwerken);

    private static ValueTask<T> Klaar<T>(T waarde) => ValueTask.FromResult(waarde);

    private static OpdrachtResultaat Weiger(BerichtSoort regel, string? veld = null) => OpdrachtResultaat.Weiger(BerichtDto.Van(regel), veld);

    private Examenstand Stand(DateTimeOffset nu) => new(wereld.Lees(), nu.ToOffset(Demotijd.Offset));

    private static DateOnly MaandagVan(DateOnly dag) => dag.AddDays(-(((int)dag.DayOfWeek + 6) % 7));

    private static DateOnly Maandag(int? week, Examenstand stand)
    {
        if (week is not { } nummer)
        {
            var volgend = stand.Gepubliceerd.Where(e => e.Eind > stand.Nu).MinBy(e => e.Begin);
            return MaandagVan(volgend?.Dag ?? stand.Vandaag);
        }

        // Een weeknummer zonder jaar: de week met examens, anders de week die het dichtst bij nu ligt.
        var deze = MaandagVan(stand.Vandaag);
        var jaar = ISOWeek.GetYear(stand.Vandaag.ToDateTime(TimeOnly.MinValue));
        return new[] { jaar - 1, jaar, jaar + 1 }
            .Select(j => DateOnly.FromDateTime(ISOWeek.ToDateTime(j, nummer, DayOfWeek.Monday)))
            .OrderByDescending(k => stand.Beeld.Examens.Any(e => MaandagVan(e.Dag) == k))
            .ThenBy(k => Math.Abs(k.DayNumber - deze.DayNumber))
            .First();
    }

    private static List<ActieRegelDto> Acties(Examenstand stand, IReadOnlyList<Examen> examens)
    {
        var regels = new List<(int Orde, double Kans, ActieRegelDto Regel)>();
        foreach (var examen in examens.Where(e => e.Gepubliceerd && e.Begin > stand.Nu))
        {
            var verwachting = stand.Verwachting(examen);
            if (Reden(stand, examen, verwachting.Status) is not { } reden)
            {
                continue;
            }

            var orde = verwachting.Status switch { StatusTaal.Onhaalbaar => 0, StatusTaal.OnderDoel => 1, _ => 2 };
            regels.Add((orde, verwachting.Kans ?? 1, new(examen.Id, reden.Bericht, reden.Actie, examen.Eigenaar, examen.Dag.AddDays(-9))));
        }

        return
        [
            .. regels
                .OrderBy(r => r.Orde)
                .ThenBy(r => r.Kans)
                .ThenBy(r => r.Regel.ExamenId, StringComparer.Ordinal)
                .Select(r => r.Regel),
        ];
    }

    private static (BerichtDto Bericht, ActieDto Actie)? Reden(Examenstand stand, Examen examen, StatusTaal status)
    {
        switch (status)
        {
            case StatusTaal.Onhaalbaar:
                return (BerichtDto.Van(BerichtSoort.TeGroot), new(ActieSoort.Openen, examen.Id));
            case StatusTaal.OnderDoel when stand.Gpu(examen):
                return (BerichtDto.Van(BerichtSoort.GpuBufferTeKlein, examen.Plekken, Capaciteitsmodel.GpuPool), new(ActieSoort.NaarQuotum));
            case StatusTaal.OnderDoel:
                var vraag = stand.Gepubliceerd
                    .Where(a => a.Dag == examen.Dag && !stand.Gpu(a) && a.Start <= examen.Start && examen.Start < a.Einde)
                    .Sum(a => a.Plekken);
                return (
                    BerichtDto.Van(BerichtSoort.TekortZonderGpu, examen.Dag, examen.Start, vraag, Examenstand.GewoonAanbod),
                    new(ActieSoort.WatKanIk, examen.Id));
            case StatusTaal.NietGekwalificeerd when stand.Atelier.OntbrekendeLicentie(examen) is { } tekort:
                return (
                    tekort.Aantal is { } aantal
                        ? BerichtDto.Van(BerichtSoort.LicentieTeWeinig, aantal, tekort.Naam, tekort.Nodig)
                        : BerichtDto.Van(BerichtSoort.LicentieNietOpgegeven, tekort.Naam),
                    new(ActieSoort.VraagLicentieAantal, examen.Eigenaar));
            case StatusTaal.NietGekwalificeerd when !stand.Atelier.ImageInOrde(stand.Atelier.Profiel(examen.ProfielId)):
                return (
                    BerichtDto.Van(BerichtSoort.ImageNietGoedgekeurd, stand.Atelier.VersieVan(stand.Atelier.Profiel(examen.ProfielId))),
                    new(ActieSoort.Openen, examen.Id));
            case StatusTaal.NietGekwalificeerd when stand.Gpu(examen) && !stand.Atelier.Profiel(examen.ProfielId).GpuPool:
                return (BerichtDto.Van(BerichtSoort.GeenGpuPool), new(ActieSoort.NaarQuotum));
            case StatusTaal.NietGekwalificeerd:
                var netwerk = examen.Netwerken.Select(stand.Netwerk).FirstOrDefault(n => !n.Aangewezen);
                return netwerk is null
                    ? null
                    : (BerichtDto.Van(BerichtSoort.OptieNetwerkAanwijzen, netwerk.Naam), new(ActieSoort.VerzoekNetwerk, netwerk.Naam));
            default:
                return null;
        }
    }

    private static List<DagdeelDto> Weer(Examenstand stand, DateOnly maandag, IReadOnlyList<Examen> examens)
    {
        var dagen = Enumerable.Range(0, 5).Select(maandag.AddDays).Concat(examens.Select(e => e.Dag)).Distinct().Order();
        var gewoon = examens.Where(e => e.Gepubliceerd && !stand.Gpu(e)).ToList();
        var weer = new List<DagdeelDto>();
        foreach (var dag in dagen)
        {
            foreach (var middag in new[] { false, true })
            {
                var vraag = gewoon.Where(e => e.Dag == dag && (e.Start >= Middaggrens) == middag).Sum(e => e.Plekken);
                weer.Add(new(dag, middag, vraag, Examenstand.GewoonAanbod, vraag > Examenstand.GewoonAanbod));
            }
        }

        return weer;
    }

    private static ExamenDetailDto Detail(Examenstand stand, Examen examen)
    {
        var gepubliceerd = examen.Gepubliceerd;
        return new(
            stand.Kaart(examen),
            examen.AangevraagdDoor,
            gepubliceerd ? ZwaksteSchakel(stand, examen) : null,
            gepubliceerd && examen.Begin > stand.Nu ? Opties(stand, examen) : [],
            Tijdlijn(stand, examen),
            stand.Bewijs(examen).NaarDto(),
            Stapel(stand, examen),
            gepubliceerd ? Examenstand.Claims(examen) : [],
            [
                .. stand.Beeld.Voorzieningen
                    .Where(v => v.ExamenId == examen.Id)
                    .OrderBy(v => v.Groep, StringComparer.Ordinal)
                    .Select(v => Regel(examen, v)),
            ],
            gepubliceerd ? WaaromNiet(stand, examen) : null,
            gepubliceerd ? new RekenmetaDto(OpVijfMinuten(stand.Nu), Pogingen, true) : null,
            [
                .. stand.Beeld.Logboek
                    .Where(l => l.ExamenId == examen.Id && l.Tijdstip <= stand.Nu)
                    .OrderBy(l => l.Tijdstip)
                    .Select(l => new LogRegelDto(l.Tijdstip, l.Door, l.Bericht)),
            ]);
    }

    private static DateTimeOffset OpVijfMinuten(DateTimeOffset moment) =>
        new(moment.Year, moment.Month, moment.Day, moment.Hour, moment.Minute / 5 * 5, 0, moment.Offset);

    private static ZwaksteSchakelDto? ZwaksteSchakel(Examenstand stand, Examen examen)
    {
        if (stand.Gpu(examen))
        {
            return new(BerichtDto.Van(BerichtSoort.SchakelGpu), null, [BeperkingsFactor.Quotum]);
        }

        var netwerk = examen.Netwerken.Select(stand.Netwerk).Where(n => n.Aangewezen).MaxBy(n => n.Plekken);
        return netwerk is null
            ? null
            : new(
                BerichtDto.Van(BerichtSoort.SchakelNetwerk, netwerk.Naam, netwerk.Plekken, Examenstand.GewoonAanbod),
                netwerk.Naam,
                netwerk.BeperktDoor);
    }

    private static List<OptieDto> Opties(Examenstand stand, Examen examen)
    {
        var opties = new List<OptieDto>();
        if (stand.Atelier.OntbrekendeLicentie(examen) is { } licentie)
        {
            opties.Add(new(
                BerichtDto.Van(BerichtSoort.OptieLicentie, licentie.Naam),
                BerichtDto.Van(BerichtSoort.EffectLicentie),
                BerichtDto.Van(BerichtSoort.DuurDirect),
                null,
                new(ActieSoort.VraagLicentieAantal, examen.Eigenaar),
                true));
        }

        var kans = stand.Kans(examen);
        if (kans >= examen.Doel)
        {
            return opties;
        }

        if (stand.Gpu(examen))
        {
            opties.Add(new(
                BerichtDto.Van(BerichtSoort.OptieGpuQuotum),
                BerichtDto.Van(BerichtSoort.EffectGpuQuotum, GpuNaQuotum, Argument.Procent(stand.Kans(examen, aanbod: GpuNaQuotum))),
                BerichtDto.Van(BerichtSoort.DuurDagenDoor, Voorbeeldinstelling.Platform),
                BerichtDto.Van(BerichtSoort.KostenGeen),
                new(ActieSoort.NaarQuotum),
                opties.Count == 0));
            return opties;
        }

        if (stand.Netwerken.FirstOrDefault(n => !n.Aangewezen) is { } nieuw)
        {
            var met = stand.Kans(examen, aanbod: Examenstand.GewoonAanbod + nieuw.Plekken);
            opties.Add(new(
                BerichtDto.Van(BerichtSoort.OptieNetwerkAanwijzen, nieuw.Naam),
                BerichtDto.Van(BerichtSoort.EffectNetwerkAanwijzen, nieuw.Plekken, Argument.Procent(met), nieuw.QuotumTekortVcpu),
                BerichtDto.Van(BerichtSoort.DuurDagen),
                BerichtDto.Van(BerichtSoort.KostenGeen),
                new(ActieSoort.VerzoekNetwerk, nieuw.Naam),
                opties.Count == 0));
        }

        var ander = stand.Gepubliceerd
            .Where(a => a.Id != examen.Id && a.Dag == examen.Dag && !stand.Gpu(a) && a.Start < examen.Einde && examen.Start < a.Einde)
            .MaxBy(a => a.Plekken);
        if (ander is not null)
        {
            var later = stand.Kans(examen, Verschuif(stand, ander.Id, LaterMinuten));
            if (later - kans > 0.005)
            {
                opties.Add(new(
                    BerichtDto.Van(BerichtSoort.OptieLaterStarten, ander.Naam, LaterMinuten),
                    BerichtDto.Van(BerichtSoort.EffectLaterStarten, Argument.Procent(later)),
                    BerichtDto.Van(BerichtSoort.DuurDirectGoedkeuring),
                    BerichtDto.Van(BerichtSoort.KostenGeen),
                    new(ActieSoort.BekijkVerschuiving, ander.Id),
                    opties.Count == 0));
            }
        }

        if (examen.Doel > LaagsteDoel(stand))
        {
            opties.Add(new(
                BerichtDto.Van(BerichtSoort.OptieDoelVerlagen, Argument.Procent(LaagsteDoel(stand))),
                BerichtDto.Van(BerichtSoort.EffectDoelVerlagen),
                BerichtDto.Van(BerichtSoort.DuurDirect),
                BerichtDto.Van(BerichtSoort.KostenLager),
                new(ActieSoort.VraagDoelVerlaging),
                opties.Count == 0));
        }

        return [.. opties.Take(3)];
    }

    private static List<Examen> Verschuif(Examenstand stand, string id, int minuten) =>
        [.. stand.Gepubliceerd.Select(e => e.Id == id ? e with { Start = e.Start.AddMinutes(minuten) } : e)];

    private static List<TijdlijnStapDto> Tijdlijn(Examenstand stand, Examen examen)
    {
        if (examen.Geannuleerd)
        {
            return [];
        }

        var (dag, nu, vandaag) = (examen.Dag, stand.Nu, stand.Vandaag);
        var bewezen = examen.Gepubliceerd ? StapStand.Bewezen : StapStand.Gedaan;
        var proefzitting = vandaag < dag.AddDays(-14) ? StapStand.Gepland
            : vandaag <= dag.AddDays(-8) ? StapStand.Nu
            : StapStand.Gedaan;
        return
        [
            Datum(TijdlijnStap.Plan, dag.AddDays(-30)),
            new(TijdlijnStap.Proefzitting, dag.AddDays(-14), null, dag.AddDays(-8), proefzitting),
            Datum(TijdlijnStap.Vriesdatum, dag.AddDays(-7)),
            Moment(TijdlijnStap.Startcontrole, dag.AddDays(-1), new(9, 0), bewezen),
            Moment(TijdlijnStap.Opbouw, dag, examen.Start.AddMinutes(-90), StapStand.Gedaan),
            Moment(TijdlijnStap.TweedeControle, dag, examen.Start.AddMinutes(-15), bewezen),
            Periode(TijdlijnStap.Start, examen.Begin, examen.Eind),
            Periode(TijdlijnStap.Afbouw, examen.Eind, stand.Opruimklaar(examen)),
        ];

        TijdlijnStapDto Datum(TijdlijnStap stap, DateOnly op) =>
            new(stap, op, null, null, vandaag >= op ? StapStand.Gedaan : StapStand.Gepland);

        TijdlijnStapDto Moment(TijdlijnStap stap, DateOnly op, TimeOnly tijd, StapStand klaar) =>
            new(stap, op, tijd, null, Demotijd.Op(op, tijd) <= nu ? klaar : StapStand.Gepland);

        TijdlijnStapDto Periode(TijdlijnStap stap, DateTimeOffset van, DateTimeOffset tot) => new(
            stap,
            dag,
            TimeOnly.FromTimeSpan(van.TimeOfDay),
            null,
            nu < van ? StapStand.Gepland : nu < tot ? StapStand.Nu : StapStand.Gedaan);
    }

    private static ProfielStapelDto Stapel(Examenstand stand, Examen examen)
    {
        var atelier = stand.Atelier;
        var profiel = atelier.Profiel(examen.ProfielId);
        var versie = atelier.VersieVan(profiel);
        var vriesdatum = examen.Dag.AddDays(-Atelierstand.BevriesDagen);
        return new(
            profiel.Naam,
            versie,
            profiel.Apps,
            true,
            profiel.Vcpu,
            profiel.GeheugenGb,
            profiel.Gpu,
            [
                Goedkeuring(GoedkeuringSoort.Image, atelier.Akkoord(GoedkeurDoel.Imageversie, versie, GoedkeurRol.ApplicatieBeheerder)),
                Goedkeuring(GoedkeuringSoort.Security, atelier.Akkoord(GoedkeurDoel.Imageversie, versie, GoedkeurRol.Security)),
                Goedkeuring(
                    GoedkeuringSoort.Profiel,
                    atelier.Akkoord(GoedkeurDoel.Profiel, profiel.Id, GoedkeurRol.Examinator, vanaf: atelier.Gewisseld(profiel.Id))),
            ]);

        GoedkeuringDto Goedkeuring(GoedkeuringSoort soort, Akkoordregel? regel) => regel is { Gegeven: true }
            ? new(soort, regel.Persoon, Demotijd.Dag(regel.Tijdstip), true)
            : new(soort, null, vriesdatum, false);
    }

    private static VoorzieningRegelDto Regel(Examen examen, Voorziening v) => new(
        v.Id,
        examen.Id,
        examen.Naam,
        v.Groep,
        v.Plekken,
        v.Soort,
        v.ExtraProcent,
        v.Hulpmiddel,
        EindeMet(examen, v.Soort, v.ExtraProcent),
        v.Aangeleverd,
        v.Verwerkt);

    // Op hele minuten naar boven: een groep krijgt nooit minder tijd dan is toegekend.
    private static TimeOnly EindeMet(Examen examen, VoorzieningSoort soort, int procent) =>
        soort == VoorzieningSoort.ExtraTijd ? examen.Start.AddMinutes(Math.Ceiling(examen.DuurMinuten * (100 + procent) / 100.0)) : examen.Einde;

    private static BerichtDto? WaaromNiet(Examenstand stand, Examen examen)
    {
        if (stand.Gpu(examen) || examen.Doel >= 0.999)
        {
            return null;
        }

        var reserve = ReserveBijDoel(examen.Studenten, 0.999, false, stand.Beeld.Beheer.Vangrails.ReservePercentage);
        var ruimte = Examenstand.GewoonAanbod - (stand.Druk(examen, stand.Gepubliceerd) - examen.Plekken);
        var tekort = (int)Math.Ceiling(examen.Studenten + reserve - ruimte);
        return tekort <= 0
            ? null
            : BerichtDto.Van(
                BerichtSoort.WaaromNietDoel,
                Argument.Procent(0.999),
                Voorbeeldinstelling.Netwerk(examen.Netwerken[0]).Naam,
                Math.Min(reserve, tekort));
    }

    /// <summary>De netwerknamen uit een aanvraag als ID's, of null als er een onbekend of niet boekbaar is.</summary>
    private static List<string>? NetwerkIds(Examenstand stand, IReadOnlyList<string>? namen)
    {
        if (namen is not { Count: > 0 })
        {
            return null;
        }

        var ids = new List<string>();
        foreach (var naam in namen.Distinct(StringComparer.Ordinal))
        {
            if (stand.Boekbaar.FirstOrDefault(n => n.Naam == naam) is not { } netwerk)
            {
                return null;
            }

            ids.Add(netwerk.Id);
        }

        return ids;
    }

    private static (BerichtDto Regel, string Veld)? Controleer(Examenstand stand, NieuwExamenDto examen)
    {
        if (examen.ProfielId is null || stand.Atelier.ZoekProfiel(examen.ProfielId) is null)
        {
            return (BerichtDto.Van(BerichtSoort.RegelProfiel), "profielId");
        }

        if (NetwerkIds(stand, examen.Netwerken) is null)
        {
            return (BerichtDto.Van(BerichtSoort.RegelNetwerk), "netwerken");
        }

        if (examen.Plekken is < 1 or > MaxPlekken)
        {
            return (BerichtDto.Van(BerichtSoort.RegelPlekken, MaxPlekken), "plekken");
        }

        if (examen.DuurMinuten is < MinDuur or > MaxDuur)
        {
            return (BerichtDto.Van(BerichtSoort.RegelDuur), "duur");
        }

        var vroegste = VroegsteDag(stand);
        if (examen.Dag < vroegste)
        {
            return (BerichtDto.Van(BerichtSoort.RegelDag, vroegste), "dag");
        }

        return ToegestaneDoelen(stand).Contains(examen.Doel)
            ? null
            : (BerichtDto.Van(BerichtSoort.RegelDoel, Argument.Procent(LaagsteDoel(stand))), "doel");
    }

    private static SchattingDto Schatting(Examenstand stand, NieuwExamenDto aanvraag)
    {
        var netwerken = NetwerkIds(stand, aanvraag.Netwerken)!;
        var nieuw = AlsExamen("nieuw", aanvraag, netwerken, stand.Beeld.Beheer.Vangrails.ReservePercentage,
            stand.Atelier.Profiel(aanvraag.ProfielId).Gpu);
        return new(
            [.. ToegestaneDoelen(stand).Select(doel => DoelPrijs(stand, aanvraag, netwerken, doel))],
            stand.Verwachting(nieuw, [.. stand.Gepubliceerd, nieuw]),
            nieuw.Reserve);
    }

    private static DoelPrijsDto DoelPrijs(Examenstand stand, NieuwExamenDto aanvraag, IReadOnlyList<string> netwerken, double doel)
    {
        var gpu = stand.Atelier.Profiel(aanvraag.ProfielId).Gpu;
        var examen = AlsExamen("nieuw", aanvraag with { Doel = doel }, netwerken, stand.Beeld.Beheer.Vangrails.ReservePercentage, gpu);
        var bureaubladen = examen.Plekken;
        var anderen = stand.Druk(examen, stand.Gepubliceerd) - bureaubladen;
        var gekozen = netwerken.Sum(id => Voorbeeldinstelling.Netwerk(id).Plekken);
        var ruimte = gpu ? Capaciteitsmodel.GpuPool - Capaciteitsmodel.GpuBuffer - anderen
            : doel >= 0.999 ? Math.Min(gekozen, Examenstand.GewoonAanbod - anderen)
            : gekozen;
        var tekort = (int)Math.Ceiling(bureaubladen - ruimte);
        if (tekort > 0)
        {
            var reden = gpu
                ? BerichtDto.Van(BerichtSoort.GpuBufferTeKlein, (int)Math.Ceiling(bureaubladen + anderen), Capaciteitsmodel.GpuPool)
                : BerichtDto.Van(
                    BerichtSoort.PrijsNetwerkMist,
                    Voorbeeldinstelling.Netwerk(netwerken[0]).Naam,
                    doel >= 0.999 ? Math.Min(examen.Reserve, tekort) : tekort);
            return new(doel, null, null, reden, false);
        }

        var uren = (aanvraag.DuurMinuten / 60m) + 1;
        var prijs = Math.Round(bureaubladen * uren * PrijsPerUurVan(gpu), 0, MidpointRounding.AwayFromZero);
        var opmerking = doel <= LaagsteDoel(stand) ? BerichtDto.Van(BerichtSoort.PrijsMinimum)
            : doel <= StandaardDoel ? BerichtDto.Van(BerichtSoort.PrijsStandaard)
            : null;
        return new(doel, bureaubladen, prijs, opmerking, true);
    }

    private static string BewaarConcept(Wereldstaat staat, NieuwExamenDto aanvraag, IReadOnlyList<string> netwerken, Gebruiker door, DateTimeOffset nu)
    {
        var id = staat.NieuwExamenId();
        var gpu = staat.Atelier.Profielen.First(p => p.Id == aanvraag.ProfielId).Gpu;
        staat.Examens.Add(AlsExamen(id, aanvraag, netwerken, staat.Beheer.Vangrails.ReservePercentage, gpu) with
        {
            Concept = true,
            Groepen = Voorbeeldinstelling.Verdeel(aanvraag.Plekken, netwerken),
        });
        staat.Logboek.Add(new(id, nu, door.Code, BerichtDto.Van(BerichtSoort.LogConcept)));
        return id;
    }

    private static OpdrachtResultaat Voeg(Wereldstaat staat, NieuweVoorzieningDto v, Gebruiker door, DateTimeOffset nu)
    {
        var examen = staat.Examens.FirstOrDefault(e => e.Id == v.ExamenId);
        var groep = examen?.Groepen.FirstOrDefault(g => g.Naam == v.Groep);
        if (examen is null || groep is null || !Enum.IsDefined(v.Soort))
        {
            return OpdrachtResultaat.NietGevonden;
        }

        if (!examen.Gepubliceerd || examen.Begin <= nu)
        {
            return Weiger(BerichtSoort.RegelVoorbij);
        }

        var gebruikt = staat.Voorzieningen
            .Where(x => x.ExamenId == examen.Id && x.Groep == groep.Naam && x.Soort == v.Soort)
            .Sum(x => x.Plekken);
        var vrij = groep.Plekken - gebruikt;
        if (v.Plekken < 1 || v.Plekken > vrij)
        {
            return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelVoorzieningPlekken, vrij, groep.Plekken), "plekken");
        }

        var extra = v.Soort == VoorzieningSoort.ExtraTijd;
        if (extra && v.ExtraProcent is < 1 or > 100)
        {
            return Weiger(BerichtSoort.RegelVoorzieningExtra, "extraProcent");
        }

        var hulpmiddel = extra ? null : v.Hulpmiddel?.Trim();
        if (!extra && (string.IsNullOrEmpty(hulpmiddel) || hulpmiddel.Length > MaxHulpmiddel))
        {
            return Weiger(BerichtSoort.RegelNaam, "hulpmiddel");
        }

        var procent = extra ? v.ExtraProcent : 0;
        var id = staat.NieuweVoorzieningId();
        staat.Voorzieningen.Add(new(id, examen.Id, groep.Naam, v.Plekken, v.Soort, procent, hulpmiddel, Demotijd.Dag(nu), false));
        staat.Logboek.Add(new(examen.Id, nu, door.Code, BerichtDto.Van(BerichtSoort.LogVoorziening, v.Plekken)));
        return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanVoorziening, EindeMet(examen, v.Soort, procent)), id);
    }

    /// <summary>Van concept naar gepland. Capaciteit en netwerken kunnen sinds het opslaan veranderd zijn.</summary>
    private static OpdrachtResultaat Publiceer(Wereldstaat staat, int index, Gebruiker door, DateTimeOffset nu)
    {
        var examen = staat.Examens[index];
        if (!examen.Concept || examen.Geannuleerd)
        {
            return Weiger(BerichtSoort.RegelGeenConcept);
        }

        var stand = new Examenstand(staat.Kopie(), nu);
        var aanvraag = new NieuwExamenDto(
            examen.Naam,
            examen.Dag,
            examen.Start,
            examen.DuurMinuten,
            examen.ProfielId,
            examen.Studenten,
            [.. examen.Netwerken.Select(id => stand.Netwerk(id).Naam)],
            examen.Doel);
        if (Controleer(stand, aanvraag) is { } fout)
        {
            return OpdrachtResultaat.Weiger(fout.Regel);
        }

        if (!DoelPrijs(stand, aanvraag, examen.Netwerken, examen.Doel).TeKoop)
        {
            return Weiger(BerichtSoort.RegelNietTeKoop);
        }

        staat.Examens[index] = examen with { Concept = false };
        staat.Logboek.Add(new(examen.Id, nu, door.Code, BerichtDto.Van(BerichtSoort.LogGepubliceerd)));
        return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanGepubliceerd), examen.Id);
    }

    private static OpdrachtResultaat Voer(Wereldstaat staat, RoosterActieDto actie, Gebruiker door, DateTimeOffset nu)
    {
        var index = staat.Examens.FindIndex(e => e.Id == actie.ExamenId);
        if (index < 0)
        {
            return OpdrachtResultaat.NietGevonden;
        }

        var examen = staat.Examens[index];
        if (actie.Actie == ActieSoort.Publiceren)
        {
            return Publiceer(staat, index, door, nu);
        }

        if (actie.Actie == ActieSoort.Annuleren)
        {
            if (examen.Geannuleerd)
            {
                return Weiger(BerichtSoort.RegelAlGeannuleerd);
            }

            if (examen.Begin <= nu)
            {
                return Weiger(BerichtSoort.RegelVoorbij);
            }

            staat.Examens[index] = examen with { Geannuleerd = true };
            staat.Logboek.Add(new(examen.Id, nu, door.Code, BerichtDto.Van(BerichtSoort.LogGeannuleerd)));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanGeannuleerd), examen.Id);
        }

        BerichtDto log;
        BerichtSoort gedaan;
        switch (actie.Actie)
        {
            case ActieSoort.VraagLicentieAantal when new Examenstand(staat.Kopie(), nu).Atelier.OntbrekendeLicentie(examen) is { } licentie:
                log = BerichtDto.Van(BerichtSoort.LogLicentieGevraagd, licentie.Naam, examen.Eigenaar);
                gedaan = BerichtSoort.GedaanLicentieGevraagd;
                break;
            case ActieSoort.VerzoekNetwerk:
                log = BerichtDto.Van(BerichtSoort.LogNetwerkAangevraagd);
                gedaan = BerichtSoort.GedaanNetwerkAangevraagd;
                break;
            case ActieSoort.VraagDoelVerlaging:
                log = BerichtDto.Van(BerichtSoort.LogDoelVerlaging, Argument.Procent(staat.Beheer.Vangrails.LaagsteDoel));
                gedaan = BerichtSoort.GedaanDoelAangevraagd;
                break;
            case ActieSoort.StelStartVoor when actie.Minuten is { } minuten && minuten != 0 && Math.Abs(minuten) <= MaxVerschuiving:
                log = BerichtDto.Van(BerichtSoort.LogStartVoorstel, examen.Start.AddMinutes(minuten));
                gedaan = BerichtSoort.GedaanTijdVoorgesteld;
                break;
            case ActieSoort.BereidQuotumVoor:
                log = BerichtDto.Van(BerichtSoort.LogQuotumTekst);
                gedaan = BerichtSoort.GedaanQuotumTekst;
                break;
            default:
                return OpdrachtResultaat.NietGevonden;
        }

        var alGevraagd = staat.Logboek.Any(l =>
            l.ExamenId == examen.Id && l.Bericht.Soort == log.Soort && l.Bericht.Argumenten.SequenceEqual(log.Argumenten));
        if (alGevraagd)
        {
            return Weiger(BerichtSoort.RegelAlAangevraagd);
        }

        staat.Logboek.Add(new(examen.Id, nu, door.Code, log));
        if (actie.Actie == ActieSoort.VerzoekNetwerk)
        {
            DemoCapaciteit.VraagAan(staat, nu);
        }

        return OpdrachtResultaat.Klaar(BerichtDto.Van(gedaan), examen.Id);
    }
}
