using Rise.App.Api;
using Rise.App.Contracts;
using static Rise.App.Api.Tests.RoosterEindpuntenTests;

namespace Rise.App.Api.Tests;

/// <summary>De eindpunten van het Atelier op de voorbeeldwereld: rechten, versies, goedkeuringen, licenties en proefzittingen.</summary>
[TestClass]
public sealed class AtelierEindpuntenTests
{
    private const string Nieuw = "2027.01.1";
    private const string Huidig = "2026.12.4";
    private const string Natuurkunde = "natuurkunde";
    private const string Testklaar = "2026-12-31T11:12:00+01:00";
    private const string Gerepliceerd = "2026-12-31T12:00:00+01:00";

    [TestMethod]
    [DataRow(Rollen.Student, "/api/atelier/profielen", 403)]
    [DataRow(Rollen.Toetscoordinator, "/api/atelier/versies", 403)]
    [DataRow(Rollen.SecurityPrivacy, "/api/atelier/profielen", 200)]
    [DataRow(Rollen.Examinator, "/api/atelier/proefzitting", 200)]
    [DataRow(Rollen.ApplicatieBeheerder, "/api/atelier/apps", 200)]
    public async Task Lezen_mag_alleen_met_een_atelierrol(string rol, string pad, int status)
    {
        var antwoord = await Maak().VerwerkAsync(Lees(pad, rol), CancellationToken.None);

        Assert.AreEqual(status, antwoord.Status);
    }

    [TestMethod]
    public async Task Een_opdracht_vraagt_de_rol_die_erbij_hoort()
    {
        var api = Maak();

        var versie = await api.VerwerkAsync(Stuur("/api/atelier/versies", new NieuweVersieDto("Git bijwerken"), Rollen.Examinator), CancellationToken.None);
        var proef = await api.VerwerkAsync(Stuur("/api/atelier/proefzitting/start", new ProefStartDto(Natuurkunde), Rollen.ApplicatieBeheerder), CancellationToken.None);
        var licentie = await api.VerwerkAsync(Stuur("/api/atelier/licenties", new LicentieAantalDto("SPSS", 630), Rollen.SecurityPrivacy), CancellationToken.None);

        Assert.AreEqual(403, versie.Status);
        Assert.AreEqual(403, proef.Status);
        Assert.AreEqual(403, licentie.Status);
    }

    [TestMethod]
    public async Task Een_ontbrekende_licentie_staat_bovenaan_tot_er_genoeg_is_opgegeven()
    {
        var api = Maak();

        var voor = await Ok<AtelierProfielenDto>(api, Lees("/api/atelier/profielen"));
        await Gedaan(api, "/api/atelier/licenties/vragen", new VraagLicentieDto("statistiek"), Rollen.ApplicatieBeheerder);
        var nogmaals = await Doe(api, "/api/atelier/licenties/vragen", new VraagLicentieDto("statistiek"), Rollen.ApplicatieBeheerder);
        await Gedaan(api, "/api/atelier/licenties", new LicentieAantalDto("SPSS", 300), Rollen.Examinator);
        var teWeinig = (await Ok<AtelierProfielenDto>(api, Lees("/api/atelier/profielen"))).Profielen[0];
        await Gedaan(api, "/api/atelier/licenties", new LicentieAantalDto("SPSS", 630), Rollen.Examinator);
        var na = await Ok<AtelierProfielenDto>(api, Lees("/api/atelier/profielen"));

        var statistiek = voor.Profielen[0];
        Assert.AreEqual("statistiek", statistiek.Id);
        Assert.AreEqual("SPSS", statistiek.Ontbreekt!.Licentie);
        Assert.IsFalse(statistiek.Ontbreekt.Gevraagd);
        Geweigerd(nogmaals, BerichtSoort.RegelAlAangevraagd);
        Assert.IsTrue(teWeinig.Ontbreekt is { Gevraagd: true }, "300 licenties zijn te weinig voor 630 plekken.");
        Assert.IsTrue(na.Profielen.All(p => p.Ontbreekt is null));
    }

