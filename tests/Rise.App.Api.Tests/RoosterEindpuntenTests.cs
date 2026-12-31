using System.Text.Json;
using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Demo;

namespace Rise.App.Api.Tests;

/// <summary>De rooster-eindpunten op de voorbeeldwereld: rechten, lezen met ETag, opdrachten en import.</summary>
[TestClass]
public sealed class RoosterEindpuntenTests
{
    private const string WiskundeB = "e-wiskunde-b";

    internal static RiseApi Maak(bool tijdreizen = true)
    {
        var tijd = new TestTijd(new DateTimeOffset(2026, 12, 31, 9, 20, 0, TimeSpan.Zero));
        var wereld = new DemoWereld();
        var klok = new DemoKlok(tijd);
        return new RiseApi(
            new DemoFeedBron(wereld, klok, tijd),
            tijd,
            new ApiOpties { TijdreizenToegestaan = tijdreizen },
            klok,
            new DemoRooster(wereld),
            new DemoSchil(wereld),
            new DemoCapaciteit(wereld),
            new DemoRegie(wereld),
            new DemoAtelier(wereld),
            new DemoMijnExamen(wereld),
            new DemoInzicht(wereld),
            new DemoBeheer(wereld));
    }

    internal static ApiVerzoek Lees(string pad, string rol = Rollen.Platformbeheerder, string? etag = null, params (string Naam, string Waarde)[] query) =>
        new(pad, query.ToDictionary(q => q.Naam, q => q.Waarde, StringComparer.OrdinalIgnoreCase), etag, Voorbeeld.Gebruiker(rol), "test");

    internal static ApiVerzoek Stuur(string pad, object inhoud, string rol = Rollen.Platformbeheerder) =>
        Lees(pad, rol) with
        {
            Methode = "POST",
            Inhoud = JsonSerializer.Serialize(inhoud, RiseJson.Opties),
            InhoudType = "application/json; charset=utf-8",
            RiseKop = "1",
        };

    internal static async Task<T> Ok<T>(RiseApi api, ApiVerzoek verzoek)
    {
        var antwoord = await api.VerwerkAsync(verzoek, CancellationToken.None);
        Assert.AreEqual(200, antwoord.Status, JsonSerializer.Serialize(antwoord.Body, RiseJson.Opties));
        return (T)antwoord.Body!;
    }

    [TestMethod]
    public async Task Annuleren_mag_de_examenleider_niet_en_de_toetscoordinator_wel()
    {
        var api = Maak();
        var opdracht = new RoosterActieDto(ActieSoort.Annuleren, WiskundeB);

        var geweigerd = await api.VerwerkAsync(Stuur("/api/rooster/actie", opdracht, Rollen.Examenleider), CancellationToken.None);
        var daarvoor = await Ok<ExamenDetailDto>(api, Lees($"/api/rooster/examen/{WiskundeB}"));
        await Ok<UitkomstDto>(api, Stuur("/api/rooster/actie", opdracht, Rollen.Toetscoordinator));
        var daarna = await Ok<ExamenDetailDto>(api, Lees($"/api/rooster/examen/{WiskundeB}"));

        Assert.AreEqual(403, geweigerd.Status);
        Assert.AreNotEqual(ExamenFase.Geannuleerd, daarvoor.Kaart.Fase);
        Assert.AreEqual(ExamenFase.Geannuleerd, daarna.Kaart.Fase);
    }

    [TestMethod]
    public async Task Een_examen_waaraan_niets_veranderde_houdt_precies_zijn_kans()
    {
        var api = Maak();

        var examen = await Ok<ExamenDetailDto>(api, Lees("/api/rooster/examen/e-natuurkunde-2"));

        Assert.AreEqual(0.995, examen.Kaart.Verwachting.Kans);
        Assert.AreEqual(StatusTaal.OpDoel, examen.Kaart.Verwachting.Status);
    }

    [TestMethod]
    public async Task Een_opdracht_zonder_de_eigen_kop_wordt_niet_uitgevoerd()
    {
        var api = Maak();
        var zonderKop = Stuur("/api/rooster/actie", new RoosterActieDto(ActieSoort.Annuleren, WiskundeB)) with { RiseKop = null };

        var antwoord = await api.VerwerkAsync(zonderKop, CancellationToken.None);
        var examen = await Ok<ExamenDetailDto>(api, Lees($"/api/rooster/examen/{WiskundeB}"));

        Assert.AreEqual(400, antwoord.Status);
        Assert.AreNotEqual(ExamenFase.Geannuleerd, examen.Kaart.Fase);
    }

