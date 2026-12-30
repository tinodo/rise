using System.Net;
using System.Net.Http.Json;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Api.Tests;

[TestClass]
public sealed class DevHostTests
{
    private static WebApplicationFactory<Program> Maak(params (string Sleutel, string Waarde)[] instellingen)
    {
        var alles = new Dictionary<string, string?> { ["Dev:Feed"] = "Replay", ["Replay:PubliceerSeconden"] = "0" };
        foreach (var (sleutel, waarde) in instellingen)
        {
            alles[sleutel] = waarde;
        }

        return new WebApplicationFactory<Program>().WithWebHostBuilder(builder =>
            builder.ConfigureAppConfiguration((_, configuratie) => configuratie.AddInMemoryCollection(alles)));
    }

    private static HttpRequestMessage Verzoek(string pad, string? rollen = null, string? ifNoneMatch = null)
    {
        var verzoek = new HttpRequestMessage(HttpMethod.Get, pad);
        if (rollen is not null)
        {
            verzoek.Headers.Add("X-Dev-Rollen", rollen);
        }

        if (ifNoneMatch is not null)
        {
            verzoek.Headers.TryAddWithoutValidation("If-None-Match", ifNoneMatch);
        }

        return verzoek;
    }

    [TestMethod]
    public async Task De_agenda_geeft_de_getallen_uit_de_feed_met_beveiligingskoppen()
    {
        await using var fabriek = Maak();
        using var client = fabriek.CreateClient();

        using var antwoord = await client.SendAsync(Verzoek("/api/agenda?profiel=zonder-gpu"));

        Assert.AreEqual(HttpStatusCode.OK, antwoord.StatusCode);
        var inhoud = await antwoord.Content.ReadFromJsonAsync<AgendaAntwoordDto>(RiseJson.Opties);
        Assert.IsTrue(inhoud!.Bekend);
        Assert.AreEqual(882, inhoud.Agenda!.Vraag);
        Assert.AreEqual(720, inhoud.Agenda.AanbodBewezen);
        Assert.AreEqual(0, inhoud.Agenda.NuBeschikbaar);
        Assert.AreEqual(260, inhoud.Agenda.Voorwaardelijk.Totaal);
        Assert.AreEqual(98, inhoud.Agenda.Voorwaardelijk.VrijNaVoorwaarden);
        StringAssert.Contains(string.Join(";", antwoord.Headers.GetValues("Content-Security-Policy")), "default-src 'self'");
        Assert.AreEqual("nosniff", antwoord.Headers.GetValues("X-Content-Type-Options").Single());
        Assert.AreEqual("no-referrer", antwoord.Headers.GetValues("Referrer-Policy").Single());
        Assert.IsTrue(antwoord.Headers.CacheControl!.NoCache);
        Assert.IsNotNull(antwoord.Headers.ETag);
    }

    [TestMethod]
    public async Task De_enums_in_het_antwoord_zijn_woorden_en_geen_getallen()
    {
        await using var fabriek = Maak();
        using var client = fabriek.CreateClient();

        var tekst = await client.GetStringAsync("/api/agenda?profiel=alles");

        StringAssert.Contains(tekst, "\"filter\":\"Alles\"");
    }

    [TestMethod]
    [DataRow("anoniem", HttpStatusCode.Unauthorized)]
    [DataRow("-", HttpStatusCode.Forbidden)]
    [DataRow("Examenleider", HttpStatusCode.Forbidden)]
    [DataRow("Toetscoordinator", HttpStatusCode.OK)]
    [DataRow("Platformbeheerder", HttpStatusCode.OK)]
    public async Task De_rol_bepaalt_de_toegang_tot_de_agenda(string rollen, HttpStatusCode verwacht)
    {
        await using var fabriek = Maak();
        using var client = fabriek.CreateClient();

        using var antwoord = await client.SendAsync(Verzoek("/api/agenda", rollen));

        Assert.AreEqual(verwacht, antwoord.StatusCode);
        if (verwacht != HttpStatusCode.OK)
        {
            var tekst = await antwoord.Content.ReadAsStringAsync();
            Assert.IsFalse(tekst.Contains("882", StringComparison.Ordinal), "Een weigering geeft geen gegevens.");

            // De weigering is een code, geen zin: de browser kiest de woorden in de gekozen taal.
            var code = verwacht == HttpStatusCode.Unauthorized ? "NietIngelogd" : "GeenRol";
            Assert.AreEqual($"{{\"code\":\"{code}\"}}", tekst);
        }
    }

    [TestMethod]
    public async Task De_gezondheid_is_voor_iedereen_bereikbaar_en_noemt_geen_schemaversie()
    {
        await using var fabriek = Maak(("Replay:PubliceerSeconden", "30"));
        using var client = fabriek.CreateClient();

        using var antwoord = await client.SendAsync(Verzoek("/api/health", "anoniem"));

        Assert.AreEqual(HttpStatusCode.OK, antwoord.StatusCode);
        Assert.AreEqual("{\"status\":\"Ok\"}", await antwoord.Content.ReadAsStringAsync());
    }

    [TestMethod]
    public async Task Een_herhaalde_vraag_met_de_etag_geeft_304_zonder_inhoud()
    {
        await using var fabriek = Maak();
        using var client = fabriek.CreateClient();
        using var eerste = await client.SendAsync(Verzoek("/api/agenda"));
        var etag = eerste.Headers.ETag!.ToString();

        using var herhaald = await client.SendAsync(Verzoek("/api/agenda", ifNoneMatch: etag));

        Assert.AreEqual(HttpStatusCode.NotModified, herhaald.StatusCode);
        Assert.AreEqual(0, (await herhaald.Content.ReadAsByteArrayAsync()).Length);
    }

