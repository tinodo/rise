using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Api.Tests;

[TestClass]
public sealed class RiseApiTests
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 11, 2, 40, TimeSpan.FromHours(1));

    private static (RiseApi Api, TestBron Bron, TestTijd Tijd) Maak(EngineFeed? feed, int verzoekenPerMinuut = 120)
    {
        var bron = new TestBron(feed);
        var tijd = new TestTijd(Nu);
        return (new RiseApi(bron, tijd, new ApiOpties { VerzoekenPerMinuut = verzoekenPerMinuut }), bron, tijd);
    }

    private static MeldingCode Code(ApiAntwoord antwoord) => ((MeldingDto)antwoord.Body!).Code;

    [TestMethod]
    public async Task Zonder_gebruiker_is_het_antwoord_401_en_de_bron_wordt_niet_gelezen()
    {
        var (api, bron, _) = Maak(Voorbeeld.Feed());

        var antwoord = await api.AgendaAsync(Voorbeeld.Verzoek(null), CancellationToken.None);

        Assert.AreEqual(401, antwoord.Status);
        Assert.AreEqual(0, bron.Gelezen);
        Assert.AreEqual(MeldingCode.NietIngelogd, Code(antwoord));
    }

    [TestMethod]
    [DataRow("")]
    [DataRow(Rollen.Examenleider)]
    [DataRow(Rollen.Examenregisseur)]
    [DataRow(Rollen.Examenleider + "," + Rollen.Examenregisseur)]
    public async Task Zonder_een_rol_met_het_recht_is_het_antwoord_403_en_de_bron_wordt_niet_gelezen(string rollen)
    {
        var (api, bron, _) = Maak(Voorbeeld.Feed());
        var gebruiker = Voorbeeld.Gebruiker(rollen.Split(',', StringSplitOptions.RemoveEmptyEntries));

        var antwoord = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);

        Assert.AreEqual(403, antwoord.Status);
        Assert.AreEqual(0, bron.Gelezen);
        Assert.AreEqual(MeldingCode.GeenRol, Code(antwoord));
    }

    [TestMethod]
    [DataRow(Rollen.Platformbeheerder)]
    [DataRow(Rollen.Toetscoordinator)]
    public async Task De_capaciteitsrollen_mogen_de_agenda_lezen(string rol)
    {
        var (api, _, _) = Maak(Voorbeeld.Feed());

        var antwoord = await api.AgendaAsync(Voorbeeld.Verzoek(Voorbeeld.Gebruiker(rol)), CancellationToken.None);

        Assert.AreEqual(200, antwoord.Status);
        var inhoud = (AgendaAntwoordDto)antwoord.Body!;
        Assert.IsTrue(inhoud.Bekend);
        Assert.AreEqual(882, inhoud.Agenda!.Vraag);
        Assert.AreEqual(720, inhoud.Agenda.AanbodBewezen);
    }

    [TestMethod]
    public async Task De_snelheidsbegrenzing_gaat_voor_het_beleid_en_geldt_per_beller()
    {
        var (api, bron, _) = Maak(Voorbeeld.Feed(), verzoekenPerMinuut: 2);

        await api.AgendaAsync(Voorbeeld.Verzoek(null), CancellationToken.None);
        await api.AgendaAsync(Voorbeeld.Verzoek(null), CancellationToken.None);
        var derde = await api.AgendaAsync(Voorbeeld.Verzoek(null), CancellationToken.None);
        var andereBeller = await api.AgendaAsync(Voorbeeld.Verzoek(null, client: "client-2"), CancellationToken.None);

        Assert.AreEqual(429, derde.Status);
        Assert.AreEqual(MeldingCode.TeVeelVerzoeken, Code(derde));
        Assert.IsTrue(int.Parse(derde.Koppen!["Retry-After"], System.Globalization.CultureInfo.InvariantCulture) >= 1);
        Assert.AreEqual(401, andereBeller.Status);
        Assert.AreEqual(0, bron.Gelezen);
    }

    [TestMethod]
    public async Task Na_een_minuut_mag_de_beller_weer()
    {
        var (api, _, tijd) = Maak(Voorbeeld.Feed(), verzoekenPerMinuut: 1);
        var gebruiker = Voorbeeld.Gebruiker(Rollen.Toetscoordinator);

        await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);
        var teSnel = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);
        tijd.Verstrijk(TimeSpan.FromSeconds(61));
        var weer = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);

        Assert.AreEqual(429, teSnel.Status);
        Assert.AreEqual(200, weer.Status);
    }

    [TestMethod]
    public async Task Zonder_gegevens_van_de_engine_is_het_antwoord_503()
    {
        var (api, _, _) = Maak(null);

        var antwoord = await api.AgendaAsync(Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Platformbeheerder)), CancellationToken.None);

        Assert.AreEqual(503, antwoord.Status);
        Assert.AreEqual(MeldingCode.GeenGegevens, Code(antwoord));
    }

    [TestMethod]
    public async Task Een_onbekende_schemaversie_geeft_onbekend_en_geen_getal()
    {
        var (api, _, _) = Maak(Voorbeeld.FeedVersie2());
        var gebruiker = Voorbeeld.Gebruiker(Rollen.Platformbeheerder);

        var agenda = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);
        var verwachtingen = await api.VerwachtingenAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);

        Assert.AreEqual(200, agenda.Status);
        var inhoud = (AgendaAntwoordDto)agenda.Body!;
        Assert.IsFalse(inhoud.Bekend);
        Assert.IsNull(inhoud.Agenda);
        Assert.AreEqual(OnbekendReden.SchemaversieOnbekend, inhoud.Reden);
        Assert.AreEqual(2, inhoud.SchemaVersie);
        Assert.AreEqual(0, ((IReadOnlyCollection<VerwachtingDto>)verwachtingen.Body!).Count);
    }

    [TestMethod]
    public async Task Dezelfde_vraag_bij_dezelfde_feed_geeft_304_en_een_nieuwe_feed_geeft_200()
    {
        var feed = Voorbeeld.Feed();
        var (api, bron, _) = Maak(feed);
        var gebruiker = Voorbeeld.Gebruiker(Rollen.Toetscoordinator);

        var eerste = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);
        var herhaald = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker, ifNoneMatch: eerste.ETag), CancellationToken.None);
        bron.Feed = feed with { GeneratedAt = feed.GeneratedAt.AddSeconds(30) };
        var nieuwer = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker, ifNoneMatch: eerste.ETag), CancellationToken.None);

        Assert.AreEqual(200, eerste.Status);
        Assert.IsNotNull(eerste.ETag);
        Assert.AreEqual(304, herhaald.Status);
        Assert.IsNull(herhaald.Body);
        Assert.AreEqual(eerste.ETag, herhaald.ETag);
        Assert.AreEqual(200, nieuwer.Status);
        Assert.AreNotEqual(eerste.ETag, nieuwer.ETag);
    }

    [TestMethod]
    public async Task Een_andere_inhoud_met_hetzelfde_bronmoment_geeft_geen_304()
    {
        var feed = Voorbeeld.Feed();
        var (api, bron, _) = Maak(feed);
        var gebruiker = Voorbeeld.Gebruiker(Rollen.Toetscoordinator);
        var eerste = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker), CancellationToken.None);

        // Zelfde bronmoment, ander bewijs: de getallen veranderen en de validator dus ook.
        bron.Feed = feed with { Networks = [.. feed.Networks.Select(n => n.Naam == "Noord" ? n with { BewijsGeldig = false } : n)] };
        var daarna = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker, ifNoneMatch: eerste.ETag), CancellationToken.None);

        Assert.AreEqual(200, daarna.Status);
        Assert.AreNotEqual(eerste.ETag, daarna.ETag);
        Assert.AreEqual(380, ((AgendaAntwoordDto)daarna.Body!).Agenda!.AanbodBewezen);
    }

    [TestMethod]
    public async Task Een_andere_vraag_heeft_een_andere_etag()
    {
        var (api, _, _) = Maak(Voorbeeld.Feed());
        var gebruiker = Voorbeeld.Gebruiker(Rollen.Toetscoordinator);

        var zonderGpu = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker, query: [("profiel", "zonder-gpu")]), CancellationToken.None);
        var metGpu = await api.AgendaAsync(Voorbeeld.Verzoek(gebruiker, ifNoneMatch: zonderGpu.ETag, query: [("profiel", "met-gpu")]), CancellationToken.None);

        Assert.AreEqual(200, metGpu.Status);
        Assert.AreNotEqual(zonderGpu.ETag, metGpu.ETag);
    }

    [TestMethod]
    [DataRow("dag", "14-01-2027")]
    [DataRow("van", "9")]
    [DataRow("van", "09:30")]
    [DataRow("tot", "12u")]
    [DataRow("tot", "11:30")]
    [DataRow("profiel", "alle")]
    public async Task Een_vraag_die_niet_klopt_geeft_400(string naam, string waarde)
    {
        var (api, _, _) = Maak(Voorbeeld.Feed());

        var antwoord = await api.AgendaAsync(
            Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Toetscoordinator), query: [(naam, waarde)]),
            CancellationToken.None);

        Assert.AreEqual(400, antwoord.Status);
        Assert.AreEqual(MeldingCode.VraagOnjuist, Code(antwoord));
    }

    [TestMethod]
    public async Task Een_venster_dat_niet_na_het_begin_eindigt_geeft_400()
    {
        var (api, _, _) = Maak(Voorbeeld.Feed());

        var antwoord = await api.AgendaAsync(
            Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Toetscoordinator), query: [("van", "12:00"), ("tot", "09:00")]),
            CancellationToken.None);

        Assert.AreEqual(400, antwoord.Status);
        Assert.AreEqual(MeldingCode.VraagOnjuist, Code(antwoord));
    }

    [TestMethod]
    public async Task Een_feed_zonder_examens_is_geen_slechte_vraag_maar_toont_de_dag_van_het_bronmoment()
    {
        var feed = Voorbeeld.Feed() with { Exams = [] };
        var (api, _, _) = Maak(feed);

        var antwoord = await api.AgendaAsync(Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Toetscoordinator)), CancellationToken.None);

        Assert.AreEqual(200, antwoord.Status);
        var agenda = ((AgendaAntwoordDto)antwoord.Body!).Agenda!;
        Assert.AreEqual(new DateOnly(2026, 12, 31), agenda.Dag);
        Assert.AreEqual(0, agenda.Vraag);
        Assert.AreEqual(720, agenda.AanbodBewezen);
    }

    [TestMethod]
    public async Task Zonder_dag_in_de_vraag_geldt_de_eerste_examendag_van_de_feed()
    {
        var (api, _, _) = Maak(Voorbeeld.Feed());

        var antwoord = await api.AgendaAsync(Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Toetscoordinator)), CancellationToken.None);

        Assert.AreEqual(new DateOnly(2027, 1, 14), ((AgendaAntwoordDto)antwoord.Body!).Agenda!.Dag);
    }

    [TestMethod]
    public async Task Verwachtingen_van_verse_gegevens_hebben_een_uitkomst_per_examen_in_volgorde_van_begin()
    {
        var feed = Voorbeeld.Feed() with { GeneratedAt = Nu.AddSeconds(-20) };
        var (api, _, _) = Maak(feed);

        var antwoord = await api.VerwachtingenAsync(Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Toetscoordinator)), CancellationToken.None);

        var lijst = ((IReadOnlyCollection<VerwachtingDto>)antwoord.Body!).ToList();
        CollectionAssert.AreEqual(
            new[] { "Biologie", "Natuurkunde 2", "Statistiek 1", "Technisch Tekenen", "Wiskunde B", "Scheikunde 1" },
            lijst.Select(v => v.Naam).ToArray());
        Assert.AreEqual(StatusTaal.OpDoel, lijst.Single(v => v.Naam == "Wiskunde B").Status);
        var tekenen = lijst.Single(v => v.Naam == "Technisch Tekenen");
        Assert.AreEqual(StatusTaal.OnderDoel, tekenen.Status);
        Assert.AreEqual(0.914, tekenen.Kans);
        Assert.AreEqual(0.995, tekenen.Doel);
        Assert.AreEqual(0.022, tekenen.Vulling!.Value, 0.001);
        Assert.AreEqual(0.434, tekenen.DoelVulling, 0.001);
        Assert.IsTrue(tekenen.Raming);
        Assert.AreEqual(StatusTaal.NietGekwalificeerd, lijst.Single(v => v.Naam == "Statistiek 1").Status);
        Assert.AreEqual(StatusTaal.Onbekend, lijst.Single(v => v.Naam == "Scheikunde 1").Status);
        Assert.IsNull(lijst.Single(v => v.Naam == "Statistiek 1").Kans);
    }

    [TestMethod]
    public async Task Verwachtingen_van_verouderde_gegevens_zijn_onbekend_zonder_getal()
    {
        var feed = Voorbeeld.Feed() with { GeneratedAt = Nu.AddSeconds(-121) };
        var (api, _, _) = Maak(feed);

        var antwoord = await api.VerwachtingenAsync(Voorbeeld.Verzoek(Voorbeeld.Gebruiker(Rollen.Toetscoordinator)), CancellationToken.None);

        var lijst = (IReadOnlyCollection<VerwachtingDto>)antwoord.Body!;
        Assert.IsTrue(lijst.Count > 0);
        Assert.IsTrue(lijst.All(v => v.Status == StatusTaal.Onbekend && v.Kans is null && v.Vulling is null));
    }

    [TestMethod]
    public async Task De_gezondheid_is_anoniem_en_noemt_alleen_een_code_over_de_bron()
    {
        var (api, _, _) = Maak(Voorbeeld.Feed());

        var antwoord = await api.GezondheidAsync(Voorbeeld.Verzoek(null), CancellationToken.None);

        Assert.AreEqual(200, antwoord.Status);
        Assert.AreEqual(GezondheidStatus.Ok, ((HealthDto)antwoord.Body!).Status);
        Assert.AreEqual("{\"status\":\"Ok\"}", System.Text.Json.JsonSerializer.Serialize(antwoord.Body, RiseJson.Opties), "Geen schemaversie of tijdstip voor wie niet is aangemeld.");
    }

    [TestMethod]
    [DataRow(-121, GezondheidStatus.Verouderd)]
    [DataRow(-119, GezondheidStatus.Ok)]
    public async Task De_gezondheid_meldt_verouderd_als_de_feed_ouder_is_dan_de_grens(int seconden, GezondheidStatus verwacht)
    {
        var feed = Voorbeeld.Feed() with { GeneratedAt = Nu.AddSeconds(seconden) };
        var (api, _, _) = Maak(feed);

        var antwoord = await api.GezondheidAsync(Voorbeeld.Verzoek(null), CancellationToken.None);

        Assert.AreEqual(verwacht, ((HealthDto)antwoord.Body!).Status);
    }

    [TestMethod]
    public async Task De_gezondheid_meldt_een_onbekende_schemaversie_zonder_het_nummer_te_noemen()
    {
        var (api, _, _) = Maak(Voorbeeld.FeedVersie2());

        var antwoord = await api.GezondheidAsync(Voorbeeld.Verzoek(null), CancellationToken.None);

        Assert.AreEqual(GezondheidStatus.SchemaversieOnbekend, ((HealthDto)antwoord.Body!).Status);
    }

    [TestMethod]
    public void Verlopen_vensters_van_de_snelheidsbegrenzing_worden_opgeruimd_zodat_het_geheugen_niet_groeit()
    {
        var tijd = new TestTijd(Nu);
        var begrenzer = new SnelheidsBegrenzer(10, TimeSpan.FromMinutes(1), tijd);
        for (var i = 0; i < 1500; i++)
        {
            begrenzer.WachtSeconden($"client-{i}");
        }

        Assert.AreEqual(1500, begrenzer.AantalSleutels);

        tijd.Verstrijk(TimeSpan.FromSeconds(61));
        begrenzer.WachtSeconden("nieuw");

        Assert.AreEqual(1, begrenzer.AantalSleutels);
    }

    [TestMethod]
    public async Task Zonder_bron_meldt_de_gezondheid_geen_bron()
    {
        var (api, _, _) = Maak(null);

        var antwoord = await api.GezondheidAsync(Voorbeeld.Verzoek(null), CancellationToken.None);

        Assert.AreEqual(200, antwoord.Status);
        Assert.AreEqual(GezondheidStatus.GeenBron, ((HealthDto)antwoord.Body!).Status);
    }
}
