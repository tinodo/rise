using System.Text.RegularExpressions;
using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Design;
using Rise.App.Web.Pages;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class EngelsePaginaTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 11, 2, 40, Voorbeeld.Amsterdam);

    private TestTijd Opzet(Func<TestTijd, AgendaVraag, AgendaResultaat> antwoord)
    {
        var tijd = new TestTijd(Nu);
        Services.AddSingleton<TimeProvider>(tijd);
        Services.AddSingleton<IRiseClient>(new TestClient { Antwoord = vraag => antwoord(tijd, vraag) });
        return tijd;
    }

    private static string Tekst(IRenderedComponent<Agenda> cut) =>
        Regex.Replace(System.Net.WebUtility.HtmlDecode(Regex.Replace(cut.Markup, "<[^>]+>", " ")), @"\s+", " ").Trim();

    [TestMethod]
    public void De_agenda_in_het_engels_heeft_engelse_woorden_datums_en_een_24_uurs_klok()
    {
        Keuze.Huidig = Taal.En;
        Opzet((t, _) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-20)));

        var cut = Render<Agenda>();

        Assert.AreEqual("Schedule · Thursday 14 January", cut.Find("h1").TextContent.Trim());
        var tekst = Tekst(cut);
        foreach (var verwacht in new[]
        {
            "Demand, 09:00 to 12:00",
            "Supply on proven networks",
            "Available now",
            "Conditional",
            "demand is greater than supply",
            "Statistiek 1 630, Wiskunde B 252",
            "West 380 + Noord 340",
            "Estimated 98 available if Zweden is designated and proven and the quota is raised by at least 120 vCPU",
            "Addresses and quota in Network West. West supplies 380 of the 720; Noord 340.",
            "Per exam profile, Thu 14 Jan 09:00 to 12:00",
            "Without GPU combined 882",
            "updated 11:02:20 (± 1 min old)",
            "Conditional supply never counts towards \"available now\"",
        })
        {
            StringAssert.Contains(tekst, verwacht);
        }

        CollectionAssert.AreEqual(new[] { "Without GPU", "With GPU", "All" }, cut.FindAll(".rise-segment fluent-button").Select(k => k.TextContent.Trim()).ToArray());
    }

    [TestMethod]
    public void Engelse_getallen_hebben_een_komma_als_duizendteken_en_nederlandse_een_punt()
    {
        Opzet((t, _) => new AgendaResultaat(AgendaUitkomst.Ok, new AgendaAntwoordDto(true, null, Voorbeeld.Agenda(t.GetUtcNow().AddSeconds(-10)) with { Vraag = 1234 }), null));

        Keuze.Huidig = Taal.En;
        Assert.AreEqual("1,234", Render<Agenda>().Find("[data-kpi=vraag]").TextContent.Trim());

        Keuze.Huidig = Taal.Nl;
        Assert.AreEqual("1.234", Render<Agenda>().Find("[data-kpi=vraag]").TextContent.Trim());
    }

    [TestMethod]
    [DataRow(AgendaUitkomst.NietIngelogd, "Sign-in required", "Sign in with your account from your own organisation.")]
    [DataRow(AgendaUitkomst.GeenToegang, "No access", "You have no role for this. Ask Security and privacy.")]
    public void De_weigeringen_in_het_engels_hebben_een_engelse_kop_en_zin_en_fluent_spreekt_ook_engels(AgendaUitkomst uitkomst, string kop, string zin)
    {
        Keuze.Huidig = Taal.En;
        Opzet((_, _) => Voorbeeld.Weiger(uitkomst));

        var cut = Render<Agenda>();

        var tekst = Tekst(cut);
        StringAssert.Contains(tekst, kop);
        StringAssert.Contains(tekst, zin);
        Assert.AreEqual("Hide this message", cut.Find("fluent-message-bar [slot=dismiss]").GetAttribute("aria-label"));
        Assert.AreEqual(0, cut.FindAll("[data-kpi]").Count);
    }

    [TestMethod]
    public void In_het_nederlands_is_het_sluitlabel_van_een_melding_nederlands()
    {
        Opzet((_, _) => Voorbeeld.Weiger(AgendaUitkomst.GeenToegang));

        var cut = Render<Agenda>();

        Assert.AreEqual("Dit bericht verbergen", cut.Find("fluent-message-bar [slot=dismiss]").GetAttribute("aria-label"));
    }

    [TestMethod]
    public void Een_onbekende_schemaversie_in_het_engels_noemt_de_versie_en_geen_getal()
    {
        Keuze.Huidig = Taal.En;
        Opzet((_, _) => new AgendaResultaat(AgendaUitkomst.Ok, new AgendaAntwoordDto(false, OnbekendReden.SchemaversieOnbekend, null, 2), null));

        var tekst = Tekst(Render<Agenda>());

        StringAssert.Contains(tekst, "Unknown");
        StringAssert.Contains(tekst, "The schema version of the engine (2) is not known. There is no number: better nothing than a wrong number.");
    }

    [TestMethod]
    public void Verouderde_gegevens_in_het_engels_zeggen_het_in_het_engels_en_tonen_geen_getal()
    {
        Keuze.Huidig = Taal.En;
        var bron = Nu.AddSeconds(-20);
        var tijd = Opzet((_, _) => Voorbeeld.Ok(bron));
        var cut = Render<Agenda>();

        tijd.Verstrijk(TimeSpan.FromSeconds(100));

        cut.WaitForAssertion(() => Assert.AreEqual("?", cut.Find("[data-kpi=vraag]").TextContent.Trim()));
        var tekst = Tekst(cut);
        StringAssert.Contains(tekst, "Unknown: no fresh data. Last value from 11:02:20.");
        StringAssert.Contains(tekst, "No fresh data from the engine. The numbers have been removed; the last value is from 11:02:20.");
        StringAssert.Contains(tekst, "no fresh data");
    }

    [TestMethod]
    public void De_ontwerppagina_in_het_engels_heeft_engelse_uitkomsten_ring_en_bewijs()
    {
        Keuze.Huidig = Taal.En;
        var tijd = new TestTijd(Nu);
        Services.AddSingleton<TimeProvider>(tijd);
        Services.AddSingleton<IRiseClient>(new TestClient
        {
            Verwachtingen = [new("e-tekenen", "Technisch Tekenen", StatusTaal.OnderDoel, 0.914, 0.995, 0.022, 0.434, true, [])],
        });

        var cut = Render<Ontwerp>();

        cut.WaitForAssertion(() => Assert.AreEqual(1, cut.FindAll(".rise-paneel--breed").Last().QuerySelectorAll(".rise-ring").Length));
        var woorden = cut.FindAll(".rise-paneel")[0].QuerySelectorAll(".rise-status__woord").Select(w => w.TextContent).ToArray();
        CollectionAssert.AreEqual(new[] { "On target", "Below target", "Missing prerequisite", "Not feasible", "Unknown" }, woorden);
        var live = cut.FindAll(".rise-paneel--breed").Last();
        Assert.AreEqual("Forecast 91.4 percent, target 99.5 percent, below target, estimate", live.QuerySelector(".rise-ring")!.GetAttribute("aria-label"));
        Assert.AreEqual("91.4", live.QuerySelector(".rise-ring__getal")!.TextContent);
        Assert.AreEqual("% (estimate)", live.QuerySelector(".rise-ring__raming")!.TextContent);
        var markup = System.Net.WebUtility.HtmlDecode(Regex.Replace(cut.Markup, "<[^>]+>", " "));
        foreach (var verwacht in new[] { "Proven ready 08:58", "Test per network", "Desktops ready", "Ready for access", "Valid", "Proof out of date", "Missing", "Not yet proven ready" })
        {
            StringAssert.Contains(markup, verwacht);
        }
    }
}
