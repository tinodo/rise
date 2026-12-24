using Rise.App.Contracts;

namespace Rise.App.Domain;

/// <summary>
/// De agenda: vraag en aanbod per uur voor een dag en een venster, afgeleid uit de feed van de engine.
/// Het venster werkt per uur: een examen telt mee in elk uur waarin het draait, en elk uur van het venster telt mee,
/// ook een uur waarvoor een netwerk geen rij heeft (dan is er daar geen aanbod bekend).
/// Plekken zijn niet uitwisselbaar: gewone plekken en GPU-plekken (per profiel) tellen apart, en een overschot in de ene
/// soort dekt geen tekort in de andere. Alleen aangewezen netwerken met geldig bewijs en zonder quotumtekort tellen
/// mee als aanbod; al het andere is voorwaardelijk en staat nooit in "nu beschikbaar".
/// </summary>
public static class AgendaBerekening
{
    public static AgendaDto Bereken(
        EngineFeed feed,
        DateOnly dag,
        TimeOnly van,
        TimeOnly tot,
        ProfielFilter filter)
    {
        ArgumentNullException.ThrowIfNull(feed);
        if (tot <= van)
        {
            throw new ArgumentException("Het venster eindigt niet na het begin.", nameof(tot));
        }

        var profielen = feed.Profiles.ToDictionary(p => p.Id, StringComparer.Ordinal);
        var examens = feed.Exams.Where(e => e.Dag == dag).ToList();
        var gewoneExamens = examens.Where(e => !VraagtGpu(profielen, e)).ToList();
        var gpuExamens = examens.Where(e => VraagtGpu(profielen, e)).ToList();

        var venster = Venster(van, tot);
        var uren = Uren(feed, examens, venster);

        // Een netwerk telt pas mee als het is aangewezen, het bewijs geldt en het quotum genoeg is.
        var netwerkenBewezen = feed.Networks.Where(Bewezen).ToList();
        var netwerkenVoorwaardelijk = feed.Networks.Where(n => !Bewezen(n)).ToList();

        // De buffer van een GPU-pool is gereserveerd voor het examen dat eronder staat: geen boekbaar aanbod.
        // GPU-plekken tellen per profiel; een pool dekt alleen de examens van zijn eigen profiel.
        var gpuProfielen = gpuExamens.Select(e => e.ProfielId)
            .Concat(feed.GpuPools.Select(p => p.ProfielId))
            .Distinct(StringComparer.Ordinal)
            .ToList();
        var gpuBoekbaar = gpuProfielen.ToDictionary(
            id => id,
            id => feed.GpuPools.Where(p => p.ProfielId == id).Sum(p => Math.Max(0, p.Capaciteit - p.Buffer)),
            StringComparer.Ordinal);
        var gpuCapaciteit = feed.GpuPools.Sum(p => p.Capaciteit);
        var gpuBuffer = feed.GpuPools.Sum(p => p.Buffer);
        var gpuVrij = feed.GpuPools.Sum(p => Math.Max(0, p.Capaciteit - p.Gepland - p.Buffer));

        var telling = new List<UurTelling>();
        foreach (var uur in uren)
        {
            var uurTelling = UurTelling.Leeg(uur);

            if (filter is ProfielFilter.ZonderGpu or ProfielFilter.Alles)
            {
                var vraag = Vraag(gewoneExamens, uur);
                var aanbod = Aanbod(netwerkenBewezen, uur);
                var voorwaardelijk = Aanbod(netwerkenVoorwaardelijk, uur);
                uurTelling = uurTelling.Plus(new UurTelling(
                    uur,
                    vraag,
                    aanbod,
                    voorwaardelijk,
                    Math.Max(0, aanbod - vraag),
                    Math.Max(0, aanbod + voorwaardelijk - vraag),
                    Math.Max(0, vraag - aanbod)));
            }

            if (filter is ProfielFilter.MetGpu or ProfielFilter.Alles)
            {
                foreach (var profiel in gpuProfielen)
                {
                    var vraag = Vraag(gpuExamens.Where(e => e.ProfielId == profiel), uur);
                    var aanbod = gpuBoekbaar[profiel];
                    uurTelling = uurTelling.Plus(new UurTelling(
                        uur,
                        vraag,
                        aanbod,
                        0,
                        Math.Max(0, aanbod - vraag),
                        Math.Max(0, aanbod - vraag),
                        Math.Max(0, vraag - aanbod)));
                }
            }

            telling.Add(uurTelling);
        }

        var perUur = telling.Select(t => new UurPuntDto(t.Uur, t.Vraag, t.Aanbod, t.Voorwaardelijk, t.Tekort)).ToList();
        var inVenster = telling.Where(t => venster.Contains(t.Uur)).ToList();
        var piekVraag = inVenster.Max(t => t.Vraag);
        var aanbodInVenster = inVenster.Min(t => t.Aanbod);
        var nuBeschikbaar = inVenster.Min(t => t.Beschikbaar);
        var tekort = inVenster.Max(t => t.Tekort);
        var voorwaardelijkTotaal = inVenster.Min(t => t.Voorwaardelijk);
        var vrijNaVoorwaarden = inVenster.Min(t => t.VrijNaVoorwaarden);

        return new AgendaDto(
            dag,
            van,
            tot,
            venster,
            filter,
            feed.GeneratedAt,
            feed.SchemaVersion,
            piekVraag,
            aanbodInVenster,
            nuBeschikbaar,
            tekort,
            Voorwaardelijk(filter, netwerkenVoorwaardelijk, venster, voorwaardelijkTotaal, vrijNaVoorwaarden),
            perUur,
            filter == ProfielFilter.MetGpu ? new BeperkingDto(null, null, 0, 0, []) : Beperking(netwerkenBewezen, venster),
            ExamensInVenster(filter == ProfielFilter.Alles ? examens : filter == ProfielFilter.MetGpu ? gpuExamens : gewoneExamens, venster),
            PerProfiel(examens, feed.Profiles, feed.GpuPools, venster, filter),
            new GpuDto(gpuCapaciteit, feed.GpuPools.Sum(p => p.Gepland), gpuBuffer, gpuVrij));
    }

