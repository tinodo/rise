using System.Globalization;
using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Demo;
using static Rise.App.Api.Tests.RoosterEindpuntenTests;

namespace Rise.App.Api.Tests;

/// <summary>De eindpunten van de Regiekamer op de voorbeeldwereld: rechten, keuzes, plekken, hulp en zoeken.</summary>
[TestClass]
public sealed class RegieEindpuntenTests
{
    private const string WiskundeB = "e-wiskunde-b";
    private const string Biologie = "e-biologie";
    private const string Tekort = "B-0112";
    private const string Incident = "C-0114";
    private const string Tekortmoment = "2027-01-12T08:41:00+01:00";
    private const string Incidentmoment = "2027-01-14T09:21:00+01:00";

    [TestMethod]
    [DataRow(Rollen.Surveillant, "/api/regie/nu", 403)]
    [DataRow(Rollen.Surveillant, "/api/regie/groep", 200)]
    [DataRow(Rollen.Servicedesk, "/api/regie/zoeken", 200)]
    [DataRow(Rollen.Servicedesk, "/api/regie/nu", 403)]
    [DataRow(Rollen.Examenleider, "/api/regie/nu", 200)]
    [DataRow(Rollen.Examenleider, "/api/regie/zoeken", 403)]
    [DataRow(Rollen.Toetscoordinator, "/api/regie/groep", 403)]
    public async Task Elke_rol_ziet_alleen_zijn_eigen_schermen(string rol, string pad, int status)
    {
        var antwoord = await Maak().VerwerkAsync(Op(Lees(pad, rol), Incidentmoment), CancellationToken.None);

        Assert.AreEqual(status, antwoord.Status);
    }

    [TestMethod]
    public async Task Zonder_lopend_examen_staat_er_wanneer_het_eerstvolgende_is()
    {
        var api = Maak();

        var nu = await Ok<RegieNuDto>(api, Lees("/api/regie/nu"));
        var besluit = await Ok<RegieBesluitenDto>(api, Lees("/api/regie/besluit"));

        Assert.AreEqual(0, nu.Examens.Count);
        Assert.AreEqual(0, nu.Besluiten.Count);
        Assert.IsNotNull(nu.EerstvolgendeDag);
        Assert.IsTrue(nu.Voorbeeldmomenten.Count > 0);
        Assert.IsNull(besluit.Besluit);
    }

    [TestMethod]
    public async Task Een_tekort_wordt_een_keer_besloten_en_daarna_komt_het_zaalbericht_bij_de_surveillant()
    {
        var api = Maak();
        var keuze = new BesluitKeuzeDto(Tekort, BesluitOptie.ReserveInzetten);

        var voor = await Haal<RegieNuDto>(api, "/api/regie/nu", Tekortmoment);
        await Gedaan(api, "/api/regie/besluit", keuze, Tekortmoment);
        var nogmaals = await Doe(api, "/api/regie/besluit", keuze, Tekortmoment);
        var besluit = (await Haal<RegieBesluitenDto>(api, "/api/regie/besluit", Tekortmoment)).Besluit!;
        await Gedaan(api, "/api/regie/besluit/zaalbericht", new ZaalberichtOpdrachtDto(Tekort), Tekortmoment);
        var zaal = await Haal<RegieGroepStandDto>(
            api, "/api/regie/groep", Tekortmoment, Rollen.Surveillant, ("examen", Biologie), ("groep", "A1.14"));
        var later = (await Haal<RegieBesluitenDto>(api, "/api/regie/besluit", "2027-01-12T08:55:00+01:00")).Besluit!;

        Assert.AreEqual(Tekort, voor.Besluiten.Single().Id);
        Geweigerd(nogmaals, BerichtSoort.RegelAlGekozen);
        Assert.AreEqual(BesluitOptie.ReserveInzetten, besluit.Gekozen);
        Assert.IsNotNull(zaal.Groep!.Zaalbericht);
        Assert.IsNotNull(later.Groepen.Single(g => g.Groep == "A1.14").BewezenOm);
    }

