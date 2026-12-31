using Rise.App.Contracts;
using Rise.App.Domain;

namespace Rise.App.Demo;

/// <summary>
/// Alles wat van een examen is af te leiden op een moment: kans, voorwaarden, fase en bewijs. Rooster, de balk en de feed
/// rekenen allemaal hiermee, zodat de schermen elkaar niet tegenspreken.
/// </summary>
internal sealed class Examenstand(Momentopname beeld, DateTimeOffset nu)
{
    internal static readonly TimeSpan ProefGeldig = TimeSpan.FromHours(24);
    internal static readonly TimeSpan NetwerkGeldig = TimeSpan.FromDays(7);

    public Momentopname Beeld { get; } = beeld;

    public DateTimeOffset Nu { get; } = nu;

    public DateOnly Vandaag => Demotijd.Dag(Nu);

    public IReadOnlyList<Examen> Gepubliceerd { get; } = [.. beeld.Examens.Where(e => e.Gepubliceerd)];

    private Atelierstand? _atelier;

    /// <summary>Versies, goedkeuringen en licenties uit het Atelier op dit moment.</summary>
    public Atelierstand Atelier => _atelier ??= new(Beeld.Atelier, Gepubliceerd, Nu);

    /// <summary>De netwerken zoals ze nu zijn: met wat de instelling intussen heeft aangewezen.</summary>
    public IReadOnlyList<Netwerk> Netwerken { get; } =
        [.. Voorbeeldinstelling.Netwerken.Select(n => n with { Aangewezen = beeld.Aanwijzingen.ContainsKey(n.Id) })];

    /// <summary>Waarop een nieuw examen kan: aangewezen en zonder quotumtekort.</summary>
    public IEnumerable<Netwerk> Boekbaar => Netwerken.Where(n => n.Aangewezen && n.QuotumTekortVcpu == 0);

    public Netwerk Netwerk(string id) => Netwerken.First(n => n.Id == id);

    /// <summary>Het aanbod dat nu telt: aangewezen netwerken zonder quotumtekort.</summary>
    public static int GewoonAanbod { get; } =
        Voorbeeldinstelling.Netwerken.Where(n => n.Aangewezen && n.QuotumTekortVcpu == 0).Sum(n => n.Plekken);

    /// <summary>Alles bij elkaar, ook wat nog niet is aangewezen: meer kan het niet worden.</summary>
    public static int MaximaalAanbod { get; } = Voorbeeldinstelling.Netwerken.Sum(n => n.Plekken);

    public bool Gpu(Examen examen) => Atelier.Profiel(examen.ProfielId).Gpu;

    public static int Aanbod(bool gpu) => gpu ? Capaciteitsmodel.GpuPool : GewoonAanbod;

    /// <summary>De eigen plekken plus die van examens rond dezelfde tijd, lichter naarmate ze verder uit elkaar starten.</summary>
    public double Druk(Examen examen, IEnumerable<Examen> anderen)
    {
        var gpu = Gpu(examen);
        return examen.Plekken + anderen
            .Where(a => a.Id != examen.Id && a.Dag == examen.Dag && Gpu(a) == gpu)
            .Sum(a => a.Plekken * Capaciteitsmodel.Gewicht((a.Start.ToTimeSpan() - examen.Start.ToTimeSpan()).TotalMinutes));
    }

    /// <summary>
    /// De kans in een wereld met een bepaald aanbod. Examens uit het voorbeeldrooster houden hun kans daaruit en schuiven
    /// alleen mee met wat er verandert.
    /// </summary>
    public double Kans(Examen examen, IReadOnlyList<Examen>? wereld = null, int? aanbod = null)
    {
        var gpu = Gpu(examen);
        var model = Capaciteitsmodel.Kans(Druk(examen, wereld ?? Gepubliceerd), aanbod ?? Aanbod(gpu), gpu);
        if (examen.Basis is not { } basis)
        {
            return model;
        }

        var oorspronkelijk = Voorbeeldinstelling.Examens.First(e => e.Id == examen.Id);
        var uitgangspunt = Capaciteitsmodel.Kans(Druk(oorspronkelijk, Voorbeeldinstelling.Examens), Aanbod(gpu), gpu);
        // De haakjes zijn nodig: zonder verandering moet hier exact de basis uitkomen, anders valt 99,5 % net onder het doel.
        return Math.Clamp(basis + (model - uitgangspunt), 0.5, 0.999);
    }

