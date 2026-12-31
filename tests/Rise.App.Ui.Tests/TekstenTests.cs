using System.Collections;
using System.Globalization;
using System.Resources;
using System.Text.RegularExpressions;
using Rise.App.Contracts;
using Rise.App.Design;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

/// <summary>
/// De teksten van de app staan in twee taalbestanden, Nederlands eerst en Engels erbij. Deze tests bewaken dat de twee
/// bestanden bij elkaar passen en dat elke sleutel die de code gebruikt ook bestaat (en andersom).
/// </summary>
[TestClass]
public sealed partial class TekstenTests
{
    private static readonly string Wortel = ZoekWortel();

    private static string ZoekWortel()
    {
        var map = new DirectoryInfo(AppContext.BaseDirectory);
        while (map is not null && !File.Exists(Path.Combine(map.FullName, "Rise.App.sln")))
        {
            map = map.Parent;
        }

        return map?.FullName ?? throw new InvalidOperationException("Rise.App.sln is niet gevonden boven " + AppContext.BaseDirectory);
    }

    internal static IReadOnlyDictionary<string, string> Lees(string basisNaam, System.Reflection.Assembly? assembly = null)
    {
        var resources = new ResourceManager(basisNaam, assembly ?? typeof(Teksten).Assembly);
        var set = resources.GetResourceSet(CultureInfo.InvariantCulture, createIfNotExists: true, tryParents: false)
            ?? throw new InvalidOperationException($"Het taalbestand {basisNaam} ontbreekt.");
        var teksten = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (DictionaryEntry regel in set)
        {
            teksten[(string)regel.Key] = (string)regel.Value!;
        }

        return teksten;
    }

    private static readonly IReadOnlyDictionary<string, string> Nl = Lees("Rise.App.Design.Resources.Teksten_nl");
    private static readonly IReadOnlyDictionary<string, string> En = Lees("Rise.App.Design.Resources.Teksten_en");

    [GeneratedRegex(@"\{(\d+)\}")]
    private static partial Regex Plaats();

    // De enums waarvan de waarden een woord op het scherm krijgen. Een uitkomst "Ok" is geen melding en heeft er geen.
    private static IEnumerable<string> EnumSleutels() =>
        Enum.GetValues<Taal>().Select(Teksten.Sleutel)
            .Concat(Enum.GetValues<StatusTaal>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<BewijsLaagSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<BewijsToestandDto>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<BeperkingsFactor>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<VoorwaardeSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<OnbekendReden>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ProfielFilter>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<AgendaUitkomst>().Where(u => u != AgendaUitkomst.Ok).Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<LeesUitkomst>().Where(u => u != LeesUitkomst.Ok).Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<BerichtSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<RiseApp>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ActieSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ZoekSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<BewijsStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ExamenFase>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<FeedVoorwaardeToestand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<TijdlijnStap>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<StapStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<GoedkeuringSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<EffectSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<VoorzieningSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<NetwerkStatus>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<MetingStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<QuotumStatus>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<Uitsluiting>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<PlekToestand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<PlekPunt>().Where(p => p != PlekPunt.Geen).Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<AutopilotNiveau>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<RedenCode>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<SubRedenCode>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ZoekKenmerk>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ZoekHandeling>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<BesluitOptie>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<IncidentOptie>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<GoedkeurRol>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<GoedkeurDoel>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<AkkoordStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ProfielRegel>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<LicentieVorm>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<Installatiemethode>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<AppStatus>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<HardwareKlasse>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<VersieStap>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<VersieStatus>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<ProefPunt>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<StudentStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<RapportOnderdeel>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<RegelStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<OpruimSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<AuditSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<StartStap>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<StartVoorwaarde>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<GezondheidsOnderdeel>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<OnderdeelStand>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<WakkerStap>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<KoppelingSoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<StandaardTaal>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<GroepWoord>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<PlekWoord>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<PrivacySoort>().Select(Teksten.Sleutel))
            .Concat(Enum.GetValues<PrivacyUitkomst>().Select(Teksten.Sleutel));