    [TestMethod]
    public async Task Een_incident_wordt_een_keer_gekozen_en_de_plekken_komen_terug()
    {
        var api = Maak();
        var keuze = new IncidentKeuzeDto(Incident, IncidentOptie.PlekkenVervangen);

        var voor = await Haal<RegieZaalDto>(api, "/api/regie/zaal", Incidentmoment, query: ("examen", WiskundeB));
        await Gedaan(api, "/api/regie/incident", keuze, Incidentmoment);
        var nogmaals = await Doe(api, "/api/regie/incident", keuze, Incidentmoment);
        var na = await Lijst(api, "2027-01-14T09:30:00+01:00");

        Assert.AreEqual(14, voor.Incident!.Plekken);
        Assert.AreEqual(3, voor.Incident.Opties.Count);
        Geweigerd(nogmaals, BerichtSoort.RegelAlGekozen);
        Assert.IsFalse(na.Any(p => p.Punt == PlekPunt.ToepassingStartNiet));
    }

    [TestMethod]
    public async Task Een_plek_wordt_vervangen_en_is_na_vijf_minuten_weer_in_gebruik()
    {
        var api = Maak();
        var opdracht = new VervangOpdrachtDto(WiskundeB, "A-052", RedenCode.StudentMeldtProbleem);

        await Gedaan(api, "/api/regie/plek/vervangen", opdracht, Incidentmoment, Rollen.Servicedesk);
        var nogmaals = await Doe(api, "/api/regie/plek/vervangen", opdracht, Incidentmoment);
        var onbekend = await Doe(api, "/api/regie/plek/vervangen", opdracht with { Plek = "Z-999" }, Incidentmoment);
        var bezig = (await Lijst(api, Incidentmoment)).Single(p => p.Code == "A-052");
        var klaar = (await Lijst(api, "2027-01-14T09:27:00+01:00")).Single(p => p.Code == "A-052");

        Geweigerd(nogmaals, BerichtSoort.RegelAlVervangen);
        Geweigerd(onbekend, BerichtSoort.RegelPlekOnbekend);
        Assert.AreEqual(PlekPunt.WordtVervangen, bezig.Punt);
        Assert.AreEqual(PlekToestand.Bezig, klaar.Toestand);
    }

    [TestMethod]
    [DataRow(0)]
    [DataRow(61)]
    public async Task Verlengen_buiten_de_grenzen_wordt_geweigerd(int minuten)
    {
        var antwoord = await Doe(
            Maak(), "/api/regie/plek/verlengen", new VerlengOpdrachtDto(WiskundeB, "A-031", minuten, RedenCode.VerzoekVanStudent), Incidentmoment);

        Geweigerd(antwoord, BerichtSoort.RegelMinuten);
    }

    [TestMethod]
    public async Task Verlengen_verschuift_alleen_het_einde_van_die_plek()
    {
        var api = Maak();
        var voor = await Lijst(api, Incidentmoment);

        await Gedaan(api, "/api/regie/plek/verlengen", new VerlengOpdrachtDto(WiskundeB, "A-031", 30, RedenCode.VerzoekVanStudent), Incidentmoment);
        var na = await Lijst(api, Incidentmoment);

        Assert.AreEqual(Einde(voor, "A-031").AddMinutes(30), Einde(na, "A-031"));
        Assert.AreEqual(Einde(voor, "A-052"), Einde(na, "A-052"));
    }

    [TestMethod]
    public async Task De_servicedesk_stelt_verlengen_voor_maar_verlengt_en_beslist_niet()
    {
        var api = Maak();
        var verleng = new VerlengOpdrachtDto(WiskundeB, "A-031", 15, RedenCode.VerzoekVanStudent);

        var zelf = await Doe(api, "/api/regie/plek/verlengen", verleng, Incidentmoment, Rollen.Servicedesk);
        var besluit = await Doe(
            api, "/api/regie/incident", new IncidentKeuzeDto(Incident, IncidentOptie.PlekkenVervangen), Incidentmoment, Rollen.Servicedesk);
        await Gedaan(api, "/api/regie/plek/verlengvoorstel", verleng, Incidentmoment, Rollen.Servicedesk);
        var voorstel = (await Haal<RegieNuDto>(api, "/api/regie/nu", Incidentmoment)).Voorstellen.Single();
        await Gedaan(api, "/api/regie/plek/voorstel/toekennen", new VoorstelToekennenDto(voorstel.Id), Incidentmoment, Rollen.Examenleider);
        var nogmaals = await Doe(api, "/api/regie/plek/voorstel/toekennen", new VoorstelToekennenDto(voorstel.Id), Incidentmoment);
        var daarna = await Haal<RegieNuDto>(api, "/api/regie/nu", Incidentmoment);

        Assert.AreEqual(403, zelf.Status);
        Assert.AreEqual(403, besluit.Status);
        Geweigerd(nogmaals, BerichtSoort.RegelAlGekozen);
        Assert.AreEqual(0, daarna.Voorstellen.Count);
    }

