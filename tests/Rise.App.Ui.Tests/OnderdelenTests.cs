using Bunit;
using Rise.App.Contracts;
using Rise.App.Design;

namespace Rise.App.Ui.Tests;

[TestClass]
public sealed class StatusLabelTests : UiTestBasis
{
    [TestMethod]
    public void Elke_uitkomst_heeft_een_eigen_woord_en_een_eigen_vorm()
    {
        var uitkomsten = Enum.GetValues<StatusTaal>()
            .Select(s => Render<StatusLabel>(p => p.Add(x => x.Status, s)))
            .Select(cut => (Woord: cut.Find(".rise-status__woord").TextContent, Vorm: cut.Find(".rise-status").GetAttribute("data-vorm")))
            .ToList();

        Assert.AreEqual(5, uitkomsten.Select(u => u.Woord).Distinct().Count());
        Assert.AreEqual(5, uitkomsten.Select(u => u.Vorm).Distinct().Count());
        CollectionAssert.AreEquivalent(
            new[] { "Op doel", "Onder doel", "Voorwaarde ontbreekt", "Onhaalbaar", "Onbekend" },
            uitkomsten.Select(u => u.Woord).ToArray());
    }

    [TestMethod]
    public void Het_symbool_is_een_tekening_en_wordt_niet_voorgelezen()
    {
        var cut = Render<StatusLabel>(p => p.Add(x => x.Status, StatusTaal.OnderDoel));

        Assert.AreEqual("true", cut.Find("svg").GetAttribute("aria-hidden"));
        Assert.AreEqual(0, cut.FindAll(".rise-groen").Count);
    }

    [TestMethod]
    public void Groen_komt_in_geen_enkele_uitkomst_voor()
    {
        foreach (var status in Enum.GetValues<StatusTaal>())
        {
            var markup = Render<StatusLabel>(p => p.Add(x => x.Status, status)).Markup;

            Assert.IsFalse(markup.Contains("groen", StringComparison.OrdinalIgnoreCase), $"{status} bevat groen.");
            Assert.IsFalse(markup.Contains("success", StringComparison.OrdinalIgnoreCase), $"{status} gebruikt een succeskleur.");
        }
    }
}

