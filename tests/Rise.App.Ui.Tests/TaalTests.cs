using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.JSInterop;
using Rise.App.Design;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class TaalCodesTests
{
    [TestMethod]
    [DataRow(null, Taal.Nl)]
    [DataRow("", Taal.Nl)]
    [DataRow("nl", Taal.Nl)]
    [DataRow("nl-NL", Taal.Nl)]
    [DataRow("fr", Taal.Nl)]
    [DataRow("onzin", Taal.Nl)]
    [DataRow("en", Taal.En)]
    [DataRow("EN", Taal.En)]
    [DataRow(" en ", Taal.En)]
    [DataRow("en-GB", Taal.En)]
    [DataRow("en_US", Taal.Nl)]
    public void Een_code_geeft_de_taal_en_alles_wat_onbekend_is_geeft_nederlands(string? code, Taal verwacht)
    {
        Assert.AreEqual(verwacht, TaalCodes.Uit(code));
    }

    [TestMethod]
    public void De_code_van_een_taal_is_klein_en_kort()
    {
        Assert.AreEqual("nl", Taal.Nl.Code());
        Assert.AreEqual("en", Taal.En.Code());
    }
}

[TestClass]
public sealed class TaalStartTests : UiTestBasis
{
    [TestMethod]
    public async Task De_taal_uit_de_opslag_van_de_browser_wordt_de_taal_van_de_pagina_en_het_lang_attribuut_volgt()
    {
        JSInterop.Setup<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel).SetResult("en");
        var keuze = new TaalKeuze();

        await TaalStart.ZetAsync(Services.GetRequiredService<IJSRuntime>(), keuze);

        Assert.AreEqual(Taal.En, keuze.Huidig);
        var aanroep = JSInterop.Invocations["document.documentElement.setAttribute"].Single();
        CollectionAssert.AreEqual(new object?[] { "lang", "en" }, aanroep.Arguments.ToArray());
    }

    [TestMethod]
    public async Task Zonder_keuze_in_de_opslag_geldt_nederlands()
    {
        JSInterop.Setup<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel).SetResult(null);
        var keuze = new TaalKeuze { Huidig = Taal.En };

        await TaalStart.ZetAsync(Services.GetRequiredService<IJSRuntime>(), keuze);

        Assert.AreEqual(Taal.Nl, keuze.Huidig);
        var aanroep = JSInterop.Invocations["document.documentElement.setAttribute"].Single();
        CollectionAssert.AreEqual(new object?[] { "lang", "nl" }, aanroep.Arguments.ToArray());
    }

    [TestMethod]
    [DataRow(null, Taal.En)]
    [DataRow("nl", Taal.Nl)]
    public async Task De_standaardtaal_van_de_instelling_geldt_alleen_zonder_eigen_keuze(string? opgeslagen, Taal verwacht)
    {
        JSInterop.Setup<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel).SetResult(opgeslagen);
        var keuze = new TaalKeuze();

        await TaalStart.ZetAsync(Services.GetRequiredService<IJSRuntime>(), keuze, standaard: Taal.En);

        Assert.AreEqual(verwacht, keuze.Huidig);
    }

    [TestMethod]
    public async Task Een_opslag_die_niet_te_gebruiken_is_geeft_nederlands_en_geen_crash()
    {
        JSInterop.Setup<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel).SetException(new JSException("De opslag is geblokkeerd."));
        JSInterop.SetupVoid("document.documentElement.setAttribute", "lang", "nl").SetException(new JSException("Niet beschikbaar."));
        var keuze = new TaalKeuze { Huidig = Taal.En };

        await TaalStart.ZetAsync(Services.GetRequiredService<IJSRuntime>(), keuze);

        Assert.AreEqual(Taal.Nl, keuze.Huidig);
    }

    [TestMethod]
    public async Task Een_taal_in_het_adres_gaat_voor_de_opslag_en_dan_wordt_de_opslag_niet_gelezen()
    {
        JSInterop.Setup<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel).SetResult("nl");
        var keuze = new TaalKeuze();

        await TaalStart.ZetAsync(Services.GetRequiredService<IJSRuntime>(), keuze, "https://rise.example/agenda?profiel=alles&taal=en");

        Assert.AreEqual(Taal.En, keuze.Huidig);
        Assert.IsFalse(JSInterop.Invocations.Any(i => i.Identifier == "localStorage.getItem"));
        CollectionAssert.AreEqual(new object?[] { "lang", "en" }, JSInterop.Invocations["document.documentElement.setAttribute"].Single().Arguments.ToArray());
    }

    [TestMethod]
    public async Task Een_taal_in_het_adres_die_niet_bestaat_laat_de_opslag_beslissen()
    {
        JSInterop.Setup<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel).SetResult("en");
        var keuze = new TaalKeuze();

        await TaalStart.ZetAsync(Services.GetRequiredService<IJSRuntime>(), keuze, "https://rise.example/?taal=fr");

        Assert.AreEqual(Taal.En, keuze.Huidig);
    }

    [TestMethod]
    [DataRow(null, null)]
    [DataRow("", null)]
    [DataRow("geen adres", null)]
    [DataRow("https://rise.example/", null)]
    [DataRow("https://rise.example/?taal=en", "en")]
    [DataRow("https://rise.example/?taal=EN", "en")]
    [DataRow("https://rise.example/?taal=en-GB", "en")]
    [DataRow("https://rise.example/?taal=nl", "nl")]
    [DataRow("https://rise.example/?a=1&taal=nl&b=2", "nl")]
    [DataRow("https://rise.example/?taal=%65n", "en")]
    [DataRow("https://rise.example/?taal=fr", null)]
    [DataRow("https://rise.example/?taal=", null)]
    [DataRow("https://rise.example/?taal", null)]
    [DataRow("https://rise.example/?xtaal=en", null)]
    [DataRow("https://rise.example/?taalx=en", null)]
    [DataRow("https://rise.example/#?taal=en", null)]
    public void De_taal_uit_het_adres_kent_alleen_nl_en_en(string? adres, string? verwacht)
    {
        Assert.AreEqual(verwacht, TaalStart.UitAdres(adres)?.Code());
    }
}