    public IReadOnlyList<FeedVoorwaarde> Voorwaarden(Examen examen, IReadOnlyList<Examen>? wereld = null)
    {
        var profiel = Atelier.Profiel(examen.ProfielId);
        var voorwaarden = new List<FeedVoorwaarde>();
        foreach (var netwerk in NetwerkenVan(examen))
        {
            voorwaarden.Add(new(
                VoorwaardeSoort.NetwerkAangewezen,
                netwerk.Aangewezen ? FeedVoorwaardeToestand.InOrde : FeedVoorwaardeToestand.Ontbreekt,
                netwerk.Naam));
            voorwaarden.Add(new(
                VoorwaardeSoort.NetwerkBewezen,
                NetwerkBewezen(netwerk) ? FeedVoorwaardeToestand.InOrde : FeedVoorwaardeToestand.NietGemeten,
                netwerk.Naam));
        }

        voorwaarden.Add(Atelier.ImageInOrde(profiel)
            ? new(VoorwaardeSoort.ImageGoedgekeurd, FeedVoorwaardeToestand.InOrde)
            : new(VoorwaardeSoort.ImageGoedgekeurd, FeedVoorwaardeToestand.Ontbreekt, Atelier.VersieVan(profiel)));
        foreach (var licentie in Atelier.Licenties(profiel))
        {
            voorwaarden.Add(new(
                VoorwaardeSoort.LicentieOpgegeven,
                Atelier.Opgave(licentie) is { } opgave && opgave.Aantal >= Atelier.Nodig(licentie, examen, wereld)
                    ? FeedVoorwaardeToestand.InOrde
                    : FeedVoorwaardeToestand.Ontbreekt,
                licentie));
        }

        if (profiel.Gpu)
        {
            voorwaarden.Add(new(
                VoorwaardeSoort.GpuBeschikbaar,
                !profiel.GpuPool ? FeedVoorwaardeToestand.Ontbreekt
                    : examen.Plekken + Capaciteitsmodel.GpuBuffer <= Capaciteitsmodel.GpuPool ? FeedVoorwaardeToestand.InOrde
                    : FeedVoorwaardeToestand.Onhaalbaar));
        }
        else if (Druk(examen, wereld ?? Gepubliceerd) > MaximaalAanbod)
        {
            voorwaarden.Add(new(VoorwaardeSoort.NetwerkAangewezen, FeedVoorwaardeToestand.Onhaalbaar));
        }

        return voorwaarden;
    }

    public static IReadOnlyList<ClaimDto> Claims(Examen examen)
    {
        var groepen = examen.Groepen.Count > 0
            ? examen.Groepen
            : Voorbeeldinstelling.Verdeel(examen.Studenten, examen.Netwerken);
        return [.. examen.Netwerken
            .Select((id, i) => new ClaimDto(
                Voorbeeldinstelling.Netwerk(id).Naam,
                groepen.Where(g => g.NetwerkId == id).Sum(g => g.Plekken) + (i == 0 ? examen.Reserve : 0)))
            .Where(c => c.Plekken > 0)];
    }

    /// <summary>Een netwerk telt als bewezen zolang de laatste netwerkproef niet ouder is dan een week.</summary>
    public bool NetwerkBewezen(Netwerk netwerk) => LaatsteNetwerkproef(netwerk) is { } proef && Nu - proef <= NetwerkGeldig;

    /// <summary>De laatste wekelijkse proef van een netwerk; alleen proeven na het aanwijzen tellen.</summary>
    public DateTimeOffset? LaatsteNetwerkproef(Netwerk netwerk)
    {
        var proef = LaatsteMaandagproef(Nu);
        return Aangewezen(netwerk.Id, proef) ? proef : null;
    }

    private bool Aangewezen(string id, DateTimeOffset moment) => Beeld.Aanwijzingen.TryGetValue(id, out var sinds) && sinds <= moment;

    public FeedExam AlsFeedExam(Examen examen, IReadOnlyList<Examen>? wereld = null) => new(
        examen.Id,
        examen.ProfielId,
        examen.Naam,
        examen.Dag,
        examen.Start,
        examen.Einde,
        examen.Plekken,
        Kans(examen, wereld),
        examen.Doel,
        Voorwaarden(examen, wereld));

    public VerwachtingDto Verwachting(Examen examen, IReadOnlyList<Examen>? wereld = null) =>
        VerwachtingsBeoordelaar.Maak(AlsFeedExam(examen, wereld), verouderd: false);

