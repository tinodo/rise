using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Web.Pages.Atelier;

namespace Rise.App.Ui.Tests;

/// <summary>De schermen van het Atelier met de echte API en de voorbeeldwereld.</summary>
[TestClass]
public sealed class AtelierSchermTests : UiTestBasis
{
    private const string Examinator = "Jan de Vries";

    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 10, 20, 0, Voorbeeld.Amsterdam);

    private void Als(params string[] rollen) => this.VoegDemoToe(new TestTijd(Nu), rollen);

    [TestMethod]
    public void De_licentie_vragen_en_daarna_opgeven_haalt_de_voorwaarde_weg()
    {
        Als(Rollen.ApplicatieBeheerder);
        var cut = Toon<Profielen>();

        Knop(cut, Teksten["Atelier_Vraag", Examinator]).Click();
        cut.WaitForState(() => cut.FindAll("p[role=status]").Any(p => p.TextContent == Teksten["Atelier_Gevraagd", Examinator]));
        cut.Find(".rise-paneel--aandacht input[type=number]").Input("630");
        Knop(cut, Teksten["Atelier_Vastleggen"]).Click();

        cut.WaitForState(() => cut.FindAll(".rise-paneel--aandacht").Count == 0);
        Assert.AreEqual(0, cut.FindAll(".rise-profielen .rise-badge--aandacht").Count);
    }

    [TestMethod]
    public void Een_nieuw_profiel_vraagt_een_naam_en_een_app_en_staat_daarna_in_de_lijst()
    {
        Als(Rollen.ApplicatieBeheerder);
        var cut = Toon<Profielen>();

        Knop(cut, Teksten["Atelier_NieuwProfiel"]).Click();
        cut.Find("input[type=text]").Input("Statistiek met R");
        Assert.IsTrue(Knop(cut, Teksten["Atelier_ProfielMaken"]).HasAttribute("disabled"));
        cut.Find("fieldset input[type=checkbox]").Change(true);
        Knop(cut, Teksten["Atelier_ProfielMaken"]).Click();

        cut.WaitForState(() => cut.FindAll(".rise-profielen a").Any(a => a.TextContent.Contains("Statistiek met R", StringComparison.Ordinal)));
    }

    [TestMethod]
    public void Security_keurt_het_profiel_maar_kan_niets_vragen_of_opgeven()
    {
        Als(Rollen.SecurityPrivacy);
        var cut = Toon<Profielen>();
        var knoppen = cut.FindAll("fluent-button").Select(b => b.TextContent.Trim()).ToList();

        Assert.IsFalse(knoppen.Contains(Teksten["Atelier_NieuwProfiel"]));
        Assert.IsFalse(knoppen.Contains(Teksten["Atelier_Vraag", Examinator]));
        Assert.AreEqual(0, cut.FindAll("input[type=number]").Count);
        Assert.IsTrue(knoppen.Contains(Teksten["Akkoord_Keur"]));
    }

    [TestMethod]
    public void Afwijzen_vraagt_een_reden_en_toont_die_bij_de_goedkeuring()
    {
        Als(Rollen.Examinator);
        var cut = Toon<Profielen>();

        Knop(cut, Teksten["Akkoord_Wijs"]).Click();
        Assert.IsTrue(Knop(cut, Teksten["Akkoord_AfwijzenBevestig"]).HasAttribute("disabled"));
        cut.Find("textarea").Input("RStudio ontbreekt");
        Knop(cut, Teksten["Akkoord_AfwijzenBevestig"]).Click();

        cut.WaitForState(() => cut.FindAll("[data-stand=Afgewezen]").Count == 1);
        StringAssert.Contains(cut.Markup, Teksten["Akkoord_Opmerking", "RStudio ontbreekt"]);
    }

    [TestMethod]
    public void Een_ingetrokken_versie_maakt_plaats_voor_een_nieuwe_aanvraag()
    {
        Als(Rollen.ApplicatieBeheerder);
        var cut = Toon<Versies>();

        cut.Find($"fluent-button[aria-label='{Teksten["Atelier_IntrekkenLabel", "2027.01.1"]}']").Click();
        cut.Find("textarea").Input("toetsprogramma start niet");
        Knop(cut, Teksten["Atelier_IntrekkenBevestig"]).Click();
        cut.WaitForState(() => cut.FindAll("textarea").Count == 0);
        Knop(cut, Teksten["Atelier_NieuweVersie"]).Click();
        cut.Find("textarea").Input("toetsprogramma repareren");
        Knop(cut, Teksten["Atelier_Aanvragen"]).Click();

        cut.WaitForState(() => cut.FindAll("h2").Any(h => h.TextContent.StartsWith("2027.01.2", StringComparison.Ordinal)));
        StringAssert.Contains(cut.Markup, Teksten["Atelier_Reden", "toetsprogramma start niet"]);
    }

    [TestMethod]
    public void Een_profiel_omzetten_past_de_versie_in_de_lijst_aan()
    {
        Als(Rollen.Platformbeheerder);
        var cut = Toon<Versies>();
        var label = Teksten["Atelier_ZetOmLabel", "Natuurkunde met Python"];
        Assert.IsTrue(cut.Find($"fluent-button[aria-label='{label}']").HasAttribute("disabled"));

        cut.FindAll("li.rise-actie")
            .Single(li => li.QuerySelector(".rise-actie__naam")?.TextContent == "Natuurkunde met Python")
            .QuerySelector("select")!.Change("2026.11.2");
        cut.Find($"fluent-button[aria-label='{label}']").Click();

        cut.WaitForState(() => Profielregel(cut, "Natuurkunde met Python").Contains(Teksten["Atelier_OpVersie", "2026.11.2"], StringComparison.Ordinal));
    }

    [TestMethod]
    public void Een_nieuwe_app_met_licentieserver_heeft_een_geldige_poort_nodig()
    {
        Als(Rollen.ApplicatieBeheerder);
        var cut = Toon<Apps>();

        cut.Find("input[type=text]").Input("Stata");
        cut.Find(".rise-keuzes input[type=checkbox]").Change(true);
        cut.Find("input[type=number][max='65535']").Input("70000");
        Assert.IsTrue(Knop(cut, Teksten["Atelier_AanvragenVoorTesten"]).HasAttribute("disabled"));
        cut.Find("input[type=number][max='65535']").Input("27001");
        Knop(cut, Teksten["Atelier_AanvragenVoorTesten"]).Click();

        cut.WaitForState(() => cut.FindAll("tbody th").Any(th => th.TextContent == "Stata"));
        var regel = cut.FindAll("tbody tr").Single(r => r.QuerySelector("th")!.TextContent == "Stata").TextContent;
        StringAssert.Contains(regel, Teksten["Atelier_LicentieserverPoort", 27001]);
        StringAssert.Contains(regel, Teksten.Woord(AppStatus.Aangevraagd));
    }

    [TestMethod]
    public void De_proefzitting_is_pas_goed_te_keuren_als_alles_is_afgevinkt()
    {
        Als(Rollen.Examinator);
        Services.GetRequiredService<NavigationManager>().NavigateTo("atelier/proefzitting?profiel=natuurkunde");
        var cut = Toon<Proefzitting>();
        Assert.IsTrue(cut.Find("fieldset").HasAttribute("disabled"));

        Knop(cut, Teksten["Atelier_Proef_Starten"]).Click();
        cut.WaitForState(() => !cut.Find("fieldset").HasAttribute("disabled"));
        Assert.IsTrue(Knop(cut, Teksten["Akkoord_Keur"]).HasAttribute("disabled"));
        var aantal = cut.FindAll("fieldset input[type=checkbox]").Count;
        for (var i = 0; i < aantal; i++)
        {
            cut.FindAll("fieldset input[type=checkbox]")[i].Change(true);
        }

        cut.WaitForState(() => !Knop(cut, Teksten["Akkoord_Keur"]).HasAttribute("disabled"));
        Knop(cut, Teksten["Akkoord_Keur"]).Click();

        cut.WaitForState(() => cut.FindAll("[data-stand=Akkoord]").Count > 0);
    }

    [TestMethod]
    public void Aanvragen_scheidt_wat_je_zelf_kunt_keuren_van_wat_bij_anderen_ligt()
    {
        Als(Rollen.Examinator);

        var cut = Toon<Aanvragen>();

        var jij = Kaart(cut, Teksten["Atelier_Open_Jij"]);
        var anderen = Kaart(cut, Teksten["Atelier_Open_Anderen"]);
        StringAssert.Contains(jij, Teksten.Woord(GoedkeurRol.Examinator));
        Assert.IsFalse(jij.Contains(Teksten.Woord(GoedkeurRol.Security), StringComparison.Ordinal));
        StringAssert.Contains(anderen, Teksten.Woord(GoedkeurRol.Security));
        StringAssert.Contains(Kaart(cut, Teksten["Atelier_Open_Voorwaarden"]), "SPSS");
        StringAssert.Contains(Kaart(cut, Teksten["Atelier_Open_Versie"]), "2027.01.1");
    }

    private static string Profielregel(IRenderedComponent<Versies> cut, string profiel) =>
        cut.FindAll("li.rise-actie").Single(li => li.QuerySelector(".rise-actie__naam")?.TextContent == profiel).TextContent;

    private static string Kaart(IRenderedComponent<Aanvragen> cut, string kop) =>
        cut.FindAll("h2").Single(h => h.TextContent == kop).ParentElement!.TextContent;
}
