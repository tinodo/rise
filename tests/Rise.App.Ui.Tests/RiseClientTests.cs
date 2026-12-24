using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using Rise.App.Contracts;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class RiseClientTests
{
    private static readonly DateTimeOffset Bron = new(2026, 12, 31, 11, 2, 20, TimeSpan.FromHours(1));
    private static readonly AgendaVraag Vraag = new(null, new TimeOnly(9, 0), new TimeOnly(12, 0), ProfielFilter.ZonderGpu);

    private sealed class Stub(Func<HttpRequestMessage, HttpResponseMessage> antwoord) : HttpMessageHandler
    {
        public List<HttpRequestMessage> Verzoeken { get; } = [];

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Verzoeken.Add(request);
            return Task.FromResult(antwoord(request));
        }
    }

    private static HttpResponseMessage Json(HttpStatusCode status, object inhoud, string? etag = null, DateTimeOffset? datum = null)
    {
        var antwoord = new HttpResponseMessage(status) { Content = JsonContent.Create(inhoud, options: RiseJson.Opties) };
        if (etag is not null)
        {
            antwoord.Headers.ETag = new EntityTagHeaderValue(etag, isWeak: true);
        }

        antwoord.Headers.Date = datum;
        return antwoord;
    }

    private static RiseClient Maak(Stub stub) => new(new HttpClient(stub) { BaseAddress = new Uri("http://localhost/") });

    private static AgendaAntwoordDto Gegevens() => new(true, null, Voorbeeld.Agenda(Bron));

    [TestMethod]
    public async Task De_vraag_noemt_dag_venster_en_profiel_in_de_adresregel()
    {
        var stub = new Stub(_ => Json(HttpStatusCode.OK, Gegevens(), "\"a\""));

        await Maak(stub).AgendaAsync(new AgendaVraag(new DateOnly(2027, 1, 14), new TimeOnly(9, 0), new TimeOnly(12, 0), ProfielFilter.Alles), CancellationToken.None);

        Assert.AreEqual("/api/agenda?dag=2027-01-14&van=09%3A00&tot=12%3A00&profiel=alles", stub.Verzoeken[0].RequestUri!.PathAndQuery);
    }

    [TestMethod]
    public async Task Een_antwoord_200_geeft_de_gegevens_en_onthoudt_de_etag()
    {
        var stub = new Stub(_ => Json(HttpStatusCode.OK, Gegevens(), "\"a\"", Bron));
        var client = Maak(stub);

        var eerste = await client.AgendaAsync(Vraag, CancellationToken.None);
        await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Ok, eerste.Uitkomst);
        Assert.AreEqual(882, eerste.Antwoord!.Agenda!.Vraag);
        Assert.AreEqual(Bron, eerste.ServerTijd);
        Assert.IsFalse(stub.Verzoeken[0].Headers.Contains("If-None-Match"));
        Assert.AreEqual("W/\"a\"", stub.Verzoeken[1].Headers.GetValues("If-None-Match").Single());
    }

    [TestMethod]
    public async Task Een_antwoord_304_geeft_hetzelfde_antwoord_terug_en_maakt_de_waarde_niet_vers()
    {
        var aantal = 0;
        var stub = new Stub(_ => ++aantal == 1
            ? Json(HttpStatusCode.OK, Gegevens(), "\"a\"", Bron)
            : new HttpResponseMessage(HttpStatusCode.NotModified) { Headers = { Date = Bron.AddMinutes(5) } });
        var client = Maak(stub);

        var eerste = await client.AgendaAsync(Vraag, CancellationToken.None);
        var herhaald = await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Ok, herhaald.Uitkomst);
        Assert.AreSame(eerste.Antwoord, herhaald.Antwoord);
        Assert.AreEqual(Bron, herhaald.Antwoord!.Agenda!.ObservedAt);
        Assert.AreEqual(Bron.AddMinutes(5), herhaald.ServerTijd);
    }

    [TestMethod]
    public async Task Een_andere_vraag_krijgt_een_eigen_etag_geheugen()
    {
        var stub = new Stub(_ => Json(HttpStatusCode.OK, Gegevens(), "\"a\""));
        var client = Maak(stub);

        await client.AgendaAsync(Vraag, CancellationToken.None);
        await client.AgendaAsync(Vraag with { Filter = ProfielFilter.Alles }, CancellationToken.None);

        Assert.IsFalse(stub.Verzoeken[1].Headers.Contains("If-None-Match"));
    }

    [TestMethod]
    public async Task Een_onbekende_schemaversie_wordt_niet_onthouden()
    {
        var stub = new Stub(_ => Json(HttpStatusCode.OK, new AgendaAntwoordDto(false, "De schemaversie van de engine (2) is niet bekend.", null), "\"a\""));
        var client = Maak(stub);

        var eerste = await client.AgendaAsync(Vraag, CancellationToken.None);
        await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.IsFalse(eerste.Antwoord!.Bekend);
        Assert.IsFalse(stub.Verzoeken[1].Headers.Contains("If-None-Match"));
    }

    [TestMethod]
    public async Task Een_304_zonder_eerder_antwoord_is_een_fout_en_geen_gegevens()
    {
        var stub = new Stub(_ => new HttpResponseMessage(HttpStatusCode.NotModified));

        var resultaat = await Maak(stub).AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Fout, resultaat.Uitkomst);
        Assert.IsNull(resultaat.Antwoord);
    }

    [TestMethod]
    [DataRow(HttpStatusCode.Unauthorized, AgendaUitkomst.NietIngelogd)]
    [DataRow(HttpStatusCode.Forbidden, AgendaUitkomst.GeenToegang)]
    [DataRow(HttpStatusCode.ServiceUnavailable, AgendaUitkomst.GeenGegevens)]
    [DataRow(HttpStatusCode.TooManyRequests, AgendaUitkomst.TeVeelVerzoeken)]
    [DataRow(HttpStatusCode.InternalServerError, AgendaUitkomst.Fout)]
    [DataRow(HttpStatusCode.BadRequest, AgendaUitkomst.Fout)]
    public async Task De_statuscode_bepaalt_de_uitkomst_en_de_melding_van_de_server_blijft_behouden(HttpStatusCode status, AgendaUitkomst verwacht)
    {
        var stub = new Stub(_ => Json(status, new { Melding = "Een melding." }, datum: Bron));

        var resultaat = await Maak(stub).AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(verwacht, resultaat.Uitkomst);
        Assert.IsNull(resultaat.Antwoord);
        if (verwacht != AgendaUitkomst.Fout)
        {
            Assert.AreEqual("Een melding.", resultaat.Melding);
        }
    }

    [TestMethod]
    public async Task Een_netwerkfout_is_een_fout_met_een_gewone_melding()
    {
        var client = new RiseClient(new HttpClient(new FoutenStub()) { BaseAddress = new Uri("http://localhost/") });

        var resultaat = await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Fout, resultaat.Uitkomst);
        StringAssert.Contains(resultaat.Melding!, "niet bereikbaar");
    }

    [TestMethod]
    public async Task Een_melding_die_geen_json_is_geeft_geen_melding_en_geen_crash()
    {
        var stub = new Stub(_ => new HttpResponseMessage(HttpStatusCode.Forbidden) { Content = new StringContent("verboden", System.Text.Encoding.UTF8, "text/plain") });

        var resultaat = await Maak(stub).AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.GeenToegang, resultaat.Uitkomst);
        Assert.IsNull(resultaat.Melding);
    }

    [TestMethod]
    public async Task De_verwachtingen_komen_uit_dezelfde_api_en_een_fout_geeft_null()
    {
        var goed = new Stub(_ => Json(HttpStatusCode.OK, new[] { new VerwachtingDto("e1", "Wiskunde B", StatusTaal.OpDoel, 0.996, 0.995, 0.466, 0.434, true, []) }));
        var lijst = await Maak(goed).VerwachtingenAsync(CancellationToken.None);
        var kapot = await new RiseClient(new HttpClient(new FoutenStub()) { BaseAddress = new Uri("http://localhost/") }).VerwachtingenAsync(CancellationToken.None);

        Assert.AreEqual(1, lijst!.Count);
        Assert.AreEqual(StatusTaal.OpDoel, lijst[0].Status);
        Assert.IsNull(kapot);
    }

    [TestMethod]
    public async Task Een_304_zonder_datum_geeft_geen_nieuwe_klokmeting()
    {
        var aantal = 0;
        var stub = new Stub(_ => ++aantal == 1
            ? Json(HttpStatusCode.OK, Gegevens(), "\"a\"", Bron)
            : new HttpResponseMessage(HttpStatusCode.NotModified));
        var client = Maak(stub);

        await client.AgendaAsync(Vraag, CancellationToken.None);
        var herhaald = await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Ok, herhaald.Uitkomst);
        Assert.IsNull(herhaald.ServerTijd, "Het oude moment van de server mag niet als nieuwe meting gelden.");
    }

    [TestMethod]
    public async Task Na_een_weigering_vergeet_de_client_de_eerdere_antwoorden()
    {
        var aantal = 0;
        var stub = new Stub(_ => ++aantal switch
        {
            1 => Json(HttpStatusCode.OK, Gegevens(), "\"a\"", Bron),
            2 => Json(HttpStatusCode.Forbidden, new { Melding = "Geen rol." }),
            _ => Json(HttpStatusCode.OK, Gegevens(), "\"a\"", Bron),
        });
        var client = Maak(stub);

        await client.AgendaAsync(Vraag, CancellationToken.None);
        await client.AgendaAsync(Vraag, CancellationToken.None);
        await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.IsFalse(stub.Verzoeken[2].Headers.Contains("If-None-Match"), "Na een weigering begint de client opnieuw, zonder de oude etag.");
    }

    [TestMethod]
    public async Task Een_antwoord_dat_geen_json_is_geeft_een_fout_en_geen_crash()
    {
        var stub = new Stub(_ => new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("<html>mislukt</html>", System.Text.Encoding.UTF8, "application/json") });

        var resultaat = await Maak(stub).AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Fout, resultaat.Uitkomst);
        Assert.IsNull(resultaat.Antwoord);
    }

    private sealed class HangStub : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            await Task.Delay(Timeout.Infinite, cancellationToken);
            return new HttpResponseMessage(HttpStatusCode.OK);
        }
    }

    [TestMethod]
    public async Task Een_vraag_die_te_lang_duurt_is_mislukt_en_houdt_de_pagina_niet_vast()
    {
        var client = new RiseClient(new HttpClient(new HangStub()) { BaseAddress = new Uri("http://localhost/") })
        {
            Tijdslimiet = TimeSpan.FromMilliseconds(50),
        };

        var resultaat = await client.AgendaAsync(Vraag, CancellationToken.None);

        Assert.AreEqual(AgendaUitkomst.Fout, resultaat.Uitkomst);
        StringAssert.Contains(resultaat.Melding!, "niet bereikbaar");
    }

    [TestMethod]
    public async Task Annuleren_door_de_pagina_is_geen_fout_maar_een_annulering()
    {
        var client = new RiseClient(new HttpClient(new HangStub()) { BaseAddress = new Uri("http://localhost/") });
        using var annuleren = new CancellationTokenSource();
        var vraag = client.AgendaAsync(Vraag, annuleren.Token);

        await annuleren.CancelAsync();

        await Assert.ThrowsAsync<OperationCanceledException>(() => vraag);
    }

    private sealed class FoutenStub : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            throw new HttpRequestException("De verbinding is verbroken.");
    }
}