    [TestMethod]
    public async Task Een_hulpvraag_uit_de_zaal_komt_bij_de_regie_en_krijgt_gezien()
    {
        var api = Maak();
        var zaal = (await Haal<RegieGroepStandDto>(
            api, "/api/regie/groep", Incidentmoment, Rollen.Surveillant, ("examen", WiskundeB))).Groep!;

        var buiten = await Doe(api, "/api/regie/hulp", new HulpOpdrachtDto(WiskundeB, zaal.Groep, "Z-999"), Incidentmoment, Rollen.Surveillant);
        var vraag = await Gedaan(
            api, "/api/regie/hulp", new HulpOpdrachtDto(WiskundeB, zaal.Groep, zaal.Stoelen[0].Code), Incidentmoment, Rollen.Surveillant);
        var open = (await Haal<RegieNuDto>(api, "/api/regie/nu", Incidentmoment)).Hulpvragen.Single();
        await Gedaan(api, "/api/regie/hulp/gezien", new GezienOpdrachtDto(vraag.Id!), Incidentmoment);
        var gezien = (await Haal<RegieNuDto>(api, "/api/regie/nu", Incidentmoment)).Hulpvragen.Single();

        Geweigerd(buiten, BerichtSoort.RegelPlekOnbekend);
        Assert.IsNull(open.GezienOp);
        Assert.IsNotNull(gezien.GezienOp);
    }

    [TestMethod]
    public async Task Zoeken_en_de_identiteit_tonen_staan_in_het_logboek()
    {
        var api = Maak();

        var onjuist = await Doe(api, "/api/regie/zoeken", new ZoekOpdrachtDto("abc", RedenCode.StudentMeldtProbleem), Incidentmoment, Rollen.Servicedesk);
        var gevonden = await Gedaan(
            api, "/api/regie/zoeken", new ZoekOpdrachtDto(" S1234567 ", RedenCode.StudentMeldtProbleem), Incidentmoment, Rollen.Servicedesk);
        var uitslag = (await Haal<RegieZoekenDto>(api, "/api/regie/zoeken", Incidentmoment, Rollen.Servicedesk, ("plek", gevonden.Id!))).Plek!;
        var identiteit = await Doe(
            api, "/api/regie/identiteit", new IdentiteitOpdrachtDto(uitslag.ExamenId, gevonden.Id!, RedenCode.StudentMeldtProbleem),
            Incidentmoment, Rollen.Servicedesk);
        var logboek = (await Haal<RegieZoekenDto>(api, "/api/regie/zoeken", Incidentmoment, Rollen.Servicedesk)).Vandaag;

        Geweigerd(onjuist, BerichtSoort.RegelZoekwaarde);
        Assert.AreEqual(200, identiteit.Status);
        CollectionAssert.AreEquivalent(
            new[] { ZoekHandeling.Gezocht, ZoekHandeling.IdentiteitGetoond },
            logboek.Select(r => r.Handeling).ToList());
    }

    [TestMethod]
    public async Task Zonder_geldige_reden_gebeurt_er_niets()
    {
        var api = Maak();
        const string Vervang = "/api/regie/plek/vervangen", Verleng = "/api/regie/plek/verlengen", Zoek = "/api/regie/zoeken";

        Assert.AreEqual(400, (await Doe(api, Vervang, new { examenId = WiskundeB, plek = "A-052" }, Incidentmoment)).Status);
        Assert.AreEqual(400, (await Doe(api, Verleng, new { examenId = WiskundeB, plek = "A-031", minuten = 10 }, Incidentmoment)).Status);
        Assert.AreEqual(400, (await Doe(api, Zoek, new { waarde = "S1234567" }, Incidentmoment)).Status);
        foreach (var (reden, subreden) in new (RedenCode, SubRedenCode?)[] { (RedenCode.Anders, null), (RedenCode.Incident, SubRedenCode.Controle) })
        {
            Geweigerd(await Doe(api, Vervang, new VervangOpdrachtDto(WiskundeB, "A-052", reden, subreden), Incidentmoment), BerichtSoort.RegelReden);
            Geweigerd(await Doe(api, Verleng, new VerlengOpdrachtDto(WiskundeB, "A-031", 10, reden, subreden), Incidentmoment), BerichtSoort.RegelReden);
            Geweigerd(await Doe(api, Zoek, new ZoekOpdrachtDto("S1234567", reden, subreden), Incidentmoment), BerichtSoort.RegelReden);
        }
    }

