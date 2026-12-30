using Bunit;
using Rise.App.Contracts;
using Rise.App.Web.Pages.Capaciteit;

namespace Rise.App.Ui.Tests;

/// <summary>De capaciteitsschermen met de echte API en de voorbeeldwereld.</summary>
[TestClass]
public sealed class CapaciteitSchermTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 10, 20, 0, Voorbeeld.Amsterdam);

    private void Als(params string[] rollen) => this.VoegDemoToe(new TestTijd(Nu), rollen);

    [TestMethod]
    public void Het_netwerkteam_kan_niets_aanwijzen_of_aanvragen()
    {
        Als(Rollen.Netwerkteam);

        var cut = Toon<Netwerken>();
        var knoppen = cut.FindAll("fluent-button").Select(b => b.TextContent.Trim()).ToList();

        Assert.IsFalse(knoppen.Contains(Teksten["Netwerken_Aanwijzen"]));
        Assert.IsFalse(knoppen.Contains(Teksten["Netwerken_MaakVerzoek"]));
    }

    [TestMethod]
    public void Een_netwerk_aanwijzen_verandert_de_status()
    {
        Als(Rollen.Platformbeheerder);
        var cut = Toon<Netwerken>();

        Knop(cut, Teksten["Netwerken_Aanwijzen"]).Click();
        Knop(cut, Teksten["Netwerken_WijsAan", "Zweden"]).Click();

        cut.WaitForState(() => cut.FindAll(".rise-melding[role=status]").Count > 0);
        var zweden = cut.FindAll("tbody tr").Single(r => r.QuerySelector("th")!.TextContent == "Zweden");
        Assert.AreEqual(Teksten.Woord(NetwerkStatus.Aangewezen), zweden.QuerySelector(".rise-badge")!.TextContent);
        Assert.IsTrue(cut.FindAll("fluent-button").All(b => b.TextContent.Trim() != Teksten["Netwerken_Aanwijzen"]), "Er valt niets meer aan te wijzen.");
    }

    [TestMethod]
    public void Een_netwerkverzoek_maken_zet_een_link_naar_het_verzoek_in_de_tabel()
    {
        Als(Rollen.Platformbeheerder);
        var cut = Toon<Netwerken>();
        var knop = Knop(cut, Teksten["Netwerken_MaakVerzoek"]);
        Assert.AreEqual(Teksten["Netwerken_MaakVerzoekVoor", "Zweden"], knop.GetAttribute("aria-label"));

        knop.Click();

        cut.WaitForState(() => cut.FindAll("tbody a").Count > 0);
        Assert.AreEqual("capaciteit/netwerkverzoek/NV-2026-014", cut.Find("tbody a").GetAttribute("href")!.TrimStart('/'));
        var verzoek = Toon<Netwerkverzoek>(p => p.Add(x => x.Id, "NV-2026-014"));
        StringAssert.Contains(verzoek.Find("h1").TextContent, "Zweden");
    }

    [TestMethod]
    public void De_tekst_voor_het_quotumverzoek_zie_je_pas_na_voorbereiden()
    {
        Als(Rollen.Platformbeheerder);
        var cut = Toon<Quotum>();
        Assert.AreEqual(0, cut.FindAll("#verzoektekst").Count);

        Knop(cut, Teksten["Quotum_Voorbereiden"]).Click();

        var tekst = cut.Find("#verzoektekst").TextContent;
        StringAssert.Contains(tekst, "swedencentral");
        StringAssert.Contains(tekst, "1.040");
    }
}