    [TestMethod]
    public async Task Een_nieuwe_versie_wacht_op_de_tests_en_twee_goedkeuringen_voor_ze_wordt_verspreid()
    {
        var api = Maak();
        var akkoord = new AkkoordOpdrachtDto(GoedkeurDoel.Imageversie, Nieuw, GoedkeurRol.ApplicatieBeheerder, true, null);

        var tweede = await Doe(api, "/api/atelier/versies", new NieuweVersieDto("Git bijwerken"), Rollen.ApplicatieBeheerder);
        var teVroeg = await Doe(api, "/api/atelier/akkoord", akkoord, Rollen.ApplicatieBeheerder);
        var verkeerdeRol = await Doe(api, "/api/atelier/akkoord", akkoord with { Rol = GoedkeurRol.Security }, Rollen.ApplicatieBeheerder, Testklaar);
        var zonderReden = await Doe(api, "/api/atelier/akkoord", akkoord with { Akkoord = false }, Rollen.ApplicatieBeheerder, Testklaar);
        await Gedaan(api, "/api/atelier/akkoord", akkoord, Rollen.ApplicatieBeheerder, Testklaar);
        await Gedaan(api, "/api/atelier/akkoord", akkoord with { Rol = GoedkeurRol.Security }, Rollen.SecurityPrivacy, Testklaar);
        var bezig = await Versie(api, Nieuw, Testklaar);
        var klaar = await Versie(api, Nieuw, Gerepliceerd);

        Geweigerd(tweede, BerichtSoort.RegelVersieBezig);
        Geweigerd(teVroeg, BerichtSoort.RegelNietKlaarVoorAkkoord);
        Geweigerd(verkeerdeRol, BerichtSoort.RegelAndereRol);
        Geweigerd(zonderReden, BerichtSoort.RegelOpmerking);
        Assert.AreEqual(VersieStatus.Repliceren, bezig.Status);
        Assert.AreEqual(VersieStatus.Goedgekeurd, klaar.Status);
        Assert.AreEqual(3, klaar.Replicas);
    }

    [TestMethod]
    public async Task Een_profiel_wisselt_alleen_naar_een_verspreide_versie_en_is_daarna_opnieuw_te_keuren()
    {
        var api = Maak();
        var keuze = new KiesVersieDto("wiskunde-basis", Nieuw);

        var nogNiet = await Doe(api, "/api/atelier/profielen/versie", keuze, Rollen.ApplicatieBeheerder);
        await KeurVersie(api, Nieuw, Testklaar);
        await Gedaan(api, "/api/atelier/profielen/versie", keuze, Rollen.ApplicatieBeheerder, Gerepliceerd);
        var profielen = await Haal<AtelierProfielenDto>(api, "/api/atelier/profielen", Gerepliceerd);
        var versie = await Versie(api, Nieuw, Gerepliceerd);

        var profiel = profielen.Profielen.Single(p => p.Id == "wiskunde-basis");
        Geweigerd(nogNiet, BerichtSoort.RegelVersieNietKiesbaar);
        Assert.AreEqual(Nieuw, profiel.ImageVersie);
        Assert.IsTrue(
            profiel.Akkoorden.Where(a => a.Doel != GoedkeurDoel.Imageversie).All(a => a.Stand == AkkoordStand.Open),
            "Na een wissel moeten profiel en proefzitting opnieuw worden goedgekeurd.");
        Assert.AreEqual(VersieStatus.InGebruik, versie.Status);
    }

    [TestMethod]
    public async Task Na_de_vriesdatum_kan_een_profiel_alleen_terug_naar_een_eerdere_versie()
    {
        var api = Maak();
        const string naVriezen = "2027-01-04T10:00:00+01:00";
        await KeurVersie(api, Nieuw, Testklaar);

        var nieuwer = await Doe(api, "/api/atelier/profielen/versie", new KiesVersieDto("wiskunde-basis", Nieuw), Rollen.Platformbeheerder, naVriezen);
        await Gedaan(api, "/api/atelier/profielen/versie", new KiesVersieDto("wiskunde-basis", "2026.11.2"), Rollen.Platformbeheerder, naVriezen);
        var versies = await Haal<AtelierVersiesDto>(api, "/api/atelier/versies", naVriezen);

        Geweigerd(nieuwer, BerichtSoort.RegelProfielBevroren);
        Assert.AreEqual("2026.11.2", versies.Profielen.Single(p => p.Id == "wiskunde-basis").Versie);
    }

    [TestMethod]
    public async Task Intrekken_vraagt_een_reden_en_maakt_ruimte_voor_het_volgende_nummer()
    {
        var api = Maak();

        var zonderReden = await Doe(api, "/api/atelier/versies/intrekken", new IntrekkenDto(Nieuw, " "), Rollen.SecurityPrivacy);
        await Gedaan(api, "/api/atelier/versies/intrekken", new IntrekkenDto(Nieuw, "toetsprogramma start niet"), Rollen.SecurityPrivacy);
        var nogmaals = await Doe(api, "/api/atelier/versies/intrekken", new IntrekkenDto(Nieuw, "nog eens"), Rollen.SecurityPrivacy);
        var gevraagd = await Ok<UitkomstDto>(api, Stuur("/api/atelier/versies", new NieuweVersieDto("toetsprogramma repareren"), Rollen.ApplicatieBeheerder));
        var oud = await Versie(api, Nieuw);

        Geweigerd(zonderReden, BerichtSoort.RegelIntrekReden);
        Geweigerd(nogmaals, BerichtSoort.RegelAlIngetrokken);
        Assert.AreEqual("2027.01.2", gevraagd.Id);
        Assert.AreEqual(VersieStatus.Ingetrokken, oud.Status);
        Assert.AreEqual("toetsprogramma start niet", oud.Reden);
    }

