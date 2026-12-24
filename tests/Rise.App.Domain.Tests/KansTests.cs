using Rise.App.Contracts;

namespace Rise.App.Domain.Tests;

[TestClass]
public sealed class NegensTests
{
    [TestMethod]
    [DataRow(0.9, 0.0)]
    [DataRow(0.99, 1.0 / 3)]
    [DataRow(0.999, 2.0 / 3)]
    [DataRow(0.9999, 1.0)]
    public void De_vulling_telt_negens(double kans, double verwacht)
    {
        Assert.AreEqual(verwacht, Negens.Vulling(kans), 1e-9);
    }

    [TestMethod]
    [DataRow(0.996, 0.466)]
    [DataRow(0.995, 0.434)]
    [DataRow(0.914, 0.022)]
    public void De_vulling_volgt_het_ontwerp_van_de_ring(double kans, double verwacht)
    {
        Assert.AreEqual(verwacht, Negens.Vulling(kans), 0.001);
    }

    [TestMethod]
    public void Een_kans_onder_negentig_procent_geeft_een_lege_ring_en_boven_vier_negens_een_volle()
    {
        Assert.AreEqual(0, Negens.Vulling(0.5));
        Assert.AreEqual(0, Negens.Vulling(0));
        Assert.AreEqual(1, Negens.Vulling(0.999999));
        Assert.AreEqual(1, Negens.Vulling(1));
    }

    [TestMethod]
    [DataRow(-0.1)]
    [DataRow(1.1)]
    [DataRow(double.NaN)]
    public void Een_kans_buiten_nul_en_een_is_ongeldig(double kans)
    {
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() => Negens.Van(kans));
    }
}

[TestClass]
public sealed class VerwachtingsBeoordelaarTests
{
    private static FeedVoorwaarde Voorwaarde(FeedVoorwaardeToestand toestand) => new(VoorwaardeSoort.ImageGoedgekeurd, toestand);

    private static FeedExam Examen(double? kans, params FeedVoorwaardeToestand[] toestanden) =>
        new("e1", "p1", "Wiskunde B", new DateOnly(2027, 1, 14), new TimeOnly(9, 0), new TimeOnly(12, 0), 252, kans, 0.995,
            [.. toestanden.Select(Voorwaarde)]);

    [TestMethod]
    public void Alles_in_orde_en_de_kans_haalt_het_doel_is_op_doel()
    {
        var uitkomst = VerwachtingsBeoordelaar.Maak(Examen(0.996, FeedVoorwaardeToestand.InOrde), verouderd: false);

        Assert.AreEqual(StatusTaal.OpDoel, uitkomst.Status);
        Assert.AreEqual(0.996, uitkomst.Kans);
        Assert.IsTrue(uitkomst.Raming);
    }

    [TestMethod]
    public void Een_kans_onder_het_doel_is_onder_doel_met_getal_en_raming()
    {
        var uitkomst = VerwachtingsBeoordelaar.Maak(Examen(0.914, FeedVoorwaardeToestand.InOrde), verouderd: false);

        Assert.AreEqual(StatusTaal.OnderDoel, uitkomst.Status);
        Assert.AreEqual(0.914, uitkomst.Kans);
        Assert.AreEqual(0.995, uitkomst.Doel);
        Assert.AreEqual(0.022, uitkomst.Vulling!.Value, 0.001);
        Assert.AreEqual(0.434, uitkomst.DoelVulling, 0.001);
        Assert.IsTrue(uitkomst.Raming);
    }

    [TestMethod]
    public void Een_ontbrekende_voorwaarde_is_niet_gekwalificeerd_en_heeft_geen_getal()
    {
        var uitkomst = VerwachtingsBeoordelaar.Maak(Examen(0.999, FeedVoorwaardeToestand.InOrde, FeedVoorwaardeToestand.Ontbreekt), verouderd: false);

        Assert.AreEqual(StatusTaal.NietGekwalificeerd, uitkomst.Status);
        Assert.IsNull(uitkomst.Kans);
        Assert.IsNull(uitkomst.Vulling);
    }

    [TestMethod]
    public void Een_onhaalbare_voorwaarde_wint_van_een_ontbrekende()
    {
        var uitkomst = VerwachtingsBeoordelaar.Maak(
            Examen(0.999, FeedVoorwaardeToestand.Ontbreekt, FeedVoorwaardeToestand.Onhaalbaar, FeedVoorwaardeToestand.NietGemeten),
            verouderd: false);

        Assert.AreEqual(StatusTaal.Onhaalbaar, uitkomst.Status);
        Assert.IsNull(uitkomst.Kans);
    }

    [TestMethod]
    public void Zonder_kans_of_met_een_niet_gemeten_voorwaarde_is_het_onbekend()
    {
        Assert.AreEqual(StatusTaal.Onbekend, VerwachtingsBeoordelaar.Maak(Examen(null, FeedVoorwaardeToestand.InOrde), verouderd: false).Status);

        var nietGemeten = VerwachtingsBeoordelaar.Maak(Examen(0.99, FeedVoorwaardeToestand.InOrde, FeedVoorwaardeToestand.NietGemeten), verouderd: false);
        Assert.AreEqual(StatusTaal.Onbekend, nietGemeten.Status);
        Assert.IsNull(nietGemeten.Kans);
    }

    [TestMethod]
    public void Een_toestand_die_het_contract_niet_kent_is_onbekend_en_nooit_op_doel()
    {
        var uitkomst = VerwachtingsBeoordelaar.Maak(Examen(0.999, FeedVoorwaardeToestand.InOrde, (FeedVoorwaardeToestand)99), verouderd: false);

        Assert.AreEqual(StatusTaal.Onbekend, uitkomst.Status);
        Assert.IsNull(uitkomst.Kans);
    }

    [TestMethod]
    public void Verouderde_gegevens_zijn_onbekend_wat_de_kans_ook_is()
    {
        var uitkomst = VerwachtingsBeoordelaar.Maak(Examen(0.999, FeedVoorwaardeToestand.InOrde), verouderd: true);

        Assert.AreEqual(StatusTaal.Onbekend, uitkomst.Status);
        Assert.IsNull(uitkomst.Kans);
        Assert.IsNull(uitkomst.Vulling);
    }

    [TestMethod]
    public void Precies_op_het_doel_is_op_doel()
    {
        Assert.AreEqual(StatusTaal.OpDoel, VerwachtingsBeoordelaar.Beoordeel(0.995, 0.995, []));
    }

    [TestMethod]
    public void De_vijf_uitkomsten_zijn_vijf_waarden_en_groen_hoort_er_niet_bij()
    {
        // De woorden staan in de taalbestanden van de app (zie TekstenTests); hier gaat het om de uitkomsten zelf.
        var namen = Enum.GetNames<StatusTaal>();

        Assert.AreEqual(5, namen.Length);
        Assert.IsFalse(namen.Any(n => n.Contains("Groen", StringComparison.OrdinalIgnoreCase) || n.Contains("Gereed", StringComparison.OrdinalIgnoreCase)));
    }
}
