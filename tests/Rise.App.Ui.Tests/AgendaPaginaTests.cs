using System.Text.RegularExpressions;
using AngleSharp.Dom;
using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Web.Pages;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class AgendaPaginaTests : UiTestBasis
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 11, 2, 40, Voorbeeld.Amsterdam);

    private (TestClient Client, TestTijd Tijd) Opzet(Func<TestTijd, AgendaVraag, AgendaResultaat> antwoord)
    {
        var tijd = new TestTijd(Nu);
        var client = new TestClient();
        client.Antwoord = vraag => antwoord(tijd, vraag);
        Services.AddSingleton<TimeProvider>(tijd);
        Services.AddSingleton<IRiseClient>(client);
        return (client, tijd);
    }

    private static string Kpi(IRenderedComponent<Agenda> cut, string naam) =>
        cut.Find($"[data-kpi={naam}]").TextContent.Trim();

    private static string Tekst(IRenderedComponent<Agenda> cut)
    {
        var zonderTags = Regex.Replace(cut.Markup, "<[^>]+>", " ");
        return Regex.Replace(System.Net.WebUtility.HtmlDecode(zonderTags), @"\s+", " ").Trim();
    }

    private static IElement Knop(IRenderedComponent<Agenda> cut, string tekst) =>
        cut.FindAll(".rise-segment fluent-button").Single(k => k.TextContent.Trim() == tekst);

    [TestMethod]
    public void De_agenda_toont_de_getallen_van_de_feed_in_gewone_woorden()
    {
        Opzet((tijd, _) => Voorbeeld.Ok(tijd.GetUtcNow().AddSeconds(-20)));

        var cut = Render<Agenda>();

        Assert.AreEqual("Agenda · donderdag 14 januari", cut.Find("h1").TextContent.Trim());
        Assert.AreEqual("882", Kpi(cut, "vraag"));
        Assert.AreEqual("720", Kpi(cut, "aanbod"));
        Assert.AreEqual("0", Kpi(cut, "beschikbaar"));
        Assert.AreEqual("+260", Kpi(cut, "voorwaardelijk"));
        var tekst = Tekst(cut);
        StringAssert.Contains(tekst, "Vraag, 09:00 tot 12:00");
        StringAssert.Contains(tekst, "Statistiek 1 630, Wiskunde B 252");
        StringAssert.Contains(tekst, "West 380 + Noord 340");
        StringAssert.Contains(tekst, "de vraag is groter dan het aanbod");
        StringAssert.Contains(tekst, "Naar schatting 98 beschikbaar als Zweden is aangewezen en bewezen én het quotum met minstens 120 vCPU is verhoogd");
        StringAssert.Contains(tekst, "Adressen en quotum in Netwerk West. West levert 380 van de 720; Noord 340.");
        StringAssert.Contains(tekst, "Zonder GPU samen 882");
        StringAssert.Contains(tekst, "bijgewerkt 11:02:20 (± 1 min oud)");
    }

    [TestMethod]
    public void Aanbod_is_een_raming_en_voorwaardelijk_aanbod_staat_er_apart_bij()
    {
        Opzet((tijd, _) => Voorbeeld.Ok(tijd.GetUtcNow().AddSeconds(-20)));

        var tekst = Tekst(Render<Agenda>());

        StringAssert.Contains(tekst, "blijft een raming");
        StringAssert.Contains(tekst, "Voorwaardelijk aanbod telt nooit mee in \"nu beschikbaar\"");
    }

    [TestMethod]
    public void Een_waarde_ouder_dan_twee_minuten_wordt_onbekend_en_alles_wat_ervan_is_afgeleid_verdwijnt()
    {
        // Het bronmoment schuift niet op: net als bij herhaalde 304-antwoorden.
        var bron = Nu.AddSeconds(-20);
        var (_, tijd) = Opzet((_, _) => Voorbeeld.Ok(bron));
        var cut = Render<Agenda>();
        Assert.AreEqual("882", Kpi(cut, "vraag"));

        tijd.Verstrijk(TimeSpan.FromSeconds(98));
        cut.WaitForAssertion(() => Assert.AreEqual("882", Kpi(cut, "vraag")));
        StringAssert.Contains(cut.Find(".rise-leeftijd").GetAttribute("data-leeftijd")!, "aandacht");

        tijd.Verstrijk(TimeSpan.FromSeconds(2));

        cut.WaitForAssertion(() => Assert.AreEqual("?", Kpi(cut, "vraag")));
        Assert.AreEqual("?", Kpi(cut, "aanbod"));
        Assert.AreEqual("?", Kpi(cut, "beschikbaar"));
        Assert.AreEqual("?", Kpi(cut, "voorwaardelijk"));
        var tekst = Tekst(cut);
        StringAssert.Contains(tekst, "Onbekend: geen verse gegevens. Laatste waarde van 11:02:20.");
        StringAssert.Contains(tekst, "Geen verse gegevens van de engine.");
        Assert.AreEqual(0, cut.FindAll(".rise-weer, .rise-kolommen, .rise-tabel, .rise-voetnoten").Count, "Grafiek, panelen en tabel horen bij verouderde gegevens niet te staan.");
        foreach (var afgeleid in new[] { "882", "720", "630", "252", "380", "340", "260", "98 vrij", "Statistiek", "Wiskunde", "Zweden", "West", "Noord", "vCPU" })
        {
            Assert.IsFalse(tekst.Contains(afgeleid, StringComparison.Ordinal), $"Verouderde gegevens tonen nog '{afgeleid}'.");
        }
    }

    [TestMethod]
    public void Een_nieuw_bronmoment_na_verouderen_maakt_de_waarde_weer_vers()
    {
        var bron = Nu.AddSeconds(-20);
        var (_, tijd) = Opzet((t, _) => Voorbeeld.Ok(bron));
        var cut = Render<Agenda>();
        tijd.Verstrijk(TimeSpan.FromSeconds(110));
        cut.WaitForAssertion(() => Assert.AreEqual("?", Kpi(cut, "vraag")));

        // De engine publiceert opnieuw: een nieuw bronmoment.
        bron = tijd.GetUtcNow().AddSeconds(-5);
        tijd.Verstrijk(TimeSpan.FromSeconds(5));

        cut.WaitForAssertion(() => Assert.AreEqual("882", Kpi(cut, "vraag")));
        Assert.AreEqual("vers", cut.Find(".rise-leeftijd").GetAttribute("data-leeftijd"));
    }

    private sealed class HerhaaldeNietGewijzigd(AgendaAntwoordDto inhoud, DateTimeOffset serverTijd) : HttpMessageHandler
    {
        public int Aantal { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Aantal++;
            if (Aantal == 1)
            {
                var eerste = new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                {
                    Content = System.Net.Http.Json.JsonContent.Create(inhoud, options: RiseJson.Opties),
                };
                eerste.Headers.ETag = new System.Net.Http.Headers.EntityTagHeaderValue("\"a\"", isWeak: true);
                eerste.Headers.Date = serverTijd;
                return Task.FromResult(eerste);
            }

            // Een 304 zonder Date-kop: geen nieuwe klokmeting, dus de leeftijd loopt door.
            return Task.FromResult(new HttpResponseMessage(System.Net.HttpStatusCode.NotModified));
        }
    }

    [TestMethod]
    public void Herhaalde_304_antwoorden_van_de_echte_client_laten_de_waarde_toch_verouderen()
    {
        var tijd = new TestTijd(Nu);
        var handler = new HerhaaldeNietGewijzigd(new AgendaAntwoordDto(true, null, Voorbeeld.Agenda(Nu.AddSeconds(-20))), Nu);
        Services.AddSingleton<TimeProvider>(tijd);
        Services.AddSingleton<IRiseClient>(new RiseClient(new HttpClient(handler) { BaseAddress = new Uri("http://localhost/") }));
        var cut = Render<Agenda>();
        cut.WaitForAssertion(() => Assert.AreEqual("882", Kpi(cut, "vraag")));

        tijd.Verstrijk(TimeSpan.FromSeconds(125));

        cut.WaitForAssertion(() => Assert.AreEqual("?", Kpi(cut, "vraag")));
        Assert.IsTrue(handler.Aantal > 20, "De pagina bleef vragen en kreeg steeds 304.");
    }

    [TestMethod]
    public void Elk_netwerk_dat_bijdraagt_aan_het_voorwaardelijke_aanbod_staat_in_de_voorwaarden()
    {
        Opzet((t, _) => new AgendaResultaat(
            AgendaUitkomst.Ok,
            new AgendaAntwoordDto(true, null, Voorbeeld.Agenda(t.GetUtcNow().AddSeconds(-10)) with
            {
                Voorwaardelijk = new VoorwaardelijkDto(600, 98, [new("Noord", 340, false, true, 0), new("Zweden", 260, true, true, 120)]),
            }),
            null));

        var tekst = Tekst(Render<Agenda>());

        StringAssert.Contains(tekst, "Naar schatting 98 beschikbaar als Noord is bewezen én Zweden is aangewezen en bewezen én het quotum van Zweden met minstens 120 vCPU is verhoogd");
    }

    [TestMethod]
    public void Een_tekort_in_een_soort_plekken_blijft_zichtbaar_als_er_in_een_andere_soort_plekken_vrij_zijn()
    {
        Opzet((t, _) => new AgendaResultaat(
            AgendaUitkomst.Ok,
            new AgendaAntwoordDto(true, null, Voorbeeld.Agenda(t.GetUtcNow().AddSeconds(-10), ProfielFilter.Alles) with { NuBeschikbaar = 166, Tekort = 162 }),
            null));

        var tekst = Tekst(Render<Agenda>());

        StringAssert.Contains(tekst, "vrij in een soort plekken; tekort van 162 in een andere soort");
    }

    [TestMethod]
    public void Voor_gpu_plekken_bepaalt_de_pool_het_aanbod_en_geen_netwerk()
    {
        Opzet((t, vraag) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10), filter: vraag.Filter));
        Services.GetRequiredService<NavigationManager>().NavigateTo("/agenda?profiel=met-gpu");

        var tekst = Tekst(Render<Agenda>());

        StringAssert.Contains(tekst, "Voor GPU-plekken bepaalt de pool het aanbod, niet een netwerk.");
        Assert.IsFalse(tekst.Contains("in Netwerk West", StringComparison.Ordinal));
    }

    [TestMethod]
    [DataRow("zonder-gpu", "Aanbod op bewezen netwerken", "aanbod op bewezen netwerken", true, false)]
    [DataRow("met-gpu", "Boekbare GPU-plekken", "boekbare GPU-plekken (pool, zonder buffer)", false, true)]
    [DataRow("alles", "Aanbod: bewezen netwerken en GPU-pool", "aanbod: bewezen netwerken en GPU-pool", true, true)]
    public void Aanbod_heet_per_soort_plekken_anders_zodat_gpu_uit_de_pool_niet_voor_een_netwerk_doorgaat(string profiel, string naam, string legenda, bool netwerkVoetnoot, bool gpuVoetnoot)
    {
        Opzet((t, vraag) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10), filter: vraag.Filter));
        Services.GetRequiredService<NavigationManager>().NavigateTo("/agenda?profiel=" + profiel);

        var cut = Render<Agenda>();

        Assert.AreEqual(naam, cut.Find("[data-kpi=aanbod]").ParentElement!.QuerySelector(".rise-kpi__label")!.ChildNodes[0].TextContent.Trim());
        Assert.AreEqual(legenda, cut.Find(".rise-weer__legenda span:nth-child(2)").TextContent.Trim());
        Assert.AreEqual(naam, cut.FindAll(".rise-weer__tabel thead th")[2].TextContent.Trim());
        var voetnoot = cut.Find(".rise-voetnoten li").TextContent;
        Assert.AreEqual(netwerkVoetnoot, voetnoot.Contains("De proef per netwerk bewijst het pad", StringComparison.Ordinal));
        Assert.AreEqual(gpuVoetnoot, voetnoot.Contains("GPU-plekken komen uit de pool van het examenprofiel", StringComparison.Ordinal));
    }

    [TestMethod]
    public void Een_onverwachte_fout_in_de_pagina_geeft_een_eigen_melding_en_laat_de_pagina_niet_vallen()
    {
        var kapot = false;
        var bron = Nu.AddSeconds(-10);
        var (_, tijd) = Opzet((_, _) => kapot ? throw new InvalidOperationException("Onverwacht.") : Voorbeeld.Ok(bron));
        var cut = Render<Agenda>();

        kapot = true;
        tijd.Verstrijk(TimeSpan.FromSeconds(5));

        cut.WaitForAssertion(() => StringAssert.Contains(Tekst(cut), "De agenda kon niet worden ververst. Probeer het zo opnieuw."));
        Assert.IsFalse(Tekst(cut).Contains("De server is niet bereikbaar", StringComparison.Ordinal), "Een fout in de pagina zelf is geen onbereikbare server.");
        Assert.AreEqual("882", Kpi(cut, "vraag"));
    }

    [TestMethod]
    public void De_klok_van_de_browser_loopt_niet_mee_in_de_leeftijd_maar_die_van_de_server()
    {
        // De browser loopt drie minuten voor op de server. Het bronmoment is 20 seconden voor het moment van de server.
        var server = Nu.AddMinutes(-3);
        Opzet((_, _) => Voorbeeld.Ok(server.AddSeconds(-20), serverTijd: server));

        var cut = Render<Agenda>();

        Assert.AreEqual("882", Kpi(cut, "vraag"));
        StringAssert.Contains(Tekst(cut), "(± 1 min oud)");
    }

    [TestMethod]
    public void Zonder_toegang_staat_er_geen_getal_en_geen_afgeleide_informatie()
    {
        Opzet((_, _) => Voorbeeld.Weiger(AgendaUitkomst.GeenToegang));

        var cut = Render<Agenda>();

        Assert.AreEqual(0, cut.FindAll("[data-kpi]").Count);
        var tekst = Tekst(cut);
        StringAssert.Contains(tekst, "Geen toegang");
        StringAssert.Contains(tekst, "Je hebt hiervoor geen rol. Vraag het aan Security en privacy.");
        Assert.IsFalse(tekst.Contains("882", StringComparison.Ordinal));
    }

    [TestMethod]
    public void Niet_aangemeld_vraagt_om_aan_te_melden_zonder_getallen()
    {
        Opzet((_, _) => Voorbeeld.Weiger(AgendaUitkomst.NietIngelogd));

        var cut = Render<Agenda>();

        Assert.AreEqual(0, cut.FindAll("[data-kpi]").Count);
        StringAssert.Contains(Tekst(cut), "Aanmelden nodig");
        StringAssert.Contains(Tekst(cut), "Meld je aan met je account van de eigen organisatie.");
    }

    [TestMethod]
    public void Na_een_weigering_blijven_eerdere_gegevens_niet_staan()
    {
        var weiger = false;
        var (_, tijd) = Opzet((t, _) => weiger
            ? Voorbeeld.Weiger(AgendaUitkomst.GeenToegang)
            : Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10)));
        var cut = Render<Agenda>();
        Assert.AreEqual("882", Kpi(cut, "vraag"));

        weiger = true;
        tijd.Verstrijk(TimeSpan.FromSeconds(5));

        cut.WaitForAssertion(() => Assert.AreEqual(0, cut.FindAll("[data-kpi]").Count));
        Assert.IsFalse(Tekst(cut).Contains("882", StringComparison.Ordinal));
    }

    [TestMethod]
    public void Een_fout_na_gegevens_houdt_de_laatste_waarde_en_meldt_dat_verversen_niet_lukt()
    {
        var kapot = false;
        var bron = Nu.AddSeconds(-10);
        var (_, tijd) = Opzet((_, _) => kapot
            ? Voorbeeld.Weiger(AgendaUitkomst.Fout)
            : Voorbeeld.Ok(bron));
        var cut = Render<Agenda>();

        kapot = true;
        tijd.Verstrijk(TimeSpan.FromSeconds(5));

        cut.WaitForAssertion(() => StringAssert.Contains(Tekst(cut), "Verversen lukt niet"));
        Assert.AreEqual("882", Kpi(cut, "vraag"));
    }

    [TestMethod]
    public void Zonder_eerste_gegevens_van_de_engine_staat_er_geen_getal()
    {
        Opzet((_, _) => Voorbeeld.Weiger(AgendaUitkomst.GeenGegevens));

        var cut = Render<Agenda>();

        Assert.AreEqual(0, cut.FindAll("[data-kpi]").Count);
        StringAssert.Contains(Tekst(cut), "Verversen lukt niet");
        StringAssert.Contains(Tekst(cut), "Er zijn nog geen gegevens van de engine.");
    }

    [TestMethod]
    public void Een_onbekende_schemaversie_toont_onbekend_en_geen_getal()
    {
        Opzet((_, _) => new AgendaResultaat(
            AgendaUitkomst.Ok,
            new AgendaAntwoordDto(false, OnbekendReden.SchemaversieOnbekend, null, 2),
            null));

        var cut = Render<Agenda>();

        Assert.AreEqual(0, cut.FindAll("[data-kpi]").Count);
        var tekst = Tekst(cut);
        StringAssert.Contains(tekst, "Onbekend");
        StringAssert.Contains(tekst, "De schemaversie van de engine (2) is niet bekend.");
        StringAssert.Contains(tekst, "liever niets dan een verkeerd getal");
    }

    [TestMethod]
    public void De_keuze_zonder_gpu_met_gpu_of_alles_staat_in_de_adresbalk()
    {
        Opzet((t, _) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10)));
        var navigatie = Services.GetRequiredService<NavigationManager>();
        var cut = Render<Agenda>();
        Assert.AreEqual("true", Knop(cut, "Zonder GPU").GetAttribute("aria-pressed"));
        Assert.AreEqual("false", Knop(cut, "Met GPU").GetAttribute("aria-pressed"));

        Knop(cut, "Met GPU").Click();

        StringAssert.Contains(navigatie.Uri, "profiel=met-gpu");
    }

    [TestMethod]
    public void Het_profiel_in_de_adresbalk_bepaalt_de_vraag_aan_de_server_en_het_gekozen_filter()
    {
        var (client, _) = Opzet((t, vraag) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10), filter: vraag.Filter));
        Services.GetRequiredService<NavigationManager>().NavigateTo("/agenda?profiel=met-gpu");

        var cut = Render<Agenda>();

        Assert.AreEqual(ProfielFilter.MetGpu, client.Vragen[0].Filter);
        Assert.AreEqual("true", Knop(cut, "Met GPU").GetAttribute("aria-pressed"));
        Assert.AreEqual("66", Kpi(cut, "vraag"));
        StringAssert.Contains(Tekst(cut), "Technisch Tekenen (met GPU) 66 van 70");
    }

    [TestMethod]
    public void Een_onbekend_profiel_in_de_adresbalk_valt_terug_op_zonder_gpu()
    {
        var (client, _) = Opzet((t, _) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10)));
        Services.GetRequiredService<NavigationManager>().NavigateTo("/agenda?profiel=alle");

        Render<Agenda>();

        Assert.AreEqual(ProfielFilter.ZonderGpu, client.Vragen[0].Filter);
    }

    [TestMethod]
    public void De_pagina_vraagt_elke_vijf_seconden_opnieuw_en_stopt_na_het_sluiten()
    {
        var (client, tijd) = Opzet((t, _) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10)));
        var cut = Render<Agenda>();
        var begin = client.Vragen.Count;

        tijd.Verstrijk(TimeSpan.FromSeconds(10));
        cut.WaitForAssertion(() => Assert.AreEqual(begin + 2, client.Vragen.Count));

        cut.Instance.Dispose();
        tijd.Verstrijk(TimeSpan.FromSeconds(30));

        Assert.AreEqual(begin + 2, client.Vragen.Count);
    }

    [TestMethod]
    public void Groen_komt_op_de_agenda_niet_voor_want_er_is_geen_bewijs()
    {
        Opzet((t, _) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10)));

        var markup = Render<Agenda>().Markup;

        Assert.IsFalse(markup.Contains("rise-groen", StringComparison.Ordinal));
    }

    [TestMethod]
    [DataRow(ProfielFilter.ZonderGpu)]
    [DataRow(ProfielFilter.MetGpu)]
    [DataRow(ProfielFilter.Alles)]
    public void De_teksten_volgen_de_taalregels(ProfielFilter filter)
    {
        Opzet((t, _) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-10), filter: filter));
        Services.GetRequiredService<NavigationManager>().NavigateTo("/agenda?profiel=" + filter switch
        {
            ProfielFilter.MetGpu => "met-gpu",
            ProfielFilter.Alles => "alles",
            _ => "zonder-gpu",
        });

        var cut = Render<Agenda>();

        Taalregels.Controleer(Tekst(cut), cut.Markup);
    }
}