    [TestMethod]
    public async Task Een_onbekende_schemaversie_geeft_onbekend_en_geen_agenda()
    {
        await using var fabriek = Maak(("Replay:Bestand", "Fixtures/engine-feed-v2.json"));
        using var client = fabriek.CreateClient();

        var inhoud = await client.GetFromJsonAsync<AgendaAntwoordDto>("/api/agenda", RiseJson.Opties);

        Assert.IsFalse(inhoud!.Bekend);
        Assert.IsNull(inhoud.Agenda);
    }

    [TestMethod]
    public async Task Een_kapot_bronbestand_geeft_503_en_laat_de_host_niet_vallen()
    {
        var pad = Path.Combine(Path.GetTempPath(), $"rise-kapot-{Guid.NewGuid():N}.json");
        await File.WriteAllTextAsync(pad, "{ dit is geen json");
        try
        {
            await using var fabriek = Maak(("Replay:Bestand", pad));
            using var client = fabriek.CreateClient();

            using var agenda = await client.GetAsync("/api/agenda");

            Assert.AreEqual(HttpStatusCode.ServiceUnavailable, agenda.StatusCode);
        }
        finally
        {
            File.Delete(pad);
        }
    }

    [TestMethod]
    public async Task Een_feed_waar_een_verplicht_veld_ontbreekt_geeft_geen_gegevens_in_plaats_van_een_halve_agenda()
    {
        var feed = await File.ReadAllTextAsync(Path.Combine(AppContext.BaseDirectory, "Fixtures", "engine-feed-v1.json"));
        var kapot = feed.Replace("\"beperktDoor\": [\"Adressen\", \"Quotum\"],", string.Empty, StringComparison.Ordinal);
        Assert.AreNotEqual(feed, kapot, "De proef past niets aan.");
        var pad = Path.Combine(Path.GetTempPath(), $"rise-veld-{Guid.NewGuid():N}.json");
        await File.WriteAllTextAsync(pad, kapot);
        try
        {
            await using var fabriek = Maak(("Replay:Bestand", pad));
            using var client = fabriek.CreateClient();

            using var agenda = await client.GetAsync("/api/agenda");
            var gezondheid = await client.GetFromJsonAsync<HealthDto>("/api/health", RiseJson.Opties);

            Assert.AreEqual(HttpStatusCode.ServiceUnavailable, agenda.StatusCode);
            Assert.AreEqual(GezondheidStatus.GeenBron, gezondheid!.Status);
        }
        finally
        {
            File.Delete(pad);
        }
    }

    [TestMethod]
    public async Task Een_feed_van_een_andere_schemaversie_met_een_andere_vorm_geeft_onbekend_en_geen_crash()
    {
        await using var fabriek = Maak(("Replay:Bestand", "Fixtures/engine-feed-v2.json"));
        using var client = fabriek.CreateClient();

        var verwachtingen = await client.GetStringAsync("/api/verwachtingen");
        var gezondheid = await client.GetFromJsonAsync<HealthDto>("/api/health", RiseJson.Opties);

        Assert.AreEqual("[]", verwachtingen);
        Assert.AreEqual(GezondheidStatus.SchemaversieOnbekend, gezondheid!.Status);
    }

    [TestMethod]
    public async Task Zonder_bronbestand_is_de_agenda_503_en_de_gezondheid_meldt_geen_bron()
    {
        await using var fabriek = Maak(("Replay:Bestand", "Fixtures/bestaat-niet.json"));
        using var client = fabriek.CreateClient();

        using var agenda = await client.GetAsync("/api/agenda");
        var gezondheid = await client.GetFromJsonAsync<HealthDto>("/api/health", RiseJson.Opties);

        Assert.AreEqual(HttpStatusCode.ServiceUnavailable, agenda.StatusCode);
        Assert.AreEqual(GezondheidStatus.GeenBron, gezondheid!.Status);
    }

    [TestMethod]
    public async Task Te_veel_verzoeken_geeft_429_met_wachttijd()
    {
        await using var fabriek = Maak(("Api:VerzoekenPerMinuut", "3"));
        using var client = fabriek.CreateClient();

        HttpResponseMessage? laatste = null;
        for (var i = 0; i < 4; i++)
        {
            laatste?.Dispose();
            laatste = await client.SendAsync(Verzoek("/api/health"));
        }

        using (laatste)
        {
            Assert.AreEqual(HttpStatusCode.TooManyRequests, laatste!.StatusCode);
            Assert.IsTrue(laatste.Headers.RetryAfter is not null);
        }
    }

    [TestMethod]
    public async Task Een_onbekend_api_pad_geeft_404_en_geen_webpagina()
    {
        await using var fabriek = Maak();
        using var client = fabriek.CreateClient();

        using var antwoord = await client.GetAsync("/api/bestaat-niet");

        Assert.AreEqual(HttpStatusCode.NotFound, antwoord.StatusCode);
        Assert.AreEqual("application/json", antwoord.Content.Headers.ContentType!.MediaType);
        Assert.AreEqual("{\"code\":\"OnbekendEindpunt\"}", await antwoord.Content.ReadAsStringAsync());
    }
}
