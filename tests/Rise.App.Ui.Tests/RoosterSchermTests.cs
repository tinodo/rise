using AngleSharp.Dom;
using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Web.Pages;
using Rise.App.Web.Pages.Rooster;

namespace Rise.App.Ui.Tests;

/// <summary>De roosterschermen met de echte API en de voorbeeldwereld: wat je klikt, gebeurt ook echt.</summary>
[TestClass]
public sealed class RoosterSchermTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 10, 20, 0, Voorbeeld.Amsterdam);

    private void Als(params string[] rollen) => this.VoegDemoToe(new TestTijd(Nu), rollen);

    private IRenderedComponent<TPagina> Toon<TPagina>(Action<ComponentParameterCollectionBuilder<TPagina>>? parameters = null)
        where TPagina : IComponent
    {
        var cut = Render(parameters);
        cut.WaitForState(() => cut.FindAll(".rise-laden").Count == 0);
        return cut;
    }

    private static IElement Knop<TPagina>(IRenderedComponent<TPagina> cut, string tekst)
        where TPagina : IComponent =>
        cut.FindAll("fluent-button").First(b => b.TextContent.Trim() == tekst);

    private static string Melding<TPagina>(IRenderedComponent<TPagina> cut)
        where TPagina : IComponent =>
        cut.Find(".rise-melding[role=status]").TextContent;

    [TestMethod]
    public void Het_overzicht_laat_zien_wat_een_besluit_vraagt()
    {
        Als(Rollen.Toetscoordinator);

        var cut = Toon<RoosterOverzicht>();

        Assert.IsTrue(cut.FindAll(".rise-actie").Count > 0, "Geen acties op het overzicht.");
        Assert.IsTrue(cut.Markup.Contains("Wiskunde B", StringComparison.Ordinal));
        Assert.IsTrue(cut.FindAll("fluent-anchor-button").Any(b => b.TextContent.Trim() == "Nieuw examen"));
    }

    [TestMethod]
    public void Een_examen_annuleren_vraagt_eerst_een_bevestiging()
    {
        Als(Rollen.Toetscoordinator);
        var cut = Toon<ExamenPagina>(p => p.Add(x => x.Id, "e-biologie"));

        Knop(cut, "Examen annuleren").Click();
        Assert.IsTrue(cut.Markup.Contains("Dit examen annuleren?", StringComparison.Ordinal), "Geen vraag om bevestiging.");
        Knop(cut, "Ja, examen annuleren").Click();

        cut.WaitForState(() => cut.FindAll(".rise-melding[role=status]").Count > 0);
        Assert.IsTrue(cut.FindAll("fluent-button").All(b => b.TextContent.Trim() != "Examen annuleren"), "Een geannuleerd examen kun je niet nog eens annuleren.");
        Assert.IsTrue(cut.Find(".rise-paginakop .rise-badge").TextContent.Contains("Geannuleerd", StringComparison.Ordinal));
    }

    [TestMethod]
    public void Zonder_de_juiste_rol_is_er_niets_te_veranderen()
    {
        Als(Rollen.Examinator);

        var overzicht = Toon<RoosterOverzicht>();
        var examen = Toon<ExamenPagina>(p => p.Add(x => x.Id, "e-wiskunde-b"));
        var import = Toon<ImporterenPagina>();

        Assert.IsTrue(overzicht.FindAll("fluent-anchor-button").All(b => b.TextContent.Trim() != "Nieuw examen"));
        Assert.IsTrue(examen.FindAll("fluent-button").All(b => b.TextContent.Trim() != "Examen annuleren"));
        Assert.AreEqual(0, import.FindAll("textarea").Count);
    }

    [TestMethod]
    [DataRow(Rollen.Toetscoordinator, "/rooster")]
    [DataRow(Rollen.Netwerkteam, "/capaciteit")]
    public void De_startpagina_stuurt_je_naar_de_eerste_app_die_jij_mag_openen(string rol, string pad)
    {
        Als(rol);

        var cut = Render<Start>();

        var navigatie = Services.GetRequiredService<NavigationManager>();
        cut.WaitForState(() => navigatie.Uri.EndsWith(pad, StringComparison.Ordinal));
    }

    [TestMethod]
    public void Een_geplakt_rooster_controleer_je_eerst_en_importeer_je_daarna()
    {
        Als(Rollen.Toetscoordinator);
        var cut = Toon<ImporterenPagina>();

        Knop(cut, "Voorbeeld uit Excel").Click();
        Knop(cut, "Controleren").Click();
        cut.WaitForState(() => cut.FindAll("table.rise-tabel tbody tr").Count > 0);
        var regels = cut.FindAll("table.rise-tabel tbody tr").Count;
        Assert.AreEqual(0, cut.FindAll("tr[data-fout]").Count, "Het voorbeeld hoort foutloos te zijn.");

        cut.FindAll("fluent-button").First(b => b.TextContent.Trim().StartsWith("Importeer", StringComparison.Ordinal)).Click();

        cut.WaitForState(() => cut.FindAll(".rise-melding[role=status]").Count > 0);
        Assert.IsTrue(Melding(cut).Contains(regels.ToString(System.Globalization.CultureInfo.InvariantCulture), StringComparison.Ordinal), Melding(cut));
        Assert.AreEqual(string.Empty, cut.Find("textarea").GetAttribute("value") ?? string.Empty);
    }
}