    [TestMethod]
    public async Task Een_proefzitting_is_pas_goed_te_keuren_als_alle_punten_zijn_afgevinkt()
    {
        var api = Maak();
        var akkoord = new AkkoordOpdrachtDto(GoedkeurDoel.Proefzitting, Natuurkunde, GoedkeurRol.Examinator, true, null);
        var start = new ProefStartDto(Natuurkunde);
        var voor = await Zitting(api);
        var eerste = new ProefVinkDto(Natuurkunde, voor.Punten[0].Punt, voor.Punten[0].Onderwerp, true);

        var zonderStart = await Doe(api, "/api/atelier/proefzitting/vink", eerste, Rollen.Examinator);
        await Gedaan(api, "/api/atelier/proefzitting/start", start, Rollen.Examinator);
        var loopt = await Doe(api, "/api/atelier/proefzitting/start", start, Rollen.Examinator);
        var onvolledig = await Doe(api, "/api/atelier/akkoord", akkoord, Rollen.Examinator);
        foreach (var punt in voor.Punten)
        {
            await Gedaan(api, "/api/atelier/proefzitting/vink", new ProefVinkDto(Natuurkunde, punt.Punt, punt.Onderwerp, true), Rollen.Examinator);
        }

        // Alles staat op hetzelfde moment: het laatste vinkje telt.
        await Gedaan(api, "/api/atelier/proefzitting/vink", eerste with { Afgevinkt = false }, Rollen.Examinator);
        var teruggedraaid = await Doe(api, "/api/atelier/akkoord", akkoord, Rollen.Examinator);
        await Gedaan(api, "/api/atelier/proefzitting/vink", eerste, Rollen.Examinator);
        await Gedaan(api, "/api/atelier/akkoord", akkoord, Rollen.Examinator);
        var opnieuw = await Doe(api, "/api/atelier/proefzitting/start", start, Rollen.Examinator, Gerepliceerd);
        var na = await Zitting(api);

        Geweigerd(zonderStart, BerichtSoort.RegelProefNietGestart);
        Geweigerd(loopt, BerichtSoort.RegelProefLoopt);
        Geweigerd(onvolledig, BerichtSoort.RegelProefOnvolledig);
        Geweigerd(teruggedraaid, BerichtSoort.RegelProefOnvolledig);
        Geweigerd(opnieuw, BerichtSoort.RegelAlBesloten);
        Assert.IsTrue(na.Punten.All(p => p.Afgevinkt));
        Assert.AreEqual(AkkoordStand.Akkoord, na.Akkoorden.Single(a => a.Doel == GoedkeurDoel.Proefzitting).Stand);
    }

    [TestMethod]
    public async Task Een_nieuwe_app_komt_als_aanvraag_in_de_catalogus()
    {
        var api = Maak();
        var app = new NieuweAppDto("Stata", "19", Installatiemethode.Winget, LicentieVorm.Netwerk, true, 27001, true);

        var poort = await Doe(api, "/api/atelier/apps", app with { Poort = 70000 }, Rollen.ApplicatieBeheerder);
        await Gedaan(api, "/api/atelier/apps", app, Rollen.ApplicatieBeheerder);
        var dubbel = await Doe(api, "/api/atelier/apps", app with { Naam = "stata" }, Rollen.ApplicatieBeheerder);
        var apps = await Ok<AtelierAppsDto>(api, Lees("/api/atelier/apps"));
        var aanvragen = await Ok<AtelierAanvragenDto>(api, Lees("/api/atelier/aanvragen"));

        Geweigerd(poort, BerichtSoort.RegelPoort);
        Geweigerd(dubbel, BerichtSoort.RegelAppBestaat);
        Assert.AreEqual(AppStatus.Aangevraagd, apps.Apps.Single(a => a.Naam == "Stata").Status);
        Assert.AreEqual("Stata", aanvragen.Apps.Single().Naam);
    }