    private static bool Bewezen(FeedNetwork netwerk) =>
        netwerk.Aangewezen && netwerk.BewijsGeldig && netwerk.QuotumTekortVcpu == 0;

    private readonly record struct UurTelling(
        int Uur,
        int Vraag,
        int Aanbod,
        int Voorwaardelijk,
        int Beschikbaar,
        int VrijNaVoorwaarden,
        int Tekort)
    {
        public static UurTelling Leeg(int uur) => new(uur, 0, 0, 0, 0, 0, 0);

        public UurTelling Plus(UurTelling ander) => new(
            Uur,
            Vraag + ander.Vraag,
            Aanbod + ander.Aanbod,
            Voorwaardelijk + ander.Voorwaardelijk,
            Beschikbaar + ander.Beschikbaar,
            VrijNaVoorwaarden + ander.VrijNaVoorwaarden,
            Tekort + ander.Tekort);
    }

    private static bool VraagtGpu(IReadOnlyDictionary<string, FeedProfile> profielen, FeedExam examen) =>
        profielen.TryGetValue(examen.ProfielId, out var profiel) && profiel.VraagtGpu;

    /// <summary>De uren die het venster raakt: 09:00 tot 12:00 is 9, 10 en 11; 09:30 tot 10:15 is 9 en 10.</summary>
    private static IReadOnlyList<int> Venster(TimeOnly van, TimeOnly tot)
    {
        var laatste = tot.Minute == 0 ? tot.Hour - 1 : tot.Hour;
        return [.. Enumerable.Range(van.Hour, Math.Max(0, laatste - van.Hour + 1))];
    }

    private static IReadOnlyList<int> Uren(EngineFeed feed, IReadOnlyList<FeedExam> examens, IReadOnlyList<int> venster)
    {
        var uren = new SortedSet<int>(venster);
        uren.UnionWith(feed.Networks.SelectMany(n => n.Aanbod.Select(a => a.Uur)));
        foreach (var examen in examens)
        {
            uren.UnionWith(Venster(examen.Start, examen.Einde));
        }

        return [.. uren];
    }

    private static int Vraag(IEnumerable<FeedExam> examens, int uur) =>
        examens.Where(e => Venster(e.Start, e.Einde).Contains(uur)).Sum(e => e.Plekken);

    private static int Aanbod(IEnumerable<FeedNetwork> netwerken, int uur) =>
        netwerken.Sum(n => n.Aanbod.Where(a => a.Uur == uur).Sum(a => a.Plekken));

    /// <summary>Wat een netwerk het hele venster levert: het minimum over de uren, en een uur zonder rij telt als nul.</summary>
    private static int Aanbod(IEnumerable<FeedNetwork> netwerken, IReadOnlyList<int> venster) =>
        venster.Count == 0 ? 0 : venster.Min(uur => Aanbod(netwerken, uur));

