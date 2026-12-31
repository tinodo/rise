using System.Globalization;
using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Web.Pages.Regie;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

/// <summary>De schermen van de Regiekamer met de echte API en de voorbeeldwereld, op een moment met een lopend examen.</summary>
[TestClass]
public sealed class RegieSchermTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 10, 20, 0, Voorbeeld.Amsterdam);
    private static readonly DateTimeOffset Tekortmoment = new(2027, 1, 12, 8, 41, 0, Voorbeeld.Amsterdam);
    private static readonly DateTimeOffset Incidentmoment = new(2027, 1, 14, 9, 21, 0, Voorbeeld.Amsterdam);

    private void Als(DateTimeOffset moment, string rol)
    {
        this.VoegDemoToe(new TestTijd(Nu), rol);
        Services.GetRequiredService<Tijdkeuze>().Kies(moment);
    }

    [TestMethod]
    public void Een_uitzondering_wordt_vanaf_het_overzicht_met_een_reden_vervangen()
    {
        Als(Incidentmoment, Rollen.Examenregisseur);
        var cut = Toon<RegieNu>();
        var knop = cut.Find(".rise-actie__knop fluent-button[aria-label]");
        var naam = knop.GetAttribute("aria-label")!;

        knop.Click();
        Assert.IsTrue(Knop(cut, naam).HasAttribute("disabled"), "Zonder reden gaat er niets de deur uit.");
        cut.Find(".rise-bevestiging select").Change(nameof(RedenCode.Anders));
        Assert.IsTrue(Knop(cut, naam).HasAttribute("disabled"), "Anders vraagt om een subcode.");
        cut.FindAll(".rise-bevestiging select")[1].Change(nameof(SubRedenCode.Plaatswissel));
        Knop(cut, naam).Click();

        cut.WaitForState(() => cut.FindAll(".rise-melding[role=status]").Count > 0);
        Assert.IsTrue(cut.FindAll("fluent-button").All(b => b.GetAttribute("aria-label") != naam), "De plek wordt al vervangen.");
    }

    [TestMethod]
    [DataRow(Rollen.Servicedesk, "regie/zoeken")]
    [DataRow(Rollen.Surveillant, "regie/groep")]
    public void Wie_het_overzicht_niet_mag_zien_komt_op_zijn_eigen_scherm_uit(string rol, string pad)
    {
        Als(Incidentmoment, rol);
        var navigatie = Services.GetRequiredService<NavigationManager>();

        var cut = Render<RegieNu>();

        cut.WaitForAssertion(() => Assert.AreEqual(pad, navigatie.ToBaseRelativePath(navigatie.Uri)));
    }

    [TestMethod]
    public void Een_besluit_wordt_een_keer_genomen_en_daarna_gaat_het_zaalbericht_de_deur_uit()
    {
        Als(Tekortmoment, Rollen.Examenregisseur);
        var cut = Toon<Besluitkaart>();

        Knop(cut, Teksten["Besluit_Kies", Teksten.Woord(BesluitOptie.ReserveInzetten)]).Click();
        cut.WaitForState(() => Knoppen(cut).Contains(Teksten["Besluit_StuurZaal"]));

        foreach (var optie in Enum.GetValues<BesluitOptie>())
        {
            CollectionAssert.DoesNotContain(Knoppen(cut), Teksten["Besluit_Kies", Teksten.Woord(optie)]);
        }

        Knop(cut, Teksten["Besluit_StuurZaal"]).Click();
        cut.WaitForState(() => !Knoppen(cut).Contains(Teksten["Besluit_StuurZaal"]));
    }

    [TestMethod]
    public void Een_plek_verlengen_kan_pas_met_een_reden_en_verschuift_zijn_einde()
    {
        Als(Incidentmoment, Rollen.Examenregisseur);
        Services.GetRequiredService<NavigationManager>().NavigateTo("regie/zaal?examen=e-wiskunde-b");
        var cut = Toon<Examenzaal>();
        cut.FindAll("button.rise-tab").Single(b => b.TextContent.Trim() == Teksten["Zaal_Weergave_Lijst"]).Click();
        cut.WaitForState(() => cut.FindAll("tbody button.rise-plek").Count > 0);
        var voor = Einde(cut, "A-031");

        cut.FindAll("tbody button.rise-plek").Single(b => b.TextContent.Trim() == "A-031").Click();
        Assert.IsTrue(Knop(cut, Teksten["Zaal_Verleng", 10]).HasAttribute("disabled"));
        cut.Find(".rise-zijpaneel select").Change(nameof(RedenCode.VerzoekVanStudent));
        Knop(cut, Teksten["Zaal_Verleng", 10]).Click();

        cut.WaitForState(() => Einde(cut, "A-031") != voor);
        Assert.AreEqual(TimeOnly.Parse(voor, CultureInfo.InvariantCulture).AddMinutes(10), TimeOnly.Parse(Einde(cut, "A-031"), CultureInfo.InvariantCulture));
    }

    [TestMethod]
    public void Een_gekozen_stoel_is_gemarkeerd_in_de_zaal_en_bij_toezicht()
    {
        Als(Incidentmoment, Rollen.Examenregisseur);

        AssertGemarkeerdNaKlik(Toon<Toezicht>());
        AssertGemarkeerdNaKlik(Toon<Examenzaal>());
    }

    [TestMethod]
    public void De_surveillant_meldt_een_plek_en_ziet_geen_netwerk()
    {
        Als(Incidentmoment, Rollen.Surveillant);
        var cut = Toon<Toezicht>();
        var plek = cut.Find("button.rise-plek");
        var code = plek.TextContent.Trim();

        plek.Click();
        Knop(cut, Teksten["Toezicht_MeldPlek", code]).Click();

        cut.WaitForState(() => cut.FindAll("ul.rise-lijst li").Count > 0);
        var vraag = cut.Find("ul.rise-lijst li").TextContent;
        StringAssert.Contains(vraag, Teksten["Regie_HulpPlek", code]);
        StringAssert.Contains(vraag, Teksten["Toezicht_NogNietGezien"]);
        foreach (var netwerk in new[] { "West", "Noord", "Zweden" })
        {
            Assert.IsFalse(cut.Markup.Contains(netwerk, StringComparison.Ordinal), netwerk);
        }
    }

    [TestMethod]
    public void De_servicedesk_ziet_de_identiteit_pas_na_een_reden_en_dat_staat_in_het_logboek()
    {
        Als(Incidentmoment, Rollen.Servicedesk);
        var cut = Toon<RegieZoeken>();
        cut.Find("input[type=text]").Input("s1234567");
        Assert.IsTrue(Knop(cut, Teksten["Zoeken_Zoek"]).HasAttribute("disabled"));

        cut.Find("select").Change(nameof(RedenCode.StudentMeldtProbleem));
        Knop(cut, Teksten["Zoeken_Zoek"]).Click();
        cut.WaitForState(() => Knoppen(cut).Contains(Teksten["Zoeken_ToonIdentiteit"]));
        Knop(cut, Teksten["Zoeken_ToonIdentiteit"]).Click();
        cut.WaitForState(() => Knoppen(cut).Contains(Teksten["Zoeken_Verberg"]));

        cut.WaitForState(() => cut.FindAll("tbody tr").Count == 2);
        var logboek = cut.Find("tbody").TextContent;
        StringAssert.Contains(logboek, Teksten.Woord(ZoekHandeling.Gezocht));
        StringAssert.Contains(logboek, Teksten.Woord(ZoekHandeling.IdentiteitGetoond));
    }

    [TestMethod]
    public void Op_het_muurbeeld_valt_niets_te_bedienen()
    {
        Als(Incidentmoment, Rollen.Examenregisseur);

        var cut = Toon<Muurbeeld>();

        Assert.AreEqual(0, cut.FindAll("button, input, select").Count);
        Assert.IsTrue(cut.FindAll("fluent-button").All(b => b.Closest(".rise-momenten") is not null));
    }

    [TestMethod]
    public void De_examenmap_van_T60_wordt_per_examen_bevestigd()
    {
        Als(Incidentmoment, Rollen.Examenregisseur);
        var cut = Toon<Examenmap>();
        var open = AantalKnoppen();
        Assert.IsTrue(open > 1);

        Knop(cut, Teksten["Knop_ExamenmapBevestigen"]).Click();

        cut.WaitForState(() => AantalKnoppen() == open - 1);
        Assert.AreEqual(open - 1, cut.FindAll("p").Count(p => p.TextContent.Trim() == Teksten["Map_NietBevestigd"]));

        int AantalKnoppen() => Knoppen(cut).Count(t => t == Teksten["Knop_ExamenmapBevestigen"]);
    }

    [TestMethod]
    public void Voor_T60_staat_er_wanneer_de_examenmap_komt_en_valt_er_niets_te_bevestigen()
    {
        Als(Incidentmoment.AddHours(-2), Rollen.Examenregisseur);
        var cut = Toon<Examenmap>();

        CollectionAssert.DoesNotContain(Knoppen(cut), Teksten["Knop_ExamenmapBevestigen"]);
        StringAssert.Contains(cut.Markup, Teksten["Map_VersieKomt", "08:00"]);
    }

    private static void AssertGemarkeerdNaKlik<TPagina>(IRenderedComponent<TPagina> cut)
        where TPagina : IComponent
    {
        cut.WaitForState(() => cut.FindAll(".rise-plekken button.rise-plek").Count > 1);
        var code = cut.FindAll(".rise-plekken button.rise-plek")[1].TextContent.Trim();

        cut.FindAll(".rise-plekken button.rise-plek")[1].Click();

        CollectionAssert.AreEqual(new[] { code }, cut.FindAll("button.rise-plek[aria-pressed=true]").Select(b => b.TextContent.Trim()).ToArray());
    }

    private static List<string> Knoppen<TPagina>(IRenderedComponent<TPagina> cut)
        where TPagina : IComponent =>
        [.. cut.FindAll("fluent-button").Select(b => b.TextContent.Trim())];

    private static string Einde(IRenderedComponent<Examenzaal> cut, string code) =>
        cut.FindAll("tbody tr").Single(r => r.QuerySelector("th")!.TextContent.Trim() == code)
            .QuerySelectorAll("td").Last().TextContent.Trim();
}