    [TestMethod]
    public async Task Een_nieuw_profiel_is_meteen_in_het_rooster_te_kiezen()
    {
        var api = Maak();
        var app = await Huidige(api);
        var profiel = new NieuwProfielDto("Statistiek met R", Huidig, [app], null, true);

        var uitkomst = await Gedaan(api, "/api/atelier/profielen", profiel, Rollen.ApplicatieBeheerder);
        var beeld = await Ok<AtelierProfielenDto>(api, Lees("/api/atelier/profielen"));
        var keuzes = await Ok<RoosterKeuzesDto>(api, Lees("/api/rooster/keuzes", Rollen.Toetscoordinator));

        var nieuw = beeld.Profielen.Single(p => p.Id == uitkomst.Id);
        Assert.AreEqual((true, false, 28, Huidig), (nieuw.Gpu, nieuw.GpuPool, nieuw.GeheugenGb, nieuw.ImageVersie));
        CollectionAssert.AreEqual(new[] { app }, nieuw.Apps.Select(a => a.Naam).ToArray());
        Assert.IsTrue(nieuw.Regels.Count == 0);
        Assert.IsTrue(keuzes.Profielen.Any(p => p.Id == uitkomst.Id && p.VraagtGpu));
    }

    [TestMethod]
    public async Task Een_profiel_vraagt_een_eigen_naam_apps_uit_de_versie_en_een_beheerder()
    {
        var api = Maak();
        var app = await Huidige(api);
        var profiel = new NieuwProfielDto("Statistiek met R", Huidig, [app], null, false);
        Task<ApiAntwoord> Vraag(NieuwProfielDto opdracht, string rol = Rollen.ApplicatieBeheerder) =>
            Doe(api, "/api/atelier/profielen", opdracht, rol).AsTask();

        var bestaand = (await Ok<AtelierProfielenDto>(api, Lees("/api/atelier/profielen"))).Profielen[0].Naam;
        var dubbel = await Vraag(profiel with { Naam = bestaand.ToUpperInvariant() });
        var zonderApp = await Vraag(profiel with { Apps = [] });
        var vreemdeApp = await Vraag(profiel with { Apps = ["Onbekend 1"] });
        var nietOveral = await Vraag(profiel with { ImageVersie = Nieuw });
        var lezer = await Vraag(profiel, Rollen.SecurityPrivacy);

        Geweigerd(dubbel, BerichtSoort.RegelProfielBestaat);
        Geweigerd(zonderApp, BerichtSoort.RegelProfielVelden);
        Geweigerd(vreemdeApp, BerichtSoort.RegelProfielVelden);
        Geweigerd(nietOveral, BerichtSoort.RegelVersieNietKiesbaar);
        Assert.AreEqual(403, lezer.Status);
    }

    private static async Task<string> Huidige(RiseApi api) =>
        (await Ok<AtelierProfielenDto>(api, Lees("/api/atelier/profielen"))).Images.Single(i => i.Versie == Huidig).Apps[0].Naam;

    private static Task<T> Haal<T>(RiseApi api, string pad, string moment, string rol = Rollen.Platformbeheerder) =>
        Ok<T>(api, Op(Lees(pad, rol), moment));

    private static ValueTask<ApiAntwoord> Doe(RiseApi api, string pad, object opdracht, string rol, string? moment = null) =>
        api.VerwerkAsync(moment is null ? Stuur(pad, opdracht, rol) : Op(Stuur(pad, opdracht, rol), moment), CancellationToken.None);

    private static Task<UitkomstDto> Gedaan(RiseApi api, string pad, object opdracht, string rol, string? moment = null) =>
        Ok<UitkomstDto>(api, moment is null ? Stuur(pad, opdracht, rol) : Op(Stuur(pad, opdracht, rol), moment));

    private static async Task KeurVersie(RiseApi api, string versie, string moment)
    {
        foreach (var (rol, als) in new[] { (GoedkeurRol.ApplicatieBeheerder, Rollen.ApplicatieBeheerder), (GoedkeurRol.Security, Rollen.SecurityPrivacy) })
        {
            await Gedaan(api, "/api/atelier/akkoord", new AkkoordOpdrachtDto(GoedkeurDoel.Imageversie, versie, rol, true, null), als, moment);
        }
    }

    private static async Task<VersieDto> Versie(RiseApi api, string versie, string? moment = null)
    {
        var verzoek = Lees("/api/atelier/versies");
        var antwoord = await Ok<AtelierVersiesDto>(api, moment is null ? verzoek : Op(verzoek, moment));
        return antwoord.Versies.Single(v => v.Versie == versie);
    }

    private static Task<ProefzittingDto> Zitting(RiseApi api) =>
        Ok<ProefzittingDto>(api, Lees("/api/atelier/proefzitting", query: [("profiel", Natuurkunde)]));

    private static ApiVerzoek Op(ApiVerzoek verzoek, string moment) => verzoek with
    {
        Query = new Dictionary<string, string>(verzoek.Query, StringComparer.OrdinalIgnoreCase) { ["op"] = moment },
    };

    private static void Geweigerd(ApiAntwoord antwoord, BerichtSoort regel)
    {
        Assert.AreEqual(409, antwoord.Status);
        Assert.AreEqual(regel, (antwoord.Body as MeldingDto)?.Bericht?.Soort);
    }
}
