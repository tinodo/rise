using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Web.Layout;
using Rise.App.Web.Pages;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

/// <summary>Mijn examen voor de voorbeeldstudent, op de dag zelf en ervoor.</summary>
[TestClass]
public sealed class MijnExamenSchermTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 10, 20, 0, Voorbeeld.Amsterdam);

    private IRenderedComponent<MijnExamen> Op(DateTimeOffset? moment = null)
    {
        this.VoegDemoToe(new TestTijd(Nu), Rollen.Student);
        if (moment is { } tijd)
        {
            Services.GetRequiredService<Tijdkeuze>().Kies(tijd);
        }

        return Toon<MijnExamen>();
    }

    [TestMethod]
    public void Een_student_krijgt_geen_zoekveld_en_geen_meldingen_van_de_organisatie()
    {
        this.VoegDemoToe(new TestTijd(Nu), Rollen.Student);

        Assert.AreEqual(0, Schil().FindAll("[role=search], .rise-meldingen").Count);
    }

    [TestMethod]
    public void Personeel_heeft_zoeken_en_meldingen_op_de_startpagina()
    {
        this.VoegDemoToe(new TestTijd(Nu), Rollen.Platformbeheerder);

        Assert.AreEqual(2, Schil().FindAll("[role=search], .rise-meldingen").Count);
    }

    [TestMethod]
    public void Op_Mijn_examen_is_zoeken_ook_voor_personeel_weg()
    {
        this.VoegDemoToe(new TestTijd(Nu), Rollen.Platformbeheerder);
        Services.GetRequiredService<NavigationManager>().NavigateTo("mijnexamen");

        Assert.AreEqual(0, Schil().FindAll("[role=search], .rise-meldingen").Count);
    }

    [TestMethod]
    public void De_kop_toont_wie_er_is_ingelogd_met_uitloggen()
    {
        this.VoegDemoToe(new TestTijd(Nu), Rollen.Platformbeheerder);
        Services.AddSingleton(DemoDiensten.Aanmelding(
            """{"clientPrincipal":{"userDetails":"sam.devries","claims":[{"typ":"name","val":"Sam de Vries"}]}}"""));

        var schil = Schil();

        schil.WaitForAssertion(() => Assert.AreEqual("Sam de Vries", schil.Find(".rise-account fluent-avatar").GetAttribute("name")));
        var uitloggen = schil.Find(".rise-account a");
        Assert.AreEqual("/.auth/logout?post_logout_redirect_uri=/uitgelogd.html", uitloggen.GetAttribute("href"));
        Assert.AreEqual("_top", uitloggen.GetAttribute("target"));
    }

    [TestMethod]
    public void Zonder_login_staat_er_geen_letter_in_de_kop()
    {
        this.VoegDemoToe(new TestTijd(Nu), Rollen.Platformbeheerder);

        var schil = Schil();

        Assert.IsNull(schil.Find("fluent-avatar").GetAttribute("name"));
        Assert.AreEqual(0, schil.FindAll(".rise-account").Count);
    }

    // De schil kent de gebruiker pas als de avatar er staat.
    private IRenderedComponent<MainLayout> Schil()
    {
        var schil = Render<MainLayout>(p => p.Add(x => x.Body, (RenderFragment)(b => b.AddContent(0, "inhoud"))));
        schil.WaitForState(() => schil.FindAll("fluent-avatar").Count == 1);
        return schil;
    }

    [TestMethod]
    public void Voor_de_examendag_noemt_het_scherm_alleen_het_volgende_examen()
    {
        var cut = Op();

        StringAssert.Contains(cut.Markup, Teksten["Mijn_Volgende", "Wiskunde B", Teksten.Opmaak.Datum(new(2027, 1, 14)), Teksten.Opmaak.Tijd(new TimeOnly(9, 0))]);
        Assert.AreEqual(0, cut.FindAll("fluent-anchor-button").Count);
    }

    [TestMethod]
    public void Als_het_bureaublad_klaarstaat_is_er_een_verbindknop()
    {
        var cut = Op(new(2027, 1, 14, 8, 52, 0, Voorbeeld.Amsterdam));

        Assert.AreEqual(Teksten.Woord(StudentStand.Klaar), cut.Find("h2[role=status]").TextContent);
        var knop = cut.Find("fluent-anchor-button");
        Assert.AreEqual(Teksten["Mijn_Verbinden"], knop.TextContent.Trim());
        Assert.AreEqual("https://windows.cloud.microsoft/", knop.GetAttribute("href"));
    }

    [TestMethod]
    public void Tijdens_het_vervangen_wacht_de_student_en_is_het_werk_bewaard()
    {
        var cut = Op(new(2027, 1, 14, 9, 21, 0, Voorbeeld.Amsterdam));

        Assert.AreEqual(Teksten.Woord(StudentStand.WordtVervangen), cut.Find("h2[role=status]").TextContent);
        StringAssert.Contains(cut.Markup, Teksten["Mijn_WerkBevestigd"]);
        Assert.IsTrue(Knop(cut, Teksten["Mijn_Wachten"]).HasAttribute("disabled"));
        Assert.AreEqual(0, cut.FindAll("fluent-anchor-button").Count);
    }
}
