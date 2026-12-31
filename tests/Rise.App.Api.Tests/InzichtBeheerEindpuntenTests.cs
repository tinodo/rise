using Rise.App.Api;
using Rise.App.Contracts;
using static Rise.App.Api.Tests.RoosterEindpuntenTests;

namespace Rise.App.Api.Tests;

/// <summary>Inzicht en Beheer op de voorbeeldwereld: wie wat leest, wat de commissie niet ziet en wie mag wijzigen.</summary>
[TestClass]
public sealed class InzichtBeheerEindpuntenTests
{
    private const string WiskundeB = "e-wiskunde-b";
    private const string Informatica = "e-informatica";
    private const string Incidentmoment = "2027-01-14T09:21:00+01:00";
    private const string Vrijdagmiddag = "2027-01-15T14:00:00+01:00";

    [TestMethod]
    [DataRow(Rollen.Commissie, "/api/inzicht/rapport", 200)]
    [DataRow(Rollen.Commissie, "/api/inzicht/kosten", 403)]
    [DataRow(Rollen.Commissie, "/api/inzicht/leren", 403)]
    [DataRow(Rollen.Commissie, "/api/inzicht/audit", 403)]
    [DataRow(Rollen.Toetscoordinator, "/api/inzicht/audit", 403)]
    [DataRow(Rollen.Toetscoordinator, "/api/beheer/rollen", 403)]
    [DataRow(Rollen.Platformbeheerder, "/api/beheer/rollen", 200)]
    public async Task Elke_rol_leest_alleen_wat_bij_de_rol_hoort(string rol, string pad, int status)
    {
        var antwoord = await Maak().VerwerkAsync(Op(Lees(pad, rol), Vrijdagmiddag), CancellationToken.None);

        Assert.AreEqual(status, antwoord.Status);
    }

    [TestMethod]
    public async Task De_commissie_ziet_alleen_haar_faculteit_en_geen_medewerkers_of_redenen()
    {
        var api = Maak();
        var verlengen = new VerlengOpdrachtDto(WiskundeB, "A-031", 15, RedenCode.VerzoekVanStudent);
        await Ok<UitkomstDto>(api, Op(Stuur("/api/regie/plek/verlengen", verlengen, Rollen.Examenregisseur), Incidentmoment));

        var alles = await Ok<CertificaatDto>(api, Op(Lees($"/api/inzicht/certificaat/{WiskundeB}"), Vrijdagmiddag));
        var commissie = await Ok<CertificaatDto>(api, Op(Lees($"/api/inzicht/certificaat/{WiskundeB}", Rollen.Commissie), Vrijdagmiddag));
        var lijst = await Ok<CertificatenDto>(api, Op(Lees("/api/inzicht/bewijs", Rollen.Commissie), Vrijdagmiddag));
        var andereFaculteit = await api.VerwerkAsync(
            Op(Lees($"/api/inzicht/certificaat/{Informatica}", Rollen.Commissie), Vrijdagmiddag), CancellationToken.None);

        Assert.IsTrue(alles.TijdensExamen.Any(t => t.Medewerker is not null && t.Reden == RedenCode.VerzoekVanStudent));
        Assert.AreEqual(alles.TijdensExamen.Count, commissie.TijdensExamen.Count);
        Assert.IsTrue(commissie.TijdensExamen.All(t => t.Medewerker is null && t.Reden is null));
        Assert.IsTrue(lijst.Certificaten.Any(c => c.Id == WiskundeB));
        Assert.IsFalse(lijst.Certificaten.Any(c => c.Id == Informatica));
        Assert.AreEqual(404, andereFaculteit.Status);
    }

    [TestMethod]
    public async Task Certificaat_noemt_de_goedkeuringen_en_de_commissie_ziet_geen_namen()
    {
        var api = Maak();
        var pad = $"/api/inzicht/certificaat/{WiskundeB}";

        var alles = await Ok<CertificaatDto>(api, Op(Lees(pad), Vrijdagmiddag));
        var commissie = await Ok<CertificaatDto>(api, Op(Lees(pad, Rollen.Commissie), Vrijdagmiddag));

        Assert.IsTrue(alles.Akkoorden.Count > 0);
        Assert.IsTrue(alles.Akkoorden.All(a => a.Stand == AkkoordStand.Akkoord && a.Persoon is not null && a.Moment is not null));
        Assert.IsTrue(commissie.Akkoorden.All(a => a.Persoon is null && a.Opmerking is null));
        CollectionAssert.AreEqual(alles.Akkoorden.Select(a => a.Moment).ToList(), commissie.Akkoorden.Select(a => a.Moment).ToList());
    }