    [TestMethod]
    public async Task Een_reden_met_subcode_staat_in_het_zoeklogboek_en_in_de_audit()
    {
        var api = Maak();

        await Gedaan(
            api, "/api/regie/plek/verlengen", new VerlengOpdrachtDto(WiskundeB, "A-031", 10, RedenCode.Anders, SubRedenCode.Noodsituatie), Incidentmoment);
        var zoeklog = (await Haal<RegieZoekenDto>(api, "/api/regie/zoeken", Incidentmoment, Rollen.Servicedesk)).Vandaag;
        var audit = (await Haal<AuditDto>(api, "/api/inzicht/audit", Incidentmoment, Rollen.SecurityPrivacy)).Regels;

        var regel = zoeklog.Single();
        Assert.AreEqual((ZoekHandeling.Verlengd, RedenCode.Anders, SubRedenCode.Noodsituatie), (regel.Handeling, regel.Reden, regel.Subreden));
        Assert.AreEqual(1, audit.Count(r => r.Reden == RedenCode.Anders && r.Subreden == SubRedenCode.Noodsituatie));
    }

    [TestMethod]
    public async Task Een_reserveplek_heeft_geen_identiteit()
    {
        var api = Maak();
        var reserve = (await Lijst(api, Incidentmoment)).First(p => p.Groep == RegieGroepen.Reserve);

        var antwoord = await Doe(
            api, "/api/regie/identiteit", new IdentiteitOpdrachtDto(WiskundeB, reserve.Code, RedenCode.StudentMeldtProbleem), Incidentmoment);

        Assert.AreEqual(404, antwoord.Status);
    }

    [TestMethod]
    public async Task Onbekende_keuzes_en_voorstellen_zijn_niet_gevonden()
    {
        var api = Maak();

        var besluit = await Doe(api, "/api/regie/besluit", new BesluitKeuzeDto("B-9999", BesluitOptie.ReserveInzetten), Tekortmoment);
        var zaalbericht = await Doe(api, "/api/regie/besluit/zaalbericht", new ZaalberichtOpdrachtDto(Tekort), Tekortmoment);
        var voorstel = await Doe(api, "/api/regie/plek/voorstel/toekennen", new VoorstelToekennenDto("r-999"), Incidentmoment);
        var gezien = await Doe(api, "/api/regie/hulp/gezien", new GezienOpdrachtDto("r-999"), Incidentmoment);

        Assert.AreEqual(404, besluit.Status);
        Assert.AreEqual(404, zaalbericht.Status);
        Assert.AreEqual(404, voorstel.Status);
        Assert.AreEqual(404, gezien.Status);
    }

    [TestMethod]
    public async Task De_tellingen_van_nu_muur_en_examenmap_kloppen_met_elkaar()
    {
        var api = Maak();

        var nu = await Haal<RegieNuDto>(api, "/api/regie/nu", Incidentmoment);
        var muur = await Haal<RegieMuurDto>(api, "/api/regie/muur", Incidentmoment);
        var map = await Haal<RegieExamenmapDto>(api, "/api/regie/examenmap", Incidentmoment);

        Assert.IsTrue(nu.Examens.Count > 0);
        foreach (var examen in nu.Examens)
        {
            var telling = examen.Telling;
            Assert.AreEqual(examen.Plekken, telling.Bezig + telling.Klaar + telling.Aandacht + telling.Probleem + telling.NietKlaar, examen.Naam);
            Assert.AreEqual(examen.Plekken, map.Examens.Single(m => m.Id == examen.Id).Groepen.Sum(g => g.Plekken), examen.Naam);
        }

        Assert.AreEqual(new DateOnly(2027, 1, 14), map.Dag);
        Assert.AreEqual(nu.Examens.Sum(e => e.Telling.Probleem), muur.Probleem);
        Assert.AreEqual(nu.Uitzonderingen[0].Plek, muur.Eerste!.Plek);
    }

