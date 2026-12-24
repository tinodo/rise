using Rise.App.Contracts;

namespace Rise.App.Domain.Tests;

[TestClass]
public sealed class BewijsBeoordelaarTests
{
    private static readonly DateTimeOffset Nu = new(2027, 1, 14, 8, 50, 0, TimeSpan.FromHours(1));
    private static readonly TimeSpan Uur = TimeSpan.FromHours(1);

    private static BewijsMeting Meting(BewijsLaag laag, string sleutel, TimeSpan leeftijd, TimeSpan? geldigheid = null, bool ongeldig = false) =>
        new(laag, sleutel, Nu - leeftijd, geldigheid ?? Uur, ongeldig);

    private static BewijsBeoordeling Beoordeel(IEnumerable<BewijsMeting> metingen, params string[] netwerken) =>
        BewijsBeoordelaar.Beoordeel(netwerken, "groep-1", metingen, Nu);

    [TestMethod]
    public void Drie_geldige_lagen_zijn_bewezen_gereed_sinds_de_laatste_meting()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(30)),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ],
            "west");

        Assert.IsTrue(uitkomst.BewezenGereed);
        Assert.AreEqual(Nu - TimeSpan.FromMinutes(4), uitkomst.GereedSinds);
        Assert.IsTrue(uitkomst.Lagen.All(l => l.Toestand == BewijsToestand.Geldig));
    }

    [TestMethod]
    public void Bewezen_gereed_sinds_is_het_laatste_moment_waarop_een_vereiste_meting_binnenkwam()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(30)),
                Meting(BewijsLaag.Netwerkproef, "noord", TimeSpan.FromMinutes(2)),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ],
            "west",
            "noord");

        Assert.IsTrue(uitkomst.BewezenGereed);
        Assert.AreEqual(Nu - TimeSpan.FromMinutes(2), uitkomst.GereedSinds);
    }

    [TestMethod]
    public void Een_ontbrekende_laag_is_niet_bewezen_gereed()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(30)),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
            ],
            "west");

        Assert.IsFalse(uitkomst.BewezenGereed);
        Assert.IsNull(uitkomst.GereedSinds);
        Assert.AreEqual(BewijsToestand.Ontbreekt, uitkomst.Lagen[2].Toestand);
    }

    [TestMethod]
    public void Een_te_oude_meting_is_verouderd_en_geen_bewijs()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(90)),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ],
            "west");

        Assert.IsFalse(uitkomst.BewezenGereed);
        Assert.AreEqual(BewijsToestand.Verouderd, uitkomst.Lagen[0].Toestand);
    }

    [TestMethod]
    public void Een_meting_die_ongeldig_is_gemaakt_telt_niet_meer_mee()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(30), ongeldig: true),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ],
            "west");

        Assert.IsFalse(uitkomst.BewezenGereed);
        Assert.AreEqual(BewijsToestand.Verouderd, uitkomst.Lagen[0].Toestand);
    }

    [TestMethod]
    public void Elk_gebruikt_netwerk_heeft_een_eigen_proef_nodig()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(30)),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ],
            "west",
            "noord");

        Assert.IsFalse(uitkomst.BewezenGereed);
        Assert.AreEqual(BewijsToestand.Ontbreekt, uitkomst.Lagen[0].Toestand);
    }

    [TestMethod]
    public void Een_groep_zonder_netwerk_heeft_geen_netwerkproef_en_dus_geen_bewijs()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ]);

        Assert.IsFalse(uitkomst.BewezenGereed);
    }

    [TestMethod]
    public void Een_meting_uit_de_toekomst_telt_niet()
    {
        var uitkomst = Beoordeel(
            [
                Meting(BewijsLaag.Netwerkproef, "west", TimeSpan.FromMinutes(-5)),
                Meting(BewijsLaag.BureaubladenKlaar, "groep-1", TimeSpan.FromMinutes(10)),
                Meting(BewijsLaag.KlaarVoorToegang, "groep-1", TimeSpan.FromMinutes(4)),
            ],
            "west");

        Assert.IsFalse(uitkomst.BewezenGereed);
    }

    [TestMethod]
    public void De_dto_draagt_de_lagen_als_codes_en_geen_tekst()
    {
        var dto = Beoordeel([], "west").NaarDto();

        CollectionAssert.AreEqual(
            new[] { BewijsLaagSoort.Netwerkproef, BewijsLaagSoort.BureaubladenKlaar, BewijsLaagSoort.KlaarVoorToegang },
            dto.Lagen.Select(l => l.Laag).ToArray());
        Assert.IsFalse(dto.BewezenGereed);
        Assert.IsTrue(dto.Lagen.All(l => l.Toestand == BewijsToestandDto.Ontbreekt));
    }
}

[TestClass]
public sealed class BesluitTijdsbudgetTests
{
    private static readonly DateTimeOffset Start = new(2027, 1, 14, 9, 0, 0, TimeSpan.FromHours(1));

    [TestMethod]
    public void Met_rollen_die_al_klaar_staan_is_de_uiterste_keuzetijd_08_47()
    {
        var invoer = new TijdsbudgetInvoer(
            GemetenP95RondeInterval: TimeSpan.FromSeconds(30),
            Bouwduur: TimeSpan.FromMinutes(9),
            Hercontrole: TimeSpan.FromMinutes(2),
            HerstelPlekken: 12,
            RollenKlaar: true);

        Assert.AreEqual(new DateTimeOffset(2027, 1, 14, 8, 47, 0, TimeSpan.FromHours(1)), BesluitTijdsbudget.UiterlijkeKeuzetijd(Start, invoer));
    }

    [TestMethod]
    public void Zonder_vroege_rollen_komt_er_tien_minuten_wachttijd_bij_en_is_het_08_37()
    {
        var invoer = new TijdsbudgetInvoer(TimeSpan.FromSeconds(30), TimeSpan.FromMinutes(9), TimeSpan.FromMinutes(2), 12, RollenKlaar: false);

        Assert.AreEqual(new DateTimeOffset(2027, 1, 14, 8, 37, 0, TimeSpan.FromHours(1)), BesluitTijdsbudget.UiterlijkeKeuzetijd(Start, invoer));
    }

    [TestMethod]
    [DataRow(10, 1)]
    [DataRow(30, 1)]
    [DataRow(60, 1)]
    [DataRow(70, 2)]
    [DataRow(125, 3)]
    public void De_opname_is_minstens_veertig_seconden_en_wordt_op_een_minuut_afgerond(int p95Seconden, int minuten)
    {
        Assert.AreEqual(TimeSpan.FromMinutes(minuten), BesluitTijdsbudget.Opname(TimeSpan.FromSeconds(p95Seconden)));
    }

    [TestMethod]
    [DataRow(0, 1)]
    [DataRow(12, 1)]
    [DataRow(350, 1)]
    [DataRow(351, 2)]
    [DataRow(600, 2)]
    public void De_vrijgave_is_een_tiende_seconde_per_plek_plus_een_ronde_afgerond_op_een_minuut(int plekken, int minuten)
    {
        Assert.AreEqual(TimeSpan.FromMinutes(minuten), BesluitTijdsbudget.Vrijgave(plekken));
    }

    [TestMethod]
    public void Een_negatief_aantal_plekken_is_ongeldig()
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() => BesluitTijdsbudget.Vrijgave(-1));
    }
}