    [TestMethod]
    public async Task Entra_apparaten_opruimen_kan_een_keer_en_niet_door_de_commissie()
    {
        var api = Maak();
        var opdracht = new ApparatenOpruimenDto(WiskundeB);
        var certificaat = $"/api/inzicht/certificaat/{WiskundeB}";

        var voor = await Ok<CertificaatDto>(api, Op(Lees(certificaat), Vrijdagmiddag));
        var lijstVoor = await Ok<CertificatenDto>(api, Op(Lees("/api/inzicht/bewijs"), Vrijdagmiddag));
        var commissie = await api.VerwerkAsync(Op(Stuur("/api/inzicht/apparaten", opdracht, Rollen.Commissie), Vrijdagmiddag), CancellationToken.None);
        await Ok<UitkomstDto>(api, Op(Stuur("/api/inzicht/apparaten", opdracht, Rollen.SecurityPrivacy), Vrijdagmiddag));
        var nogmaals = await api.VerwerkAsync(Op(Stuur("/api/inzicht/apparaten", opdracht), Vrijdagmiddag), CancellationToken.None);
        var na = await Ok<CertificaatDto>(api, Op(Lees(certificaat), Vrijdagmiddag));
        var lijstNa = await Ok<CertificatenDto>(api, Op(Lees("/api/inzicht/bewijs"), Vrijdagmiddag));

        Assert.IsTrue(voor.EntraGebleven > 0);
        var regelVoor = lijstVoor.Certificaten.Single(c => c.Id == WiskundeB);
        Assert.AreEqual(voor.EntraGebleven, regelVoor.EntraGebleven);
        Assert.AreEqual(RegelStand.Aandacht, regelVoor.Stand);
        Assert.AreEqual(403, commissie.Status);
        Assert.AreEqual(409, nogmaals.Status);
        Assert.AreEqual(BerichtSoort.RegelAlGedaan, (nogmaals.Body as MeldingDto)?.Bericht?.Soort);
        Assert.AreEqual(0, na.EntraGebleven);
        var regelNa = lijstNa.Certificaten.Single(c => c.Id == WiskundeB);
        Assert.AreEqual(0, regelNa.EntraGebleven);
        Assert.AreEqual(RegelStand.Goed, regelNa.Stand);
    }

    [TestMethod]
    public async Task Vangrails_wijzigt_alleen_security_en_privacy_en_inzicht_rekent_ermee()
    {
        var api = Maak();
        var rollen = await Ok<RollenDto>(api, Op(Lees("/api/beheer/rollen"), Vrijdagmiddag));
        var vangrails = rollen.Vangrails with { BudgetPerExamen = rollen.Vangrails.BudgetPerExamen + 100 };

        var geweigerd = await api.VerwerkAsync(Op(Stuur("/api/beheer/vangrails", vangrails), Vrijdagmiddag), CancellationToken.None);
        await Ok<UitkomstDto>(api, Op(Stuur("/api/beheer/vangrails", vangrails, Rollen.SecurityPrivacy), Vrijdagmiddag));
        var na = await Ok<RollenDto>(api, Op(Lees("/api/beheer/rollen"), Vrijdagmiddag));
        var kosten = await Ok<KostenDto>(api, Op(Lees("/api/inzicht/kosten"), Vrijdagmiddag));

        Assert.AreEqual(403, geweigerd.Status);
        Assert.AreEqual(vangrails.BudgetPerExamen, na.Vangrails.BudgetPerExamen);
        Assert.AreEqual((decimal)vangrails.BudgetPerExamen, kosten.Plafond);
    }

    private static ApiVerzoek Op(ApiVerzoek verzoek, string moment) => verzoek with
    {
        Query = new Dictionary<string, string>(verzoek.Query, StringComparer.OrdinalIgnoreCase) { ["op"] = moment },
    };
}
