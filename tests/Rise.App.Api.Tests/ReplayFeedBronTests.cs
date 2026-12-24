using Microsoft.Extensions.Options;
using Rise.App.Host.Dev;

namespace Rise.App.Api.Tests;

[TestClass]
public sealed class ReplayFeedBronTests
{
    private static readonly DateTimeOffset Begin = new(2026, 12, 31, 11, 0, 5, TimeSpan.Zero);

    private static ReplayFeedBron Maak(TestTijd tijd, ReplayOpties opties) => new(Options.Create(opties), tijd);

    private static ReplayOpties Opties(int publiceerSeconden, bool bevroren = false) => new()
    {
        Bestand = Path.Combine(AppContext.BaseDirectory, "Fixtures", "engine-feed-v1.json"),
        PubliceerSeconden = publiceerSeconden,
        Bevroren = bevroren,
    };

    [TestMethod]
    public async Task Het_bronmoment_is_het_laatste_veelvoud_van_het_publicatieritme()
    {
        var tijd = new TestTijd(Begin.AddSeconds(12));
        var bron = Maak(tijd, Opties(30));

        var eerste = await bron.LeesAsync(CancellationToken.None);
        tijd.Verstrijk(TimeSpan.FromSeconds(10));
        var zelfdeBlok = await bron.LeesAsync(CancellationToken.None);
        tijd.Verstrijk(TimeSpan.FromSeconds(10));
        var volgendBlok = await bron.LeesAsync(CancellationToken.None);

        Assert.AreEqual(new DateTimeOffset(2026, 12, 31, 11, 0, 0, TimeSpan.Zero), eerste!.GeneratedAt);
        Assert.AreEqual(eerste.GeneratedAt, zelfdeBlok!.GeneratedAt);
        Assert.AreEqual(new DateTimeOffset(2026, 12, 31, 11, 0, 30, TimeSpan.Zero), volgendBlok!.GeneratedAt);
    }

    [TestMethod]
    public async Task Een_bevroren_engine_publiceert_niets_meer()
    {
        var tijd = new TestTijd(Begin);
        var bron = Maak(tijd, Opties(30, bevroren: true));

        var eerste = await bron.LeesAsync(CancellationToken.None);
        tijd.Verstrijk(TimeSpan.FromMinutes(10));
        var later = await bron.LeesAsync(CancellationToken.None);

        Assert.AreEqual(eerste!.GeneratedAt, later!.GeneratedAt);
        Assert.AreEqual(Begin.AddSeconds(-5), eerste.GeneratedAt.ToUniversalTime());
    }

    [TestMethod]
    public async Task Een_feed_van_een_andere_schemaversie_wordt_niet_als_versie_1_gelezen()
    {
        var opties = new ReplayOpties
        {
            Bestand = Path.Combine(AppContext.BaseDirectory, "Fixtures", "engine-feed-v2.json"),
            PubliceerSeconden = 0,
        };

        var feed = await Maak(new TestTijd(Begin), opties).LeesAsync(CancellationToken.None);

        Assert.AreEqual(2, feed!.SchemaVersion);
        Assert.AreEqual(0, feed.Exams.Count);
        Assert.AreEqual(new DateTimeOffset(2026, 12, 31, 11, 2, 10, TimeSpan.FromHours(1)), feed.GeneratedAt);
    }

    [TestMethod]
    public async Task Zonder_publicatieritme_blijft_het_bronmoment_uit_het_bestand()
    {
        var bron = Maak(new TestTijd(Begin), Opties(0));

        var feed = await bron.LeesAsync(CancellationToken.None);

        Assert.AreEqual(new DateTimeOffset(2026, 12, 31, 11, 2, 10, TimeSpan.FromHours(1)), feed!.GeneratedAt);
    }
}