    [TestMethod]
    public async Task De_examenregisseur_bevestigt_de_examenmap_vanaf_T60_tot_het_einde_van_het_examen()
    {
        var api = Maak();
        const string Bevestig = "/api/regie/examenmap/bevestigen";
        const string Voor = "2027-01-14T07:59:00+01:00", Vanaf = "2027-01-14T08:00:00+01:00";
        var opdracht = new MapBevestigenDto(WiskundeB);

        Geweigerd(await Doe(api, Bevestig, opdracht, Voor), BerichtSoort.RegelExamenmapTeVroeg);
        Geweigerd(await Doe(api, Bevestig, opdracht, "2027-01-14T12:00:00+01:00"), BerichtSoort.RegelExamenmapVoorbij);
        Assert.AreEqual(403, (await Doe(api, Bevestig, opdracht, Vanaf, Rollen.Examenleider)).Status);
        Assert.AreEqual(404, (await Doe(api, Bevestig, new MapBevestigenDto("e-onbekend"), Vanaf)).Status);
        Assert.IsFalse((await Kaart(Voor)).KanBevestigen);
        Assert.IsTrue((await Kaart(Vanaf)).KanBevestigen);

        await Gedaan(api, Bevestig, opdracht, Vanaf);

        var bevestigd = await Kaart(Incidentmoment);
        Assert.AreEqual(DateTimeOffset.Parse(Vanaf, CultureInfo.InvariantCulture), bevestigd.BevestigdOm);
        Assert.IsNotNull(bevestigd.BevestigdDoor);
        Assert.IsFalse(bevestigd.KanBevestigen);
        Assert.IsNull((await Kaart(Voor)).BevestigdOm);
        Geweigerd(await Doe(api, Bevestig, opdracht, Incidentmoment), BerichtSoort.RegelAlGedaan);

        async Task<MapExamenDto> Kaart(string moment) =>
            (await Haal<RegieExamenmapDto>(api, "/api/regie/examenmap", moment)).Examens.Single(e => e.Id == WiskundeB);
    }

    [TestMethod]
    public async Task Zonder_bron_voor_de_regie_is_er_geen_antwoord()
    {
        var tijd = new TestTijd(Demotijd.Start);
        var klok = new DemoKlok(tijd);
        var api = new RiseApi(new DemoFeedBron(new DemoWereld(), klok, tijd), tijd, new ApiOpties(), klok);

        var antwoord = await api.VerwerkAsync(Lees("/api/regie/nu"), CancellationToken.None);

        Assert.AreEqual(503, antwoord.Status);
    }

    private static ApiVerzoek Op(ApiVerzoek verzoek, string moment) => verzoek with
    {
        Query = new Dictionary<string, string>(verzoek.Query, StringComparer.OrdinalIgnoreCase) { ["op"] = moment },
    };

    private static Task<T> Haal<T>(
        RiseApi api, string pad, string moment, string rol = Rollen.Examenregisseur, params (string Naam, string Waarde)[] query) =>
        Ok<T>(api, Op(Lees(pad, rol, null, query), moment));

    private static ValueTask<ApiAntwoord> Doe(
        RiseApi api, string pad, object opdracht, string moment, string rol = Rollen.Examenregisseur) =>
        api.VerwerkAsync(Op(Stuur(pad, opdracht, rol), moment), CancellationToken.None);

    private static Task<UitkomstDto> Gedaan(
        RiseApi api, string pad, object opdracht, string moment, string rol = Rollen.Examenregisseur) =>
        Ok<UitkomstDto>(api, Op(Stuur(pad, opdracht, rol), moment));

    private static async Task<IReadOnlyList<RegiePlekDto>> Lijst(RiseApi api, string moment) =>
        (await Haal<RegieZaalDto>(api, "/api/regie/zaal", moment, query: [("examen", WiskundeB), ("weergave", "lijst")])).Lijst!;

    private static TimeOnly Einde(IReadOnlyList<RegiePlekDto> plekken, string code) => plekken.Single(p => p.Code == code).Einde;

    private static void Geweigerd(ApiAntwoord antwoord, BerichtSoort regel)
    {
        Assert.AreEqual(409, antwoord.Status);
        Assert.AreEqual(regel, (antwoord.Body as MeldingDto)?.Bericht?.Soort);
    }
}