    private static IReadOnlyList<ExamenVraagDto> ExamensInVenster(IEnumerable<FeedExam> examens, IReadOnlyList<int> venster) =>
        [.. examens
            .Where(e => Venster(e.Start, e.Einde).Any(venster.Contains))
            .OrderByDescending(e => e.Plekken)
            .ThenBy(e => e.Naam, StringComparer.Ordinal)
            .Select(e => new ExamenVraagDto(e.Naam, e.Plekken))];

    private static VoorwaardelijkDto Voorwaardelijk(
        ProfielFilter filter,
        IReadOnlyList<FeedNetwork> netwerken,
        IReadOnlyList<int> venster,
        int totaal,
        int vrijNaVoorwaarden)
    {
        if (filter == ProfielFilter.MetGpu)
        {
            return new VoorwaardelijkDto(0, 0, []);
        }

        // Een netwerk hoort in de lijst als het in minstens een uur van het venster iets zou leveren: de belofte
        // "zodra ..." geldt pas als alle netwerken in de lijst aan hun voorwaarden voldoen.
        var lijst = netwerken
            .Select(n => (Netwerk: n, Plekken: Aanbod([n], venster)))
            .Where(b => venster.Any(uur => Aanbod([b.Netwerk], uur) > 0))
            .OrderByDescending(b => b.Plekken)
            .ThenBy(b => b.Netwerk.Naam, StringComparer.Ordinal)
            .Select(b => new VoorwaardelijkNetwerkDto(
                b.Netwerk.Naam,
                b.Plekken,
                !b.Netwerk.Aangewezen,
                !b.Netwerk.BewijsGeldig,
                b.Netwerk.QuotumTekortVcpu))
            .ToList();
        return new VoorwaardelijkDto(totaal, totaal == 0 ? 0 : vrijNaVoorwaarden, lijst);
    }

    /// <summary>
    /// De bindende beperking beschrijft het uur waarin het aanbod van de bewezen netwerken het kleinst is: dezelfde
    /// bijdragen die tot het getal "aanbod" leiden, niet de som van losse minima.
    /// </summary>
    private static BeperkingDto Beperking(
        IReadOnlyList<FeedNetwork> bewezen,
        IReadOnlyList<int> venster)
    {
        if (bewezen.Count == 0)
        {
            return new BeperkingDto(null, null, 0, 0, []);
        }

        var krapsteUur = venster
            .Select(uur => (Uur: uur, Aanbod: Aanbod(bewezen, uur)))
            .OrderBy(u => u.Aanbod)
            .ThenBy(u => u.Uur)
            .First().Uur;
        var bijdragen = bewezen
            .Select(n => (Netwerk: n, Plekken: Aanbod([n], krapsteUur)))
            .OrderByDescending(b => b.Plekken)
            .ThenBy(b => b.Netwerk.Naam, StringComparer.Ordinal)
            .ToList();
        var grootste = bijdragen[0];
        return new BeperkingDto(
            grootste.Netwerk.Naam,
            grootste.Netwerk.BeperktDoor,
            grootste.Plekken,
            bijdragen.Sum(b => b.Plekken),
            [.. bijdragen.Select(b => new NetwerkBijdrageDto(b.Netwerk.Naam, b.Plekken))]);
    }

    private static IReadOnlyList<ProfielRegelDto> PerProfiel(
        IReadOnlyList<FeedExam> examens,
        IReadOnlyList<FeedProfile> profielen,
        IReadOnlyList<FeedGpuPool> gpuPools,
        IReadOnlyList<int> venster,
        ProfielFilter filter)
    {
        var regels = new List<ProfielRegelDto>();
        var volgorde = profielen.OrderBy(p => p.VraagtGpu).ToList();
        foreach (var profiel in volgorde)
        {
            if ((filter == ProfielFilter.ZonderGpu && profiel.VraagtGpu) || (filter == ProfielFilter.MetGpu && !profiel.VraagtGpu))
            {
                continue;
            }

            var vraag = examens
                .Where(e => e.ProfielId == profiel.Id && Venster(e.Start, e.Einde).Any(venster.Contains))
                .Sum(e => e.Plekken);
            if (vraag == 0)
            {
                continue;
            }

            regels.Add(new ProfielRegelDto(
                profiel.Naam,
                vraag,
                profiel.VraagtGpu,
                profiel.VraagtGpu ? gpuPools.Where(p => p.ProfielId == profiel.Id).Sum(p => p.Capaciteit) : null));
        }

        return regels;
    }
}