[TestClass]
public sealed class VerwachtingsRingTests : UiTestBasis
{
    [TestMethod]
    public void De_ring_noemt_kans_doel_uitkomst_en_raming_in_woorden()
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.OpDoel)
            .Add(x => x.Kans, 0.996)
            .Add(x => x.Doel, 0.995)
            .Add(x => x.Vulling, 0.466)
            .Add(x => x.DoelVulling, 0.434));

        Assert.AreEqual("img", cut.Find(".rise-ring").GetAttribute("role"));
        Assert.AreEqual("Verwachting 99,6 procent, doel 99,5 procent, op doel, raming", cut.Find(".rise-ring").GetAttribute("aria-label"));
        Assert.AreEqual("99,6", cut.Find(".rise-ring__getal").TextContent);
        Assert.AreEqual("% (raming)", cut.Find(".rise-ring__raming").TextContent);
    }

    [TestMethod]
    public void Onder_doel_toont_het_getal_met_het_doelstreepje_op_de_plaats_van_het_doel()
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.OnderDoel)
            .Add(x => x.Kans, 0.914)
            .Add(x => x.Doel, 0.995)
            .Add(x => x.Vulling, 0.022)
            .Add(x => x.DoelVulling, 0.434));

        StringAssert.Contains(cut.Find(".rise-ring").GetAttribute("aria-label")!, "91,4 procent");
        StringAssert.Contains(cut.Find(".rise-ring").GetAttribute("aria-label")!, "onder doel");
        Assert.AreEqual(1, cut.FindAll(".rise-ring__doel").Count);
        Assert.AreEqual(1, cut.FindAll(".rise-ring__vulling").Count);
    }

    [TestMethod]
    [DataRow(0.0, "50.00", "14.00", "50.00", "2.00")]
    [DataRow(0.25, "86.00", "50.00", "98.00", "50.00")]
    [DataRow(0.5, "50.00", "86.00", "50.00", "98.00")]
    public void Het_doelstreepje_staat_op_de_juiste_plek_van_de_ring(double doelVulling, string x1, string y1, string x2, string y2)
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.OpDoel)
            .Add(x => x.Kans, 0.999)
            .Add(x => x.Doel, 0.995)
            .Add(x => x.Vulling, 0.5)
            .Add(x => x.DoelVulling, doelVulling));

        var streep = cut.Find(".rise-ring__doel");
        Assert.AreEqual(x1, streep.GetAttribute("x1"));
        Assert.AreEqual(y1, streep.GetAttribute("y1"));
        Assert.AreEqual(x2, streep.GetAttribute("x2"));
        Assert.AreEqual(y2, streep.GetAttribute("y2"));
    }

    [TestMethod]
    public void De_vulling_van_de_ring_is_een_deel_van_de_omtrek()
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.OpDoel)
            .Add(x => x.Kans, 0.999)
            .Add(x => x.Doel, 0.995)
            .Add(x => x.Vulling, 0.5)
            .Add(x => x.DoelVulling, 0.434));

        // De omtrek van r = 42 is 263,89; de helft daarvan is 131,95.
        Assert.AreEqual("131.95 263.89", cut.Find(".rise-ring__vulling").GetAttribute("stroke-dasharray"));
    }

    [TestMethod]
    public void Zonder_getal_toont_onbekend_een_vraagteken_en_geen_gevulde_ring()
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.Onbekend)
            .Add(x => x.Doel, 0.995)
            .Add(x => x.DoelVulling, 0.434));

        Assert.AreEqual("?", cut.Find(".rise-ring__getal").TextContent);
        Assert.AreEqual("Geen verwachting: onbekend", cut.Find(".rise-ring").GetAttribute("aria-label"));
        Assert.AreEqual(0, cut.FindAll(".rise-ring__vulling").Count);
        Assert.AreEqual(0, cut.FindAll(".rise-ring__raming").Count);
    }

    [TestMethod]
    public void Niet_gekwalificeerd_toont_een_streepje_in_plaats_van_een_getal()
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.NietGekwalificeerd)
            .Add(x => x.Doel, 0.995));

        Assert.AreEqual("–", cut.Find(".rise-ring__getal").TextContent);
    }

    [TestMethod]
    public void Zonder_raming_staat_het_woord_raming_er_niet()
    {
        var cut = Render<VerwachtingsRing>(p => p
            .Add(x => x.Status, StatusTaal.OpDoel)
            .Add(x => x.Kans, 0.999)
            .Add(x => x.Doel, 0.995)
            .Add(x => x.Raming, false));

        Assert.AreEqual(0, cut.FindAll(".rise-ring__raming").Count);
        Assert.IsFalse(cut.Find(".rise-ring").GetAttribute("aria-label")!.Contains("raming", StringComparison.Ordinal));
    }
}

[TestClass]
public sealed class BewijsPoortTests : UiTestBasis
{
    private static readonly DateTimeOffset Moment = new(2027, 1, 14, 8, 46, 20, Voorbeeld.Amsterdam);

    [TestMethod]
    public void Alleen_bewezen_gereed_is_groen_en_noemt_het_tijdstip()
    {
        var bewijs = new BewijsDto(
            [
                new BewijsLaagDto(BewijsLaagSoort.Netwerkproef, BewijsToestandDto.Geldig, Moment.AddMinutes(-40)),
                new BewijsLaagDto(BewijsLaagSoort.BureaubladenKlaar, BewijsToestandDto.Geldig, Moment.AddMinutes(-6)),
                new BewijsLaagDto(BewijsLaagSoort.KlaarVoorToegang, BewijsToestandDto.Geldig, Moment),
            ],
            true,
            Moment);

        var cut = Render<BewijsPoort>(p => p.Add(x => x.Bewijs, bewijs));

        Assert.AreEqual(1, cut.FindAll(".rise-groen").Count);
        StringAssert.Contains(cut.Find(".rise-bewijs__uitkomst").TextContent, "Bewezen gereed 08:46");
        Assert.AreEqual(3, cut.FindAll(".rise-bewijs__laag--geldig").Count);
    }