    private static IEnumerable<string> SleutelsUitDeCode()
    {
        var bestanden = new[] { "Rise.App.Design", "Rise.App.Web" }
            .SelectMany(p => Directory.GetFiles(Path.Combine(Wortel, "src", p), "*.*", SearchOption.AllDirectories))
            .Where(b => (b.EndsWith(".razor", StringComparison.Ordinal) || b.EndsWith(".cs", StringComparison.Ordinal))
                && !b.Contains($"{Path.DirectorySeparatorChar}obj{Path.DirectorySeparatorChar}", StringComparison.Ordinal)
                && !b.Contains($"{Path.DirectorySeparatorChar}bin{Path.DirectorySeparatorChar}", StringComparison.Ordinal));
        var patroon = new Regex(@"(?:\bT\[|\bZoek\()""([A-Za-z0-9_]+)""", RegexOptions.CultureInvariant);
        return bestanden.SelectMany(b => patroon.Matches(File.ReadAllText(b)).Select(m => m.Groups[1].Value)).Distinct(StringComparer.Ordinal);
    }

    [TestMethod]
    public void Nederlands_en_Engels_hebben_dezelfde_sleutels()
    {
        CollectionAssert.AreEquivalent(
            Nl.Keys.OrderBy(k => k, StringComparer.Ordinal).ToArray(),
            En.Keys.OrderBy(k => k, StringComparer.Ordinal).ToArray(),
            "Alleen in het Nederlands: " + string.Join(", ", Nl.Keys.Except(En.Keys)) + "; alleen in het Engels: " + string.Join(", ", En.Keys.Except(Nl.Keys)));
    }

    [TestMethod]
    public void Elke_tekst_heeft_in_beide_talen_dezelfde_plaatsen_voor_getallen_en_namen()
    {
        var verschillen = Nl.Keys.Where(k => En.ContainsKey(k)).Where(k =>
        {
            var nl = Plaats().Matches(Nl[k]).Select(m => m.Groups[1].Value).Distinct().OrderBy(x => x, StringComparer.Ordinal);
            var en = Plaats().Matches(En[k]).Select(m => m.Groups[1].Value).Distinct().OrderBy(x => x, StringComparer.Ordinal);
            return !nl.SequenceEqual(en);
        }).ToArray();

        Assert.AreEqual(0, verschillen.Length, "Andere plaatsen in het Nederlands en het Engels: " + string.Join(", ", verschillen));
    }

    [TestMethod]
    public void Geen_tekst_is_leeg_en_een_tekst_die_met_een_spatie_begint_of_eindigt_is_een_voegwoord()
    {
        var spatie = new[] { "Lijst_Scheiding", "Lijst_Laatste", "Voorwaardelijk_Voegwoord" };
        foreach (var (taal, teksten) in new[] { ("nl", Nl), ("en", En) })
        {
            foreach (var (sleutel, tekst) in teksten)
            {
                Assert.IsFalse(string.IsNullOrWhiteSpace(tekst), $"{taal}: {sleutel} is leeg.");
                if (!spatie.Contains(sleutel))
                {
                    Assert.AreEqual(tekst.Trim(), tekst, $"{taal}: {sleutel} begint of eindigt met een spatie.");
                }
            }
        }
    }

    [TestMethod]
    public void Elke_sleutel_die_de_code_gebruikt_staat_in_beide_taalbestanden()
    {
        var ontbreekt = SleutelsUitDeCode().Concat(EnumSleutels()).Distinct(StringComparer.Ordinal)
            .Where(k => !Nl.ContainsKey(k) || !En.ContainsKey(k))
            .OrderBy(k => k, StringComparer.Ordinal)
            .ToArray();

        Assert.AreEqual(0, ontbreekt.Length, "Sleutels zonder tekst in beide talen: " + string.Join(", ", ontbreekt));
    }