[TestClass]
public sealed class TaalSchakelaarTests : UiTestBasis
{
    [TestMethod]
    public void In_het_nederlands_noemt_de_knop_de_andere_taal_in_die_taal_zelf()
    {
        var cut = Render<TaalSchakelaar>();

        var knop = cut.Find("fluent-button");
        Assert.AreEqual("English", knop.TextContent.Trim());
        Assert.AreEqual("en", knop.GetAttribute("lang"));
    }

    [TestMethod]
    public void In_het_engels_noemt_de_knop_het_nederlands()
    {
        Keuze.Huidig = Taal.En;

        var cut = Render<TaalSchakelaar>();

        var knop = cut.Find("fluent-button");
        Assert.AreEqual("Nederlands", knop.TextContent.Trim());
        Assert.AreEqual("nl", knop.GetAttribute("lang"));
    }

    [TestMethod]
    public void Wisselen_bewaart_de_keuze_in_de_browser_en_laadt_de_pagina_opnieuw()
    {
        var navigatie = Services.GetRequiredService<NavigationManager>();
        navigatie.NavigateTo("/agenda?profiel=met-gpu");
        var cut = Render<TaalSchakelaar>();

        cut.Find("fluent-button").Click();

        var opslaan = JSInterop.Invocations["localStorage.setItem"].Single();
        CollectionAssert.AreEqual(new object?[] { TaalKeuze.OpslagSleutel, "en" }, opslaan.Arguments.ToArray());
        var laatste = ((Bunit.TestDoubles.BunitNavigationManager)navigatie).History.First();
        Assert.IsTrue(laatste.Options.ForceLoad, "Een andere taal geldt vanaf het starten van de pagina.");
        StringAssert.Contains(laatste.Uri, "profiel=met-gpu");
    }

    [TestMethod]
    public void Een_geblokkeerde_opslag_laat_de_taal_in_het_adres_meegaan_en_laadt_toch_opnieuw()
    {
        JSInterop.SetupVoid("localStorage.setItem", TaalKeuze.OpslagSleutel, "en").SetException(new JSException("De opslag is geblokkeerd."));
        var navigatie = Services.GetRequiredService<NavigationManager>();
        navigatie.NavigateTo("/agenda?profiel=met-gpu");
        var cut = Render<TaalSchakelaar>();

        cut.Find("fluent-button").Click();

        var laatste = ((Bunit.TestDoubles.BunitNavigationManager)navigatie).History.First();
        Assert.IsTrue(laatste.Options.ForceLoad);
        StringAssert.Contains(laatste.Uri, "profiel=met-gpu");
        StringAssert.Contains(laatste.Uri, "taal=en");
    }

    [TestMethod]
    public void Een_gelukte_keuze_haalt_een_oude_taal_uit_het_adres_want_die_zou_de_opslag_overrulen()
    {
        Keuze.Huidig = Taal.En;
        var navigatie = Services.GetRequiredService<NavigationManager>();
        navigatie.NavigateTo("/agenda?taal=en&profiel=alles");
        var cut = Render<TaalSchakelaar>();

        cut.Find("fluent-button").Click();

        var laatste = ((Bunit.TestDoubles.BunitNavigationManager)navigatie).History.First();
        Assert.IsFalse(laatste.Uri.Contains("taal=", StringComparison.Ordinal), laatste.Uri);
        StringAssert.Contains(laatste.Uri, "profiel=alles");
    }
}