internal static class Taalregels
{
    public static void Controleer(string tekst, string? markup = null)
    {
        Assert.IsFalse(tekst.Contains('!'), "Geen uitroeptekens (regel 6).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\bvm('s)?\b", RegexOptions.IgnoreCase), "Spreek van plekken, niet van VM's (regel 1).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\b(SKU|subnet|vnet|Standard_[A-Za-z0-9_]+)\b", RegexOptions.IgnoreCase), "Techniek staat onder Details (regel 2).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\b\d{1,2}:\d{2}\s?(AM|PM)\b", RegexOptions.IgnoreCase), "Tijden van 24 uur (regel 4).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\b\d+\.\d+\s?%"), "Cijfers met komma (regel 4).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\b\d{4,}\b"), "Duizendtallen met een punt (regel 4).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\b(Oeps|Helaas|Sorry)\b", RegexOptions.IgnoreCase), "Geen schuld (regel 6).");
        Assert.IsFalse(Regex.IsMatch(tekst, @"\bU\b|\bUw\b"), "Je, tenzij de instelling u kiest (regel 8).");
        if (markup is not null)
        {
            // De labels voor schermlezers volgen dezelfde regels: een punt als decimaalteken of "percent" past hier niet.
            Assert.IsFalse(Regex.IsMatch(markup, @"\d\.\d+ (procent|percent|%)"), "Cijfers met komma, ook in labels (regel 4).");
            Assert.IsFalse(Regex.IsMatch(markup, @"aria-label=""[^""]*\bVM\b", RegexOptions.IgnoreCase), "Geen VM in labels (regel 1).");
        }
    }
}