    /// <summary>Het bewijs op dit moment; na het examen blijft de stand van het einde staan.</summary>
    public BewijsBeoordeling Bewijs(Examen examen)
    {
        var moment = Nu < examen.Eind ? Nu : examen.Eind;
        var netwerken = NetwerkenVan(examen).Select(n => n.Naam).ToList();
        var proef = LaatsteProef(examen, moment);
        var metingen = NetwerkenVan(examen)
            .Where(n => Aangewezen(n.Id, proef))
            .Select(n => new BewijsMeting(BewijsLaag.Netwerkproef, n.Naam, proef, ProefGeldig))
            .ToList();
        if (examen.Gepubliceerd)
        {
            var geldigheid = TimeSpan.FromMinutes(Math.Max(240, examen.DuurMinuten + 60));
            var (klaar, toegang) = Draaiboek.Gereedtijden(examen, Beeld.Regie, Nu);
            foreach (var (laag, tijdstip) in new[] { (BewijsLaag.BureaubladenKlaar, klaar), (BewijsLaag.KlaarVoorToegang, toegang) })
            {
                if (tijdstip is { } gemeten && gemeten <= moment)
                {
                    metingen.Add(new(laag, examen.Id, gemeten, geldigheid));
                }
            }
        }

        return BewijsBeoordelaar.Beoordeel(netwerken, examen.Id, metingen, moment);
    }

    public ExamenFase Fase(Examen examen)
    {
        if (examen.Geannuleerd)
        {
            return ExamenFase.Geannuleerd;
        }

        if (examen.Concept)
        {
            return ExamenFase.Concept;
        }

        var (begin, eind) = (examen.Begin, examen.Eind);
        if (Nu < begin.AddDays(-7))
        {
            return ExamenFase.Gepland;
        }

        if (Nu < begin.AddMinutes(-90))
        {
            return ExamenFase.Voorbereid;
        }

        if (Nu < begin.AddMinutes(-30))
        {
            return ExamenFase.Opbouw;
        }

        if (Nu < begin)
        {
            return Bewijs(examen).BewezenGereed ? ExamenFase.BewezenGereed : ExamenFase.Opbouw;
        }

        if (Nu < eind)
        {
            return ExamenFase.Live;
        }

        var klaar = Opruimklaar(examen);
        if (Nu < klaar)
        {
            return ExamenFase.Afbouw;
        }

        return Nu < klaar.AddMinutes(30) ? ExamenFase.Opgeruimd : ExamenFase.Afgerond;
    }

    /// <summary>Wanneer alles van een examen is opgeruimd: ruim een half uur na de laatste plek, niet eerder dan 80 minuten na het einde.</summary>
    public DateTimeOffset Opruimklaar(Examen examen)
    {
        var laatste = Draaiboek.Plekken(Beeld, examen, Nu).Max(p => p.Einde).AddMinutes(35);
        var vroegst = examen.Eind.AddMinutes(80);
        return laatste > vroegst ? laatste : vroegst;
    }

    public ExamenKaartDto Kaart(Examen examen)
    {
        var profiel = Atelier.Profiel(examen.ProfielId);
        var bewezen = examen.Gepubliceerd && Bewijs(examen).BewezenGereed;
        return new(
            examen.Id,
            examen.Naam,
            examen.Dag,
            examen.Start,
            examen.Einde,
            examen.Studenten,
            examen.Reserve,
            profiel.Id,
            profiel.Naam,
            profiel.Gpu,
            profiel.Apps,
            examen.Eigenaar,
            Fase(examen),
            Verwachting(examen),
            bewezen ? BewijsStand.Bewezen : BewijsStand.NogNiet,
            bewezen ? Draaiboek.Gereedtijden(examen, Beeld.Regie, Nu).Toegang : null);
    }

    private IEnumerable<Netwerk> NetwerkenVan(Examen examen) => examen.Netwerken.Select(Netwerk);

    private static DateTimeOffset LaatsteMaandagproef(DateTimeOffset moment)
    {
        var dag = Demotijd.Dag(moment);
        var proef = Demotijd.Op(dag.AddDays(-(((int)dag.DayOfWeek + 6) % 7)), new(14, 0));
        return proef <= moment ? proef : proef.AddDays(-7);
    }

    /// <summary>Netwerkproeven: elke maandag 14:00, de dag voor het examen om 09:00 en tachtig minuten voor de start.</summary>
    private static DateTimeOffset LaatsteProef(Examen examen, DateTimeOffset moment)
    {
        var laatste = LaatsteMaandagproef(moment);
        foreach (var proef in new[] { Demotijd.Op(examen.Dag.AddDays(-1), new(9, 0)), examen.Begin.AddMinutes(-80) })
        {
            if (proef <= moment && proef > laatste)
            {
                laatste = proef;
            }
        }

        return laatste;
    }
}
