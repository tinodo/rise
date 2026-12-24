using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Design;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class AppTests : UiTestBasis
{
    public AppTests()
    {
        Services.AddSingleton<TimeProvider>(new TestTijd(new DateTimeOffset(2026, 12, 31, 11, 2, 40, Voorbeeld.Amsterdam)));
        Services.AddSingleton<IRiseClient>(new TestClient());
    }

    [TestMethod]
    [DataRow(Taal.Nl, "Niet gevonden", "Deze pagina bestaat niet. Ga terug naar de ", "agenda", ".")]
    [DataRow(Taal.En, "Not found", "This page does not exist. Go back to the ", "schedule", ".")]
    public void Een_onbekend_adres_toont_de_niet_gevonden_pagina_in_de_gekozen_taal_met_de_verwijzing_op_de_plaats_van_de_taal(Taal taal, string kop, string voor, string verwijzing, string na)
    {
        Keuze.Huidig = taal;
        Services.GetRequiredService<NavigationManager>().NavigateTo("/bestaat-niet");

        var cut = Render<Rise.App.Web.App>();

        cut.WaitForAssertion(() => Assert.AreEqual(kop, cut.Find("h1").TextContent.Trim()));
        var zin = cut.Find("h1 + p");
        Assert.AreEqual(voor + verwijzing + na, zin.TextContent);
        Assert.AreEqual(verwijzing, zin.QuerySelector("a")!.TextContent);
    }
}
