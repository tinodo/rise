using Rise.App.Contracts;

namespace Rise.App.Domain.Tests;

[TestClass]
public sealed class AgendaBerekeningTests
{
    [TestMethod]
    public void Het_voorbeeld_geeft_vraag_aanbod_en_voorwaardelijk_uit_de_feed()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(882, agenda.Vraag);
        Assert.AreEqual(720, agenda.AanbodBewezen);
        Assert.AreEqual(0, agenda.NuBeschikbaar);
        Assert.AreEqual(162, agenda.Tekort);
        Assert.AreEqual(260, agenda.Voorwaardelijk.Totaal);
        Assert.AreEqual(98, agenda.Voorwaardelijk.VrijNaVoorwaarden);
        var zweden = agenda.Voorwaardelijk.Netwerken.Single();
        Assert.AreEqual("Zweden", zweden.Naam);
        Assert.AreEqual(260, zweden.Plekken);
        Assert.IsTrue(zweden.NogAanTeWijzen);
        Assert.IsTrue(zweden.NogTeBewijzen);
        Assert.AreEqual(120, zweden.QuotumTekortVcpu);
        CollectionAssert.AreEqual(new[] { 9, 10, 11 }, agenda.VensterUren.ToArray());
    }

    [TestMethod]
    public void De_bindende_beperking_is_het_netwerk_dat_het_meest_levert()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual("West", agenda.Beperking.Netwerk);
        CollectionAssert.AreEqual(new[] { BeperkingsFactor.Adressen, BeperkingsFactor.Quotum }, agenda.Beperking.BeperktDoor.ToArray());
        Assert.AreEqual(380, agenda.Beperking.Bijdrage);
        Assert.AreEqual(720, agenda.Beperking.Totaal);
        CollectionAssert.AreEqual(new[] { "West", "Noord" }, agenda.Beperking.Netwerken.Select(n => n.Naam).ToArray());
    }

    [TestMethod]
    public void De_bindende_beperking_toont_de_bijdragen_van_het_uur_waarin_het_aanbod_het_kleinst_is()
    {
        // West levert 90, 10 en 50; Noord 10, 90 en 50: het aanbod is steeds 100. Losse minima (10 + 10) zouden 20 tonen.
        var feed = VoorbeeldFeed.Lees()
            .MetNetwerk("West", n => n with { Aanbod = [new(9, 90), new(10, 10), new(11, 50)] })
            .MetNetwerk("Noord", n => n with { Aanbod = [new(9, 10), new(10, 90), new(11, 50)] });

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(100, agenda.AanbodBewezen);
        Assert.AreEqual(100, agenda.Beperking.Totaal);
        Assert.AreEqual("West", agenda.Beperking.Netwerk);
        Assert.AreEqual(90, agenda.Beperking.Bijdrage);
    }

    [TestMethod]
    public void Met_gpu_noemt_de_beperking_geen_netwerk()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.MetGpu);

        Assert.IsNull(agenda.Beperking.Netwerk);
        Assert.AreEqual(0, agenda.Beperking.Netwerken.Count);
    }

    [TestMethod]
    public void Een_verloren_bewijs_geeft_andere_getallen_dan_het_voorbeeld()
    {
        var feed = VoorbeeldFeed.Lees().MetNetwerk("Noord", n => n with { BewijsGeldig = false });

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(380, agenda.AanbodBewezen);
        Assert.AreEqual(600, agenda.Voorwaardelijk.Totaal);
        Assert.AreEqual(0, agenda.NuBeschikbaar);
        Assert.AreEqual("West", agenda.Beperking.Netwerk);
        Assert.AreEqual(380, agenda.Beperking.Totaal);
    }

    [TestMethod]
    public void De_voorwaarden_noemen_elk_netwerk_dat_bijdraagt_aan_het_voorwaardelijke_aanbod()
    {
        // Zonder Noord is 380 bewezen. De 98 vrije plekken bestaan pas als Noord EN Zweden aan hun voorwaarden voldoen.
        var feed = VoorbeeldFeed.Lees().MetNetwerk("Noord", n => n with { BewijsGeldig = false });

        var voorwaardelijk = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu).Voorwaardelijk;

        Assert.AreEqual(98, voorwaardelijk.VrijNaVoorwaarden);
        CollectionAssert.AreEqual(new[] { "Noord", "Zweden" }, voorwaardelijk.Netwerken.Select(n => n.Naam).ToArray());
        Assert.IsTrue(voorwaardelijk.Netwerken[0].NogTeBewijzen);
        Assert.IsFalse(voorwaardelijk.Netwerken[0].NogAanTeWijzen);
        Assert.IsTrue(voorwaardelijk.Netwerken[1].NogAanTeWijzen);
    }

    [TestMethod]
    public void Het_voorwaardelijke_aanbod_geldt_het_hele_venster_en_niet_het_beste_uur()
    {
        var feed = VoorbeeldFeed.Lees().MetNetwerk("Zweden", n => n with { Aanbod = [new(9, 260), new(10, 100), new(11, 260)] });

        var voorwaardelijk = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu).Voorwaardelijk;

        Assert.AreEqual(100, voorwaardelijk.Totaal);
        Assert.AreEqual(100, voorwaardelijk.Netwerken.Single().Plekken);
    }

    [TestMethod]
    public void Voorwaardelijk_aanbod_staat_nooit_in_nu_beschikbaar()
    {
        var feed = VoorbeeldFeed.Lees().MetNetwerk("Zweden", n => n with { Aangewezen = false, BewijsGeldig = false });
        feed = feed with { Exams = [.. feed.Exams.Select(e => e.Id == "e-statistiek-1" ? e with { Plekken = 800 } : e)] };

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(1052, agenda.Vraag);
        Assert.AreEqual(0, agenda.NuBeschikbaar);
        Assert.AreEqual(0, agenda.Voorwaardelijk.VrijNaVoorwaarden);
    }

    [TestMethod]
    public void Een_aangewezen_en_bewezen_netwerk_met_quotumtekort_blijft_voorwaardelijk()
    {
        var feed = VoorbeeldFeed.Lees().MetNetwerk("Zweden", n => n with { Aangewezen = true, BewijsGeldig = true });

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(720, agenda.AanbodBewezen);
        Assert.AreEqual(0, agenda.NuBeschikbaar);
        Assert.AreEqual(260, agenda.Voorwaardelijk.Totaal);
        var zweden = agenda.Voorwaardelijk.Netwerken.Single();
        Assert.IsFalse(zweden.NogAanTeWijzen);
        Assert.IsFalse(zweden.NogTeBewijzen);
        Assert.AreEqual(120, zweden.QuotumTekortVcpu);
    }

    [TestMethod]
    public void Genoeg_bewezen_aanbod_zonder_quotumtekort_geeft_vrije_plekken()
    {
        var feed = VoorbeeldFeed.Lees().MetNetwerk("Zweden", n => n with { Aangewezen = true, BewijsGeldig = true, QuotumTekortVcpu = 0 });

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(980, agenda.AanbodBewezen);
        Assert.AreEqual(98, agenda.NuBeschikbaar);
        Assert.AreEqual(0, agenda.Tekort);
        Assert.AreEqual(0, agenda.Voorwaardelijk.Totaal);
        Assert.AreEqual(0, agenda.Voorwaardelijk.Netwerken.Count);
    }

    [TestMethod]
    public void Een_uur_zonder_rij_voor_het_aanbod_telt_als_geen_aanbod_in_dat_uur()
    {
        FeedNetwork ZonderUur10(FeedNetwork n) => n with { Aanbod = [.. n.Aanbod.Where(a => a.Uur != 10)] };
        var feed = VoorbeeldFeed.Lees().MetNetwerk("West", ZonderUur10).MetNetwerk("Noord", ZonderUur10);

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(0, agenda.AanbodBewezen);
        Assert.AreEqual(0, agenda.NuBeschikbaar);
        Assert.AreEqual(0, agenda.PerUur.Single(p => p.Uur == 10).Aanbod);
    }

    [TestMethod]
    public void Elk_uur_van_het_venster_staat_in_de_grafiek_ook_zonder_rijen_in_de_feed()
    {
        var feed = VoorbeeldFeed.Lees() with { Networks = [], Exams = [], GpuPools = [] };

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, new TimeOnly(9, 0), new TimeOnly(11, 0), ProfielFilter.Alles);

        CollectionAssert.AreEqual(new[] { 9, 10 }, agenda.PerUur.Select(p => p.Uur).ToArray());
        Assert.AreEqual(0, agenda.AanbodBewezen);
    }

    [TestMethod]
    public void De_buffer_van_de_gpu_pool_is_geen_boekbaar_aanbod()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.MetGpu);

        Assert.AreEqual(66, agenda.Vraag);
        Assert.AreEqual(66, agenda.AanbodBewezen);
        Assert.AreEqual(0, agenda.NuBeschikbaar);
        Assert.AreEqual(0, agenda.Tekort);
        Assert.AreEqual(70, agenda.Gpu.Capaciteit);
        Assert.AreEqual(4, agenda.Gpu.Buffer);
        Assert.AreEqual(0, agenda.Gpu.NogTePlannen);
        Assert.AreEqual(1, agenda.PerProfiel.Count);
        Assert.AreEqual(70, agenda.PerProfiel[0].Capaciteit);
    }

    [TestMethod]
    public void Een_overschot_aan_gewone_plekken_dekt_geen_tekort_aan_gpu_plekken()
    {
        var feed = VoorbeeldFeed.Lees()
            .MetNetwerk("West", n => n with { Aanbod = [.. n.Aanbod.Select(a => a with { Plekken = 600 })] })
            .MetNetwerk("Noord", n => n with { Aanbod = [.. n.Aanbod.Select(a => a with { Plekken = 400 })] });
        feed = feed with { GpuPools = [new FeedGpuPool("tekenen", 50, 66, 0)] };

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.Alles);

        // Gewone plekken: 1.000 - 882 = 118 vrij. GPU-plekken: 50 - 66 = tekort van 16, dus 0 vrij. Niet 1.050 - 948 = 102.
        Assert.AreEqual(118, agenda.NuBeschikbaar);
        Assert.AreEqual(16, agenda.Tekort);
        Assert.AreEqual(16, agenda.PerUur.Single(p => p.Uur == 9).Tekort);
    }

    [TestMethod]
    public void Een_tekort_aan_gewone_plekken_blijft_zichtbaar_naast_een_overschot_aan_gpu_plekken()
    {
        var feed = VoorbeeldFeed.Lees() with { GpuPools = [new FeedGpuPool("tekenen", 232, 66, 0)] };

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.Alles);

        // Samen 948 tegen 952 lijkt genoeg; maar de 162 ontbrekende gewone plekken worden niet gedekt door GPU-plekken.
        Assert.AreEqual(948, agenda.Vraag);
        Assert.AreEqual(952, agenda.AanbodBewezen);
        Assert.AreEqual(162, agenda.Tekort);
        Assert.AreEqual(166, agenda.NuBeschikbaar);
        Assert.AreEqual(162, agenda.PerUur.Single(p => p.Uur == 10).Tekort);
    }

    [TestMethod]
    public void Gpu_plekken_tellen_per_profiel_en_een_pool_dekt_alleen_zijn_eigen_profiel()
    {
        var feed = VoorbeeldFeed.Lees() with
        {
            Profiles = [.. VoorbeeldFeed.Lees().Profiles, new FeedProfile("gis", "GIS met ArcGIS", true)],
            GpuPools = [new FeedGpuPool("tekenen", 50, 66, 0), new FeedGpuPool("gis", 30, 0, 0)],
        };

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.MetGpu);

        // Tekenen mist 16 plekken en GIS heeft 30 over: 30 vrij en 16 tekort. Niet 80 - 66 = 14 vrij.
        Assert.AreEqual(30, agenda.NuBeschikbaar);
        Assert.AreEqual(16, agenda.Tekort);
    }

    [TestMethod]
    public void Zonder_gpu_staan_de_gpu_profielen_niet_in_de_regels_per_profiel()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        CollectionAssert.AreEqual(
            new[] { "Wiskunde met MATLAB", "Statistiek met SPSS en R" },
            agenda.PerProfiel.Select(p => p.Naam).ToArray());
        Assert.IsFalse(agenda.PerProfiel.Any(p => p.VraagtGpu));
    }

    [TestMethod]
    public void De_examens_staan_met_de_grootste_vraag_eerst()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.Alles);

        CollectionAssert.AreEqual(
            new[] { "Statistiek 1", "Wiskunde B", "Technisch Tekenen" },
            agenda.Examens.Select(e => e.Naam).ToArray());
    }

    [TestMethod]
    public void Een_dag_zonder_examens_geeft_nul_vraag_en_het_volle_aanbod()
    {
        var agenda = AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), new DateOnly(2027, 2, 1), VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.ZonderGpu);

        Assert.AreEqual(0, agenda.Vraag);
        Assert.AreEqual(720, agenda.AanbodBewezen);
        Assert.AreEqual(720, agenda.NuBeschikbaar);
        Assert.AreEqual(0, agenda.Examens.Count);
    }

    [TestMethod]
    public void Een_venster_dat_niet_na_het_begin_eindigt_is_ongeldig()
    {
        Assert.ThrowsExactly<ArgumentException>(() =>
            AgendaBerekening.Bereken(VoorbeeldFeed.Lees(), VoorbeeldFeed.Dag, VoorbeeldFeed.Tot, VoorbeeldFeed.Van, ProfielFilter.Alles));
    }

    [TestMethod]
    public void Het_bronmoment_van_de_feed_blijft_het_bronmoment_van_de_agenda()
    {
        var feed = VoorbeeldFeed.Lees();

        var agenda = AgendaBerekening.Bereken(feed, VoorbeeldFeed.Dag, VoorbeeldFeed.Van, VoorbeeldFeed.Tot, ProfielFilter.Alles);

        Assert.AreEqual(feed.GeneratedAt, agenda.ObservedAt);
        Assert.AreEqual(feed.SchemaVersion, agenda.FeedSchemaVersion);
    }
}
