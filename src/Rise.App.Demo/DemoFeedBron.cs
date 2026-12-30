using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>De voorbeeldwereld als feed van de engine, zodat de agenda dezelfde examens toont als het rooster.</summary>
public sealed class DemoFeedBron(DemoWereld wereld, IPlanningsklok klok, TimeProvider tijd) : IEngineFeedBron
{
    private const int EersteUur = 7;
    private const int AantalUren = 12;

    public ValueTask<EngineFeed?> LeesAsync(CancellationToken cancellationToken)
    {
        var stand = new Examenstand(wereld.Lees(), klok.Nu(null).ToOffset(Demotijd.Offset));
        return ValueTask.FromResult<EngineFeed?>(new(
            1,
            tijd.GetUtcNow().ToOffset(Demotijd.Offset),
            [.. Voorbeeldinstelling.Profielen.Select(p => new FeedProfile(p.Id, p.Naam, p.Gpu))],
            [.. stand.Gepubliceerd.Select(e => stand.AlsFeedExam(e))],
            [
                .. Voorbeeldinstelling.Netwerken.Select(n => new FeedNetwork(
                    n.Id,
                    n.Naam,
                    n.Aangewezen,
                    stand.NetwerkBewezen(n),
                    n.BeperktDoor,
                    n.QuotumTekortVcpu,
                    [.. Enumerable.Range(EersteUur, AantalUren).Select(uur => new FeedUurAanbod(uur, n.Plekken))])),
            ],
            [
                .. Voorbeeldinstelling.Profielen.Where(p => p.Gpu).Select(p => new FeedGpuPool(
                    p.Id,
                    Capaciteitsmodel.GpuPool,
                    Gepland(stand, p.Id),
                    Capaciteitsmodel.GpuBuffer)),
            ]));
    }

    /// <summary>De drukste dag van het profiel.</summary>
    private static int Gepland(Examenstand stand, string profielId) => stand.Gepubliceerd
        .Where(e => e.ProfielId == profielId)
        .GroupBy(e => e.Dag)
        .Select(g => g.Sum(e => e.Plekken))
        .DefaultIfEmpty()
        .Max();
}
