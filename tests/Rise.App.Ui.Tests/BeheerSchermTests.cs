using System.Globalization;
using Bunit;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Design;
using Rise.App.Web.Pages.Beheer;
using Rise.App.Web.Pages.Inzicht;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

/// <summary>De beheer- en inzichtschermen met de echte API en de voorbeeldwereld.</summary>
[TestClass]
public sealed class BeheerSchermTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 10, 20, 0, Voorbeeld.Amsterdam);

    private void Als(params string[] rollen) => this.VoegDemoToe(new TestTijd(Nu), rollen);

    [TestMethod]
    public async Task Opgeslagen_woorden_gelden_meteen_en_bij_een_volgend_bezoek()
    {
        Als(Rollen.SecurityPrivacy);
        var cut = Toon<WeergavePagina>();

        cut.FindAll("input[name=groepwoord]")[1].Change(true);
        cut.FindAll("input[name=plekwoord]")[1].Change(true);
        cut.FindAll("input[name=standaardtaal]")[1].Change(true);
        Knop(cut, "Opslaan").Click();
        cut.WaitForState(() => cut.FindAll(".rise-melding[role=status]").Count > 0);

        Assert.AreEqual("Stoel A-001 vervangen", Teksten["Regie_VervangPlek", "A-001"]);
        CollectionAssert.AreEqual(
            new[] { "Groep", "Zaal", "Klas" },
            cut.FindAll("input[name=groepwoord] + span").Select(s => s.TextContent).ToArray(),
            "De keuzes zelf houden de gewone woorden.");

        var woorden = new Woordkeuze();
        var volgendBezoek = new GebruikerInfo(Services.GetRequiredService<IRiseGegevens>(), woorden);
        var ik = await volgendBezoek.LaadAsync();

        Assert.AreEqual(StandaardTaal.En, ik?.Weergave?.Taal);
        Assert.AreEqual(GroepWoord.Zaal, woorden.Groep);
        Assert.AreEqual(PlekWoord.Stoel, woorden.Plek);
    }

    [TestMethod]
    [DataRow(Rollen.Platformbeheerder, false)]
    [DataRow(Rollen.SecurityPrivacy, true)]
    public void Alleen_security_en_privacy_kan_vangrails_en_leesrollen_wijzigen(string rol, bool mag)
    {
        Als(rol);

        var cut = Toon<RollenPagina>();

        Assert.AreEqual(mag, cut.FindAll("#budget").Count == 1);
        Assert.AreEqual(mag, cut.FindAll("fluent-button").Any(b => b.TextContent.Trim() is "Opslaan" or "Intrekken" or "Vastleggen"));
        Assert.AreEqual(!mag, cut.Markup.Contains(Teksten["Rollen_AlleenLezen"], StringComparison.Ordinal));
    }

    [TestMethod]
    public void Het_certificaat_zegt_pas_dat_alles_weg_is_als_Entra_ook_leeg_is()
    {
        Als(Rollen.SecurityPrivacy);
        Services.GetRequiredService<Tijdkeuze>().Kies(new(2027, 1, 16, 10, 0, 0, Voorbeeld.Amsterdam));
        var cut = Toon<Certificaat>(p => p.Add(x => x.Id, "e-wiskunde-b"));

        Assert.AreEqual(Teksten["Certificaat_AzureOpgeruimd", 252], cut.Find("h2").TextContent);

        Knop(cut, Teksten["Certificaat_EntraKnop", 252]).Click();
        Knop(cut, Teksten["Certificaat_EntraJa", 252]).Click();

        cut.WaitForAssertion(() => Assert.AreEqual(Teksten["Certificaat_AllesOpgeruimd"], cut.Find("h2").TextContent));
    }

    [TestMethod]
    [DataRow(Rollen.SecurityPrivacy, true)]
    [DataRow(Rollen.Commissie, false)]
    public void Het_certificaat_toont_de_akkoorden_en_de_commissie_ziet_geen_namen(string rol, bool metNamen)
    {
        Als(rol);
        Services.GetRequiredService<Tijdkeuze>().Kies(new(2027, 1, 16, 10, 0, 0, Voorbeeld.Amsterdam));

        var cut = Toon<Certificaat>(p => p.Add(x => x.Id, "e-wiskunde-b"));

        var regels = cut.FindAll(".rise-akkoord .rise-zacht").Select(e => e.TextContent).ToList();
        Assert.IsTrue(regels.Count > 0);
        Assert.IsTrue(regels.All(r => r.Contains('·') == metNamen));
    }

    [TestMethod]
    [DataRow("2026-12-31T10:20:00+01:00", "Examenrapport december 2026", false)]
    [DataRow("2027-02-01T08:00:00+01:00", "Examenrapport december 2026 tot en met januari 2027", true)]
    public void Het_rapport_noemt_een_maand_niet_twee_keer(string moment, string titel, bool afgerond)
    {
        Als(Rollen.Platformbeheerder);
        Services.GetRequiredService<Tijdkeuze>().Kies(DateTimeOffset.Parse(moment, CultureInfo.InvariantCulture));

        var cut = Toon<Rapport>();

        Assert.AreEqual(titel, cut.Find("h1").TextContent);
        Assert.AreEqual(afgerond, cut.FindAll("table").Count == 1);
        Assert.AreEqual(!afgerond, cut.Markup.Contains(Teksten["Rapport_Leeg"], StringComparison.Ordinal));
    }
}