    [TestMethod]
    public void Een_ontbrekende_of_verouderde_laag_geeft_geen_groen()
    {
        var bewijs = new BewijsDto(
            [
                new BewijsLaagDto(BewijsLaagSoort.Netwerkproef, BewijsToestandDto.Geldig, Moment.AddMinutes(-40)),
                new BewijsLaagDto(BewijsLaagSoort.BureaubladenKlaar, BewijsToestandDto.Verouderd, Moment.AddMinutes(-90)),
                new BewijsLaagDto(BewijsLaagSoort.KlaarVoorToegang, BewijsToestandDto.Ontbreekt, null),
            ],
            false,
            null);

        var cut = Render<BewijsPoort>(p => p.Add(x => x.Bewijs, bewijs));

        Assert.AreEqual(0, cut.FindAll(".rise-groen").Count);
        Assert.AreEqual("Nog niet bewezen gereed", cut.Find(".rise-bewijs__uitkomst").TextContent.Trim());
        var toestanden = cut.FindAll(".rise-bewijs__toestand").Select(e => e.TextContent).ToArray();
        StringAssert.StartsWith(toestanden[0], "Geldig");
        StringAssert.StartsWith(toestanden[1], "Bewijs verouderd");
        Assert.AreEqual("Ontbreekt", toestanden[2]);
    }

    [TestMethod]
    public void Bewezen_zonder_tijdstip_telt_niet_als_bewijs()
    {
        var bewijs = new BewijsDto([new BewijsLaagDto(BewijsLaagSoort.Netwerkproef, BewijsToestandDto.Geldig, Moment)], true, null);

        var cut = Render<BewijsPoort>(p => p.Add(x => x.Bewijs, bewijs));

        Assert.AreEqual(0, cut.FindAll(".rise-groen").Count);
    }
}

[TestClass]
public sealed class LeeftijdBadgeTests : UiTestBasis
{
    private static readonly DateTimeOffset Bron = new(2027, 1, 14, 8, 52, 10, Voorbeeld.Amsterdam);

    private IRenderedComponent<LeeftijdBadge> Toon(int seconden) =>
        Render<LeeftijdBadge>(p => p.Add(x => x.ObservedAt, Bron).Add(x => x.Nu, Bron.AddSeconds(seconden)));

    [TestMethod]
    [DataRow(0, "vers")]
    [DataRow(89, "vers")]
    [DataRow(90, "aandacht")]
    [DataRow(119, "aandacht")]
    [DataRow(120, "onbekend")]
    [DataRow(600, "onbekend")]
    public void De_leeftijd_bepaalt_vers_aandacht_of_onbekend(int seconden, string verwacht)
    {
        Assert.AreEqual(verwacht, Toon(seconden).Find(".rise-leeftijd").GetAttribute("data-leeftijd"));
    }

    [TestMethod]
    public void Een_verse_waarde_noemt_het_bronmoment_en_de_leeftijd_in_minuten()
    {
        Assert.AreEqual("bijgewerkt 08:52:10 (± 1 min oud)", Toon(20).Find(".rise-leeftijd").TextContent.Trim());
        Assert.AreEqual("bijgewerkt 08:52:10 (± 2 min oud)", Toon(100).Find(".rise-leeftijd").TextContent.Trim());
    }

    [TestMethod]
    public void Een_verouderde_waarde_zegt_onbekend_en_noemt_de_laatste_waarde()
    {
        Assert.AreEqual("Onbekend: geen verse gegevens. Laatste waarde van 08:52:10.", Toon(130).Find(".rise-leeftijd").TextContent.Trim());
    }

    [TestMethod]
    public void De_leeftijd_komt_uit_het_bronmoment_en_niet_uit_het_moment_van_ophalen()
    {
        var oud = Leeftijd.Bepaal(Bron, Bron.AddSeconds(125));
        var vers = Leeftijd.Bepaal(Bron.AddSeconds(120), Bron.AddSeconds(125));

        Assert.AreEqual(LeeftijdToestand.Onbekend, oud);
        Assert.AreEqual(LeeftijdToestand.Vers, vers);
    }
}

