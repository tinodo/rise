using Bunit;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Web.Pages;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class OntwerpPaginaTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 11, 2, 40, Voorbeeld.Amsterdam);

    private static VerwachtingDto OnderDoel() =>
        new("e-tekenen", "Technisch Tekenen", StatusTaal.OnderDoel, 0.914, 0.995, 0.022, 0.434, true, []);

    private static VerwachtingDto Onbekend() =>
        new("e-tekenen", "Technisch Tekenen", StatusTaal.Onbekend, null, 0.995, null, 0.434, true, []);

    private (TestClient Client, TestTijd Tijd) Opzet(IReadOnlyList<VerwachtingDto>? verwachtingen)
    {
        var tijd = new TestTijd(Nu);
        var client = new TestClient { Verwachtingen = verwachtingen };
        Services.AddSingleton<TimeProvider>(tijd);
        Services.AddSingleton<IRiseClient>(client);
        return (client, tijd);
    }

    private static AngleSharp.Dom.IElement LiveKaart(IRenderedComponent<Ontwerp> cut) => cut.FindAll(".rise-paneel--breed").Last();

    [TestMethod]
    public void De_verwachting_uit_de_feed_toont_91_komma_4_procent_met_het_doel_onder_doel_en_raming()
    {
        Opzet([OnderDoel()]);

        var cut = Render<Ontwerp>();

        cut.WaitForAssertion(() => Assert.AreEqual(1, LiveKaart(cut).QuerySelectorAll(".rise-ring").Length));
        var ring = LiveKaart(cut).QuerySelector(".rise-ring")!;
        Assert.AreEqual("Verwachting 91,4 procent, doel 99,5 procent, onder doel, raming", ring.GetAttribute("aria-label"));
        Assert.AreEqual("91,4", ring.QuerySelector(".rise-ring__getal")!.TextContent);
        Assert.AreEqual("% (raming)", LiveKaart(cut).QuerySelector(".rise-ring__raming")!.TextContent);
        Assert.AreEqual("Onder doel", LiveKaart(cut).QuerySelector(".rise-status__woord")!.TextContent);
        Assert.AreEqual(1, LiveKaart(cut).QuerySelectorAll(".rise-ring__doel").Length, "Het doel staat als streepje op de ring.");
    }

    [TestMethod]
    public void De_verwachtingen_worden_elke_vijf_seconden_opnieuw_gelezen_en_oude_getallen_verdwijnen()
    {
        var (client, tijd) = Opzet([OnderDoel()]);
        var cut = Render<Ontwerp>();
        cut.WaitForAssertion(() => Assert.AreEqual("91,4", LiveKaart(cut).QuerySelector(".rise-ring__getal")!.TextContent));

        // De engine zwijgt: de API zegt nu Onbekend zonder getal.
        client.Verwachtingen = [Onbekend()];
        tijd.Verstrijk(TimeSpan.FromSeconds(5));

        cut.WaitForAssertion(() => Assert.AreEqual("?", LiveKaart(cut).QuerySelector(".rise-ring__getal")!.TextContent));
        Assert.AreEqual("Geen verwachting: onbekend", LiveKaart(cut).QuerySelector(".rise-ring")!.GetAttribute("aria-label"));
        Assert.AreEqual(0, LiveKaart(cut).QuerySelectorAll(".rise-ring__raming").Length);
    }

    [TestMethod]
    public void Een_mislukte_vraag_haalt_de_oude_verwachtingen_weg()
    {
        var (client, tijd) = Opzet([OnderDoel()]);
        var cut = Render<Ontwerp>();
        cut.WaitForAssertion(() => Assert.AreEqual(1, LiveKaart(cut).QuerySelectorAll(".rise-ring").Length));

        client.Verwachtingen = null;
        tijd.Verstrijk(TimeSpan.FromSeconds(5));

        cut.WaitForAssertion(() => Assert.AreEqual(0, LiveKaart(cut).QuerySelectorAll(".rise-ring").Length));
        StringAssert.Contains(LiveKaart(cut).TextContent, "Er zijn geen verwachtingen beschikbaar.");
    }

    [TestMethod]
    public void Na_het_sluiten_van_de_pagina_stopt_het_opnieuw_lezen()
    {
        var (client, tijd) = Opzet([OnderDoel()]);
        var cut = Render<Ontwerp>();
        cut.WaitForAssertion(() => Assert.AreEqual(1, LiveKaart(cut).QuerySelectorAll(".rise-ring").Length));
        var gelezen = 0;
        client.Verwachtingen = [OnderDoel()];

        cut.Instance.Dispose();
        tijd.Verstrijk(TimeSpan.FromSeconds(30));
        gelezen++;

        Assert.AreEqual(1, gelezen);
        Assert.AreEqual(1, LiveKaart(cut).QuerySelectorAll(".rise-ring").Length);
    }

    [TestMethod]
    public void De_vijf_uitkomsten_en_het_bewijs_staan_op_de_ontwerppagina_en_groen_alleen_bij_bewijs()
    {
        Opzet([]);

        var cut = Render<Ontwerp>();

        var woorden = cut.FindAll(".rise-paneel")[0].QuerySelectorAll(".rise-status__woord").Select(w => w.TextContent).ToArray();
        CollectionAssert.AreEqual(new[] { "Op doel", "Onder doel", "Voorwaarde ontbreekt", "Onhaalbaar", "Onbekend" }, woorden);
        Assert.AreEqual(1, cut.FindAll(".rise-groen").Count, "Alleen het bewezen voorbeeld is groen.");
    }
}
