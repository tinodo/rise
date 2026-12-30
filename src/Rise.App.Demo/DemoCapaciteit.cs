using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Domain;

namespace Rise.App.Demo;

/// <summary>Netwerken en quotum op de voorbeeldwereld. Aanwijzen en verzoeken veranderen alleen het geheugen.</summary>
public sealed class DemoCapaciteit(DemoWereld wereld) : ICapaciteitBron
{
    private const string GewoneFamilie = "Dsv5";
    private const string GpuFamilie = "NCasT4_v3";
    private const string GpuRegio = "westeurope";
    private const string BuitenBeleid = "eastus";
    private const string SubnetGrootte = "/22";
    private const string VoorbeeldExamen = "e-wiskunde-b";
    private const int LicentiePoort = 27000;
    private const int MinVrijeAdressen = 48;
    private const int DagenVoorHetExamen = 9;

    public ValueTask<NetwerkenDto> NetwerkenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        IReadOnlyList<NetwerkRegelDto> regels =
        [
            .. stand.Netwerken.Select(n => Regel(stand, n, n.Aangewezen ? NetwerkStatus.Aangewezen : NetwerkStatus.NogNietAangewezen)),
            .. Voorbeeldinstelling.TeKleineNetwerken.Select(n => Regel(stand, n, NetwerkStatus.TeKlein)),
        ];
        return ValueTask.FromResult(new NetwerkenDto(
            regels,
            (int)Examenstand.NetwerkGeldig.TotalDays,
            (int)Examenstand.ProefGeldig.TotalHours,
            MinVrijeAdressen));
    }

    public ValueTask<NetwerkverzoekDto?> VerzoekAsync(string id, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (stand.Beeld.Netwerkverzoeken.FirstOrDefault(v => v.Id == id) is not { } verzoek)
        {
            return ValueTask.FromResult<NetwerkverzoekDto?>(null);
        }

        var netwerk = stand.Netwerk(verzoek.NetwerkId);
        var klaar = netwerk.Aangewezen && stand.NetwerkBewezen(netwerk);
        var examendag = DrukkeDag(stand, gpu: false);
        IReadOnlyList<VerzoekPuntDto> punten =
        [
            .. Enum.GetValues<VerzoekPunt>().Select(p => new VerzoekPuntDto(p, klaar ? MetingStand.InOrde : MetingStand.NietGemeten)),
        ];
        return ValueTask.FromResult<NetwerkverzoekDto?>(new(
            verzoek.Id,
            netwerk.Id,
            netwerk.Naam,
            netwerk.Regio,
            SubnetGrootte,
            examendag,
            examendag.AddDays(-DagenVoorHetExamen),
            verzoek.Gemaakt,
            Voorbeeldinstelling.Platform,
            !klaar,
            LicentiePoort,
            netwerk.QuotumTekortVcpu,
            punten));
    }

    public ValueTask<QuotumDto> QuotumAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var dag = DrukkeDag(stand, gpu: false);
        var start = stand.Gepubliceerd.Where(e => e.Dag == dag).Select(e => e.Start).DefaultIfEmpty(new(9, 0)).Min();
        var gpuGepland = stand.Gepubliceerd
            .Where(e => Examenstand.Gpu(e) && e.Dag == DrukkeDag(stand, gpu: true))
            .Sum(e => e.Plekken) * Netwerk.VcpuPerPlek;
        var gpuQuotum = Capaciteitsmodel.GpuPool * Netwerk.VcpuPerPlek;

        List<QuotumRegelDto> regels =
        [
            .. stand.Netwerken.Select(n =>
            {
                var gepland = n.Plekken * Netwerk.VcpuPerPlek;
                return new QuotumRegelDto(n.Regio, GewoneFamilie, false, !n.Aangewezen, n.QuotumVcpu, gepland, n.QuotumVcpu - gepland, Status(n.QuotumVcpu - gepland, false), 0);
            }),
        ];
        regels.Add(new(GpuRegio, GpuFamilie, true, false, gpuQuotum, gpuGepland, gpuQuotum - gpuGepland, Status(gpuQuotum - gpuGepland, true), Capaciteitsmodel.GpuBuffer));

        IReadOnlyList<ToegestaanRegelDto> toegestaan =
        [
            .. stand.Netwerken.Select(n => new ToegestaanRegelDto(n.Regio, GewoneFamilie, true, !n.Aangewezen, null)),
            new(GpuRegio, GpuFamilie, true, false, null),
            .. Voorbeeldinstelling.TeKleineNetwerken.Select(n => new ToegestaanRegelDto(n.Regio, GewoneFamilie, false, false, Uitsluiting.TeKlein)),
            new(BuitenBeleid, GewoneFamilie, false, false, Uitsluiting.BuitenBeleid),
        ];
        return ValueTask.FromResult(new QuotumDto(dag, start, regels, Aanvraag(stand), toegestaan));
    }

    public ValueTask<OpdrachtResultaat> WijsAanAsync(
        NetwerkOpdrachtDto opdracht,
        Gebruiker door,
        DateTimeOffset nu,
        CancellationToken cancellationToken) => ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            if (Weigering(staat, opdracht.NetwerkId) is { } weigering)
            {
                return weigering;
            }

            var netwerk = Voorbeeldinstelling.Netwerken.First(n => n.Id == opdracht.NetwerkId);
            staat.Aanwijzingen[netwerk.Id] = nu.ToOffset(Demotijd.Offset);
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanNetwerkAangewezen, netwerk.Naam), netwerk.Id);
        }));

    public ValueTask<OpdrachtResultaat> MaakVerzoekAsync(
        NetwerkOpdrachtDto opdracht,
        Gebruiker door,
        DateTimeOffset nu,
        CancellationToken cancellationToken) => ValueTask.FromResult(wereld.Wijzig(staat =>
        {
            if (Weigering(staat, opdracht.NetwerkId) is { } weigering)
            {
                return weigering;
            }

            if (staat.Netwerkverzoeken.Any(v => v.NetwerkId == opdracht.NetwerkId))
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlAangevraagd));
            }

            var verzoek = Verzoek(staat, opdracht.NetwerkId, nu);
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanNetwerkverzoek, verzoek.Id), verzoek.Id);
        }));

    /// <summary>Een verzoek voor het eerste netwerk dat nog niet is aangewezen, als dat er nog niet is.</summary>
    internal static void VraagAan(Wereldstaat staat, DateTimeOffset nu)
    {
        if (Voorbeeldinstelling.Netwerken.FirstOrDefault(n => !staat.Aanwijzingen.ContainsKey(n.Id)) is { } netwerk
            && staat.Netwerkverzoeken.All(v => v.NetwerkId != netwerk.Id))
        {
            Verzoek(staat, netwerk.Id, nu);
        }
    }

    private static Netwerkverzoek Verzoek(Wereldstaat staat, string netwerkId, DateTimeOffset nu)
    {
        var dag = Demotijd.Dag(nu);
        var verzoek = new Netwerkverzoek(staat.NieuwVerzoekId(dag), netwerkId, dag);
        staat.Netwerkverzoeken.Add(verzoek);
        return verzoek;
    }

    private static OpdrachtResultaat? Weigering(Wereldstaat staat, string netwerkId)
    {
        if (Voorbeeldinstelling.TeKleineNetwerken.Any(n => n.Id == netwerkId))
        {
            return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelNetwerkTeKlein));
        }

        if (Voorbeeldinstelling.Netwerken.All(n => n.Id != netwerkId))
        {
            return OpdrachtResultaat.NietGevonden;
        }

        return staat.Aanwijzingen.ContainsKey(netwerkId)
            ? OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAlAangewezen))
            : null;
    }

    private static NetwerkRegelDto Regel(Examenstand stand, Netwerk netwerk, NetwerkStatus status)
    {
        var bruikbaar = status != NetwerkStatus.TeKlein;
        var proef = bruikbaar ? stand.LaatsteNetwerkproef(netwerk) : null;
        var voorwaardelijk = bruikbaar
            && !(netwerk.Aangewezen && netwerk.QuotumTekortVcpu == 0 && stand.NetwerkBewezen(netwerk));
        return new(
            netwerk.Id,
            netwerk.Naam,
            netwerk.Regio,
            netwerk.Subnet,
            netwerk.VrijeAdressen,
            proef,
            status,
            netwerk.Plekken,
            voorwaardelijk,
            netwerk.BeperktDoor,
            netwerk.QuotumTekortVcpu,
            stand.Beeld.Netwerkverzoeken.LastOrDefault(v => v.NetwerkId == netwerk.Id)?.Id);
    }

    /// <summary>De dag vanaf vandaag met de meeste plekken; bij gelijke stand de eerste.</summary>
    private static DateOnly DrukkeDag(Examenstand stand, bool gpu) => stand.Gepubliceerd
        .Where(e => Examenstand.Gpu(e) == gpu && e.Dag >= stand.Vandaag)
        .GroupBy(e => e.Dag)
        .OrderByDescending(g => g.Sum(e => e.Plekken))
        .ThenBy(g => g.Key)
        .Select(g => g.Key)
        .FirstOrDefault(stand.Vandaag);

    private static QuotumStatus Status(int vrij, bool gpu) => vrij switch
    {
        < 0 => QuotumStatus.TeWeinig,
        0 => QuotumStatus.Bindend,
        _ => gpu ? QuotumStatus.Buffer : QuotumStatus.Genoeg,
    };

    private static QuotumAanvraagDto? Aanvraag(Examenstand stand)
    {
        if (stand.Netwerken.FirstOrDefault(n => n.QuotumTekortVcpu > 0) is not { } netwerk)
        {
            return null;
        }

        var examen = stand.Gepubliceerd.FirstOrDefault(e => e.Id == VoorbeeldExamen && e.Dag >= stand.Vandaag);
        double? effect = examen is null
            ? null
            : (stand.Kans(examen, aanbod: Examenstand.GewoonAanbod + netwerk.Plekken) - stand.Kans(examen)) * 100;
        return new(netwerk.Naam, netwerk.Regio, GewoneFamilie, netwerk.QuotumTekortVcpu, examen?.Naam, effect);
    }

    private Examenstand Stand(DateTimeOffset nu) => new(wereld.Lees(), nu.ToOffset(Demotijd.Offset));
}