[TestClass]
public sealed class CapaciteitsweerTests : UiTestBasis
{
    private static readonly IReadOnlyList<UurPuntDto> Uren =
    [
        new(8, 540, 720, 260, 0),
        new(9, 882, 720, 260, 162),
        new(10, 882, 720, 260, 162),
        new(12, 400, 720, 260, 0),
    ];

    [TestMethod]
    public void De_grafiek_heeft_een_zichtbare_tabel_met_dezelfde_getallen()
    {
        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, Uren).Add(x => x.Venster, new[] { 9, 10 }));

        Assert.AreEqual("true", cut.Find(".rise-weer__kolommen").GetAttribute("aria-hidden"));
        Assert.AreEqual("Toon als tabel", cut.Find("details.rise-weer__tabel summary").TextContent.Trim());
        Assert.AreEqual(0, cut.FindAll(".rise-visueel-verborgen:not(caption)").Count, "De tabel is zichtbaar voor wie de balken niet goed ziet.");
        var koppen = cut.FindAll("table thead th").Select(k => k.TextContent).ToArray();
        CollectionAssert.AreEqual(new[] { "Uur", "Vraag", "Aanbod op bewezen netwerken", "Voorwaardelijk aanbod", "Tekort" }, koppen);
        var rijen = cut.FindAll("table tbody tr").Select(r => r.TextContent).ToArray();
        Assert.AreEqual(4, rijen.Length);
        StringAssert.Contains(rijen[1], "09:00");
        StringAssert.Contains(rijen[1], "882");
        StringAssert.Contains(rijen[1], "720");
        StringAssert.Contains(rijen[1], "260");
        StringAssert.Contains(rijen[1], "162");
    }

    [TestMethod]
    public void Uren_met_een_tekort_zijn_gemarkeerd_ook_als_het_totaal_aanbod_genoeg_lijkt()
    {
        var uren = new List<UurPuntDto> { new(9, 948, 952, 0, 162), new(10, 100, 200, 0, 0) };

        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, uren).Add(x => x.Venster, new[] { 9, 10 }));

        var boven = cut.FindAll(".rise-weer__kolom--boven").Select(k => k.QuerySelector(".rise-weer__uur")!.TextContent).ToArray();
        CollectionAssert.AreEqual(new[] { "09" }, boven);
    }

    [TestMethod]
    public void Uren_waarin_de_vraag_boven_het_aanbod_ligt_zijn_gemarkeerd()
    {
        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, Uren).Add(x => x.Venster, new[] { 9, 10 }));

        var boven = cut.FindAll(".rise-weer__kolom--boven").Select(k => k.QuerySelector(".rise-weer__uur")!.TextContent).ToArray();
        CollectionAssert.AreEqual(new[] { "09", "10" }, boven);
    }

    [TestMethod]
    public void De_uren_van_het_gekozen_venster_staan_vet()
    {
        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, Uren).Add(x => x.Venster, new[] { 9, 10 }));

        var venster = cut.FindAll(".rise-weer__kolom--venster").Select(k => k.QuerySelector(".rise-weer__uur")!.TextContent).ToArray();
        CollectionAssert.AreEqual(new[] { "09", "10" }, venster);
    }

    [TestMethod]
    public void De_hoogte_van_een_balk_is_een_deel_van_de_schaal()
    {
        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, Uren).Add(x => x.Venster, new[] { 9, 10 }));

        // Hoogste waarde 882, schaal 1.000: 88,2 %.
        var vraag = cut.FindAll(".rise-weer__kolom")[1].QuerySelector(".rise-weer__vraag")!;
        Assert.AreEqual("height:88.2%", vraag.GetAttribute("style"));
    }

    [TestMethod]
    public void De_legenda_noemt_alle_vier_betekenissen()
    {
        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, Uren));

        var legenda = cut.Find(".rise-weer__legenda").TextContent;
        StringAssert.Contains(legenda, "vraag");
        StringAssert.Contains(legenda, "aanbod op bewezen netwerken");
        StringAssert.Contains(legenda, "voorwaardelijk aanbod");
        StringAssert.Contains(legenda, "vraag boven aanbod");
    }

    [TestMethod]
    public void Zonder_uren_geeft_de_grafiek_een_lege_schaal_en_geen_fout()
    {
        var cut = Render<Capaciteitsweer>(p => p.Add(x => x.Uren, []));

        Assert.AreEqual(0, cut.FindAll(".rise-weer__kolom").Count);
        Assert.AreEqual(0, cut.FindAll("table tbody tr").Count);
    }
}