    [TestMethod]
    public void Elke_sleutel_in_de_taalbestanden_wordt_gebruikt()
    {
        var gebruikt = SleutelsUitDeCode().Concat(EnumSleutels()).ToHashSet(StringComparer.Ordinal);

        var ongebruikt = Nl.Keys.Where(k => !gebruikt.Contains(k)).OrderBy(k => k, StringComparer.Ordinal).ToArray();

        Assert.AreEqual(0, ongebruikt.Length, "Sleutels die nergens worden gebruikt: " + string.Join(", ", ongebruikt));
    }

    [TestMethod]
    public void De_niet_gevonden_zin_heeft_precies_een_plaats_voor_de_verwijzing()
    {
        foreach (var (taal, teksten) in new[] { ("nl", Nl), ("en", En) })
        {
            var plaatsen = Plaats().Matches(teksten["NietGevonden_Tekst"]).Select(m => m.Value).ToArray();

            CollectionAssert.AreEqual(new[] { "{0}" }, plaatsen, $"{taal}: de pagina knipt de zin op {{0}} en zet daar de verwijzing.");
        }
    }

    [TestMethod]
    public void De_vijf_uitkomsten_hebben_in_elke_taal_een_eigen_woord_en_groen_hoort_er_niet_bij()
    {
        foreach (var taal in new[] { Taal.Nl, Taal.En })
        {
            var teksten = new Teksten(new TaalKeuze { Huidig = taal });
            var woorden = Enum.GetValues<StatusTaal>().Select(s => teksten.Woord(s)).ToList();

            Assert.AreEqual(5, woorden.Distinct().Count(), $"{taal}: de woorden verschillen niet.");
            Assert.IsFalse(
                woorden.Any(w => new[] { "groen", "gereed", "green", "ready" }.Any(v => w.Contains(v, StringComparison.OrdinalIgnoreCase))),
                $"{taal}: een uitkomst klinkt als bewijs.");
        }
    }

    [TestMethod]
    public void Een_ontbrekende_sleutel_geeft_de_sleutel_zelf_zodat_de_fout_zichtbaar_is()
    {
        var teksten = new Teksten(new TaalKeuze { Huidig = Taal.En });

        Assert.AreEqual("Bestaat_Niet", teksten["Bestaat_Niet"]);
    }

    [TestMethod]
    public void De_taal_van_de_keuze_bepaalt_de_tekst_zonder_dat_de_pagina_opnieuw_wordt_opgebouwd()
    {
        var keuze = new TaalKeuze();
        var teksten = new Teksten(keuze);

        Assert.AreEqual("In orde", teksten.Woord(StatusTaal.OpDoel));
        keuze.Huidig = Taal.En;
        Assert.AreEqual("On target", teksten.Woord(StatusTaal.OpDoel));
        Assert.AreEqual(Taal.En, teksten.Opmaak.Taal);
    }

    [TestMethod]
    public void Argumenten_komen_op_hun_plaats_en_een_opsomming_volgt_de_taal()
    {
        var nl = new Teksten(new TaalKeuze { Huidig = Taal.Nl });
        var en = new Teksten(new TaalKeuze { Huidig = Taal.En });

        Assert.AreEqual("Nodig van 09:00 tot 12:00", nl["Kpi_Vraag_Label", "09:00", "12:00"]);
        Assert.AreEqual("Demand, 09:00 to 12:00", en["Kpi_Vraag_Label", "09:00", "12:00"]);
        Assert.AreEqual(string.Empty, nl.Lijst([]));
        Assert.AreEqual("a", nl.Lijst(["a"]));
        Assert.AreEqual("a en b", nl.Lijst(["a", "b"]));
        Assert.AreEqual("a, b en c", nl.Lijst(["a", "b", "c"]));
        Assert.AreEqual("a, b and c", en.Lijst(["a", "b", "c"]));
    }
}