    [TestMethod]
    public async Task Het_overzicht_zegt_wanneer_het_is_berekend_en_antwoordt_304_als_er_niets_veranderde()
    {
        var api = Maak();

        var eerste = await api.VerwerkAsync(Lees("/api/rooster", query: ("week", "2")), CancellationToken.None);
        var tweede = await api.VerwerkAsync(Lees("/api/rooster", etag: eerste.ETag, query: ("week", "2")), CancellationToken.None);
        var onbekend = await api.VerwerkAsync(Lees("/api/rooster", query: ("week", "54")), CancellationToken.None);

        Assert.AreEqual(200, eerste.Status);
        Assert.AreEqual(2, ((RoosterOverzichtDto)eerste.Body!).Week);
        Assert.AreEqual("2026-12-31T10:20:00+01:00", eerste.Koppen![RiseApi.NuKop]);
        Assert.AreEqual(304, tweede.Status);
        Assert.AreEqual(400, onbekend.Status);
    }

    [TestMethod]
    [DataRow(true, "2027-01-04T08:00:00+01:00")]
    [DataRow(false, "2026-12-31T10:20:00+01:00")]
    public async Task Een_ander_moment_vragen_werkt_alleen_als_tijdreizen_aanstaat(bool aan, string verwacht)
    {
        var api = Maak(aan);

        var antwoord = await api.VerwerkAsync(
            Lees("/api/rooster/keuzes", query: ("op", "2027-01-04T08:00:00+01:00")), CancellationToken.None);

        Assert.AreEqual(200, antwoord.Status);
        Assert.AreEqual(verwacht, antwoord.Koppen![RiseApi.NuKop]);
    }

    [TestMethod]
    public async Task Wat_als_zegt_niet_beter_of_slechter_zonder_berekende_kans()
    {
        var api = Maak();

        var watAls = await Ok<WatAlsDto>(api, Lees("/api/rooster/watals", query: [("examen", WiskundeB), ("minuten", "30")]));
        var effecten = watAls.Effecten.ToDictionary(e => e.ExamenId, e => e.Effect);

        Assert.AreEqual(EffectSoort.Beter, effecten[WiskundeB]);
        Assert.AreEqual(EffectSoort.Onbekend, effecten["e-statistiek-1"]);
    }

    [TestMethod]
    public async Task Importeren_maakt_alleen_van_de_goede_regels_een_concept()
    {
        var api = Maak();
        const string tekst = "Examen\tDatum\tStart\tDuur\tAantal\tProfiel\n"
            + "Proefexamen\t20-01-2027\t09:00\t2:00\t40\tBasis Windows 11\n"
            + "Kunstgeschiedenis\t20-01-2027\t09:00\t2:00\t40\tOnbekend profiel\n";

        var voorbeeld = await Ok<ImportVoorbeeldDto>(api, Stuur("/api/rooster/import/voorbeeld", new ImportOpdrachtDto(tekst, false)));
        var alles = await api.VerwerkAsync(Stuur("/api/rooster/import", new ImportOpdrachtDto(tekst, false)), CancellationToken.None);
        await Ok<UitkomstDto>(api, Stuur("/api/rooster/import", new ImportOpdrachtDto(tekst, true)));
        var week = await Ok<RoosterOverzichtDto>(api, Lees("/api/rooster", query: ("week", "3")));

        CollectionAssert.AreEqual(new[] { false, true }, voorbeeld.Regels.Select(r => r.Fout).ToArray());
        Assert.AreEqual(409, alles.Status);
        var nieuw = week.Examens.Single();
        Assert.AreEqual("Proefexamen", nieuw.Naam);
        Assert.AreEqual(ExamenFase.Concept, nieuw.Fase);
    }

    [TestMethod]
    public async Task Publiceren_zet_een_concept_in_de_planning_en_daarna_kan_het_niet_nog_eens()
    {
        var api = Maak();
        const string tekst = "Examen\tDatum\tStart\tDuur\tAantal\tProfiel\n"
            + "Proefexamen\t20-01-2027\t09:00\t2:00\t40\tBasis Windows 11\n";
        await Ok<UitkomstDto>(api, Stuur("/api/rooster/import", new ImportOpdrachtDto(tekst, false)));
        var concept = (await Ok<RoosterOverzichtDto>(api, Lees("/api/rooster", query: ("week", "3")))).Examens.Single();
        var publiceren = Stuur("/api/rooster/actie", new RoosterActieDto(ActieSoort.Publiceren, concept.Id), Rollen.Examenleider);

        await Ok<UitkomstDto>(api, publiceren);
        var daarna = await Ok<ExamenDetailDto>(api, Lees($"/api/rooster/examen/{concept.Id}"));
        var nogEens = await api.VerwerkAsync(publiceren, CancellationToken.None);

        Assert.AreNotEqual(ExamenFase.Concept, daarna.Kaart.Fase);
        Assert.AreEqual(409, nogEens.Status);
    }
}