[TestClass]
public sealed class OpmaakTests
{
    private static readonly Opmaak Nl = new(Taal.Nl);
    private static readonly Opmaak En = new(Taal.En);

    [TestMethod]
    public void Datums_en_tijden_zijn_nederlands_en_van_24_uur()
    {
        Assert.AreEqual("donderdag 14 januari", Nl.Datum(new DateOnly(2027, 1, 14)));
        Assert.AreEqual("do 14 jan", Nl.DatumKort(new DateOnly(2027, 1, 14)));
        Assert.AreEqual("09:00", Nl.Tijd(new TimeOnly(9, 0)));
        Assert.AreEqual("13:05", Nl.Tijd(new TimeOnly(13, 5)));
        Assert.AreEqual("08:52:10", Nl.Tijd(new DateTimeOffset(2027, 1, 14, 8, 52, 10, TimeSpan.FromHours(1))));
        Assert.AreEqual("08:52", Nl.TijdKort(new DateTimeOffset(2027, 1, 14, 8, 52, 10, TimeSpan.FromHours(1))));
    }

    [TestMethod]
    public void Getallen_hebben_een_komma_en_duizendtallen_een_punt()
    {
        Assert.AreEqual("99,6", Nl.Procent(0.996));
        Assert.AreEqual("91,4", Nl.Procent(0.914));
        Assert.AreEqual("0,5", Nl.Getal(0.5, 1));
        Assert.AreEqual("1.234", Nl.Aantal(1234));
        Assert.AreEqual("882", Nl.Aantal(882));
        Assert.AreEqual("1.000.000", Nl.Aantal(1_000_000));
    }

    [TestMethod]
    public void Engelse_datums_hebben_engelse_woorden_en_de_tijd_blijft_van_24_uur()
    {
        Assert.AreEqual("Thursday 14 January", En.Datum(new DateOnly(2027, 1, 14)));
        Assert.AreEqual("Thu 14 Jan", En.DatumKort(new DateOnly(2027, 1, 14)));
        Assert.AreEqual("13:05", En.Tijd(new TimeOnly(13, 5)));
        Assert.AreEqual("08:52:10", En.Tijd(new DateTimeOffset(2027, 1, 14, 8, 52, 10, TimeSpan.FromHours(1))));
    }

    [TestMethod]
    public void Engelse_getallen_hebben_een_punt_en_duizendtallen_een_komma()
    {
        Assert.AreEqual("99.6", En.Procent(0.996));
        Assert.AreEqual("0.5", En.Getal(0.5, 1));
        Assert.AreEqual("1,234", En.Aantal(1234));
        Assert.AreEqual("882", En.Aantal(882));
        Assert.AreEqual("1,000,000", En.Aantal(1_000_000));
    }

    [TestMethod]
    public void Elke_dag_en_maand_heeft_een_eigen_naam_in_beide_talen()
    {
        foreach (var opmaak in new[] { Nl, En })
        {
            var dagen = Enumerable.Range(0, 7).Select(i => opmaak.Datum(new DateOnly(2027, 1, 10).AddDays(i))).Select(d => d.Split(' ')[0]).Distinct().Count();
            var maanden = Enumerable.Range(1, 12).Select(m => opmaak.Datum(new DateOnly(2027, m, 1)).Split(' ')[2]).Distinct().Count();

            Assert.AreEqual(7, dagen);
            Assert.AreEqual(12, maanden);
        }
    }
}
