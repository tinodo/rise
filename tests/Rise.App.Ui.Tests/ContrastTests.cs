using System.Globalization;
using System.Text.RegularExpressions;

namespace Rise.App.Ui.Tests;

/// <summary>
/// Contrast uit de eigen opmaak: elk tekstkleurpaar in de css, met de terugvalwaarden van Fluents lichte thema,
/// haalt 4,5 : 1 (WCAG 1.4.3). Informatieve vlakken en lijnen halen 3 : 1 (1.4.11). De uitzonderingen staan
/// hieronder met de reden. Het donkere thema komt uit de tokens van Fluent zelf.
/// </summary>
[TestClass]
public sealed partial class ContrastTests
{
    // De ondergronden van de app in het lichte thema: kaart (colorNeutralBackground1) en pagina (colorNeutralBackground2).
    private static readonly string[] Ondergronden = ["#ffffff", "#fafafa"];

    // Decoratief of met een tekstueel equivalent: het spoor van de ring, de grijze balken en de lichte balken
    // staan ook in de verborgen tabel en de legenda onder de grafiek.
    private static readonly string[] Uitzonderingen =
    [
        ".rise-ring__spoor",
        ".rise-weer__aanbod",
        ".rise-weer__voorwaardelijk",
    ];

    private static readonly string[] InformatieveVlakken =
    [
        ".rise-ring__vulling",
        ".rise-ring__doel",
        ".rise-weer__vraag",
        ".rise-weer__sleutel.rise-weer__boven",
        ".rise-weer__kolom--boven .rise-weer__vraag",
        ".rise-ring--onder-doel .rise-ring__vulling",
    ];

    [GeneratedRegex(@"([^{}@]+)\{([^{}]*)\}")]
    private static partial Regex Regel();

    [GeneratedRegex(@"(?<![-\w])(?<naam>color|background|background-color|stroke|border-color)\s*:\s*(?<waarde>[^;]+)")]
    private static partial Regex Verklaring();

    [GeneratedRegex(@"var\(\s*--[\w-]+\s*,\s*(?<hex>#[0-9a-fA-F]{3,8})\s*\)|(?<hex>#[0-9a-fA-F]{3,8})")]
    private static partial Regex Kleur();

    private static string Css(string naam)
    {
        var tekst = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Css", naam));
        return Regex.Replace(tekst, @"/\*.*?\*/", string.Empty, RegexOptions.Singleline);
    }

    private static string? Waarde(string blok, string eigenschap)
    {
        foreach (Match m in Verklaring().Matches(blok))
        {
            if (m.Groups["naam"].Value == eigenschap)
            {
                var kleur = Kleur().Match(m.Groups["waarde"].Value);
                return kleur.Success ? kleur.Groups["hex"].Value : null;
            }
        }

        return null;
    }

    private static double Luminantie(string hex)
    {
        var h = hex.TrimStart('#');
        if (h.Length == 3)
        {
            h = string.Concat(h.Select(c => $"{c}{c}"));
        }

        double Kanaal(int start)
        {
            var c = int.Parse(h.AsSpan(start, 2), NumberStyles.HexNumber, CultureInfo.InvariantCulture) / 255.0;
            return c <= 0.03928 ? c / 12.92 : Math.Pow((c + 0.055) / 1.055, 2.4);
        }

        return 0.2126 * Kanaal(0) + 0.7152 * Kanaal(2) + 0.0722 * Kanaal(4);
    }

    internal static double Contrast(string a, string b)
    {
        var (hoog, laag) = (Math.Max(Luminantie(a), Luminantie(b)), Math.Min(Luminantie(a), Luminantie(b)));
        return (hoog + 0.05) / (laag + 0.05);
    }

    [TestMethod]
    public void De_contrastberekening_klopt_voor_bekende_paren()
    {
        Assert.AreEqual(21.0, Contrast("#000000", "#ffffff"), 0.01);
        Assert.AreEqual(1.0, Contrast("#777777", "#777777"), 0.001);
        Assert.AreEqual(4.48, Contrast("#777777", "#ffffff"), 0.02);
    }

    [TestMethod]
    [DataRow("rise.css")]
    public void Elk_tekstkleurpaar_in_de_opmaak_haalt_vier_komma_vijf_tegen_zijn_ondergrond(string bestand)
    {
        var gecontroleerd = 0;
        var fouten = new List<string>();
        foreach (Match regel in Regel().Matches(Css(bestand)))
        {
            var kleur = Waarde(regel.Groups[2].Value, "color");
            if (kleur is null)
            {
                continue;
            }

            var achtergrond = Waarde(regel.Groups[2].Value, "background") ?? Waarde(regel.Groups[2].Value, "background-color");
            foreach (var ondergrond in achtergrond is null ? Ondergronden : [achtergrond])
            {
                gecontroleerd++;
                var verhouding = Contrast(kleur, ondergrond);
                if (verhouding < 4.5)
                {
                    fouten.Add($"{regel.Groups[1].Value.Trim()}: {kleur} op {ondergrond} is {verhouding:F2} : 1");
                }
            }
        }

        Assert.IsTrue(gecontroleerd > 0, $"Geen enkel tekstkleurpaar gevonden in {bestand}.");
        Assert.AreEqual(0, fouten.Count, string.Join(Environment.NewLine, fouten));
    }

    [TestMethod]
    public void De_informatieve_vlakken_en_lijnen_halen_drie_tegen_een_witte_ondergrond()
    {
        var css = Css("rise.css");
        var gecontroleerd = new List<string>();
        var fouten = new List<string>();
        foreach (Match regel in Regel().Matches(css))
        {
            foreach (var selector in regel.Groups[1].Value.Split(',', StringSplitOptions.TrimEntries))
            {
                if (!InformatieveVlakken.Contains(selector) || Uitzonderingen.Contains(selector))
                {
                    continue;
                }

                var kleur = Waarde(regel.Groups[2].Value, "stroke") ?? Waarde(regel.Groups[2].Value, "background");
                if (kleur is null)
                {
                    continue;
                }

                gecontroleerd.Add(selector);
                var verhouding = Contrast(kleur, "#ffffff");
                if (verhouding < 3.0)
                {
                    fouten.Add($"{selector}: {kleur} op #ffffff is {verhouding:F2} : 1");
                }
            }
        }

        CollectionAssert.IsSubsetOf(new[] { ".rise-ring__vulling", ".rise-ring__doel", ".rise-weer__vraag" }, gecontroleerd);
        Assert.AreEqual(0, fouten.Count, string.Join(Environment.NewLine, fouten));
    }

    [TestMethod]
    public void Groen_staat_alleen_in_de_opmaak_van_bewijs()
    {
        var css = Css("rise.css");
        var regels = Regel().Matches(css).Cast<Match>().Where(r => r.Groups[2].Value.Contains("StatusSuccess", StringComparison.Ordinal)).ToList();

        var selectors = regels.SelectMany(r => r.Groups[1].Value.Split(',', StringSplitOptions.TrimEntries)).ToList();

        // Groen is bewijs (.rise-groen, alleen in BewijsUitkomst) en de standen Goed, Gezond en Bewezen.
        CollectionAssert.AreEquivalent(
            new[]
            {
                ".rise-groen",
                ".rise-bewijs__laag--geldig svg",
                ".rise-stand[data-stand=\"Goed\"]",
                ".rise-stand[data-stand=\"Gezond\"]",
                ".rise-stand[data-stand=\"Bewezen\"]",
                ".rise-tijdlijn__stap[data-stand=\"Bewezen\"]::before",
            },
            selectors);
    }

    [GeneratedRegex(@"(?<naam>--[\w-]+)\s*:\s*(?<waarde>[^;]+);")]
    private static partial Regex Eigenschap();

    private static Dictionary<string, string> Eigenschappen(string css, string selector)
    {
        var blok = Regel().Matches(css).Cast<Match>().Single(r => r.Groups[1].Value.Trim() == selector);
        return Eigenschap().Matches(blok.Groups[2].Value).ToDictionary(m => m.Groups["naam"].Value, m => m.Groups["waarde"].Value.Trim(), StringComparer.Ordinal);
    }

    private static string Oplossen(IReadOnlyDictionary<string, string> thema, IReadOnlyDictionary<string, string> ramp, string token)
    {
        var waarde = thema[token];
        var verwijzing = Regex.Match(waarde, @"^var\((?<naam>--[\w-]+)\)$");
        return verwijzing.Success ? ramp[verwijzing.Groups["naam"].Value] : waarde;
    }

    // De neutrale waarden zijn die van het Fluent-thema: colorNeutralBackground1 en colorNeutralForegroundOnBrand.
    private static IEnumerable<(string Tekst, string Ondergrond, double Minimum, string Naam)> Paren(
        IReadOnlyDictionary<string, string> thema,
        IReadOnlyDictionary<string, string> ramp,
        string kaart)
    {
        string T(string token) => Oplossen(thema, ramp, token);

        yield return (T("--colorBrandForeground1"), kaart, 4.5, "merktekst op de ondergrond");
        yield return (T("--colorBrandForeground2"), kaart, 4.5, "merktekst 2 op de ondergrond");
        yield return (T("--colorBrandForegroundLink"), kaart, 4.5, "link op de ondergrond");
        yield return (T("--colorBrandForegroundLinkHover"), kaart, 4.5, "link bij aanwijzen op de ondergrond");
        yield return (T("--colorBrandForeground1"), T("--colorBrandBackground2"), 4.5, "merktekst op de merkondergrond");
        yield return ("#ffffff", T("--colorBrandBackground"), 4.5, "witte tekst op een merkvlak (knop)");
        yield return (T("--colorBrandStroke1"), kaart, 3.0, "merklijn en merkvlak in grafieken op de ondergrond");
    }

    [TestMethod]
    public void De_merktokens_van_het_licht_en_het_donkere_thema_halen_het_contrast()
    {
        var css = Css("rise.css");
        var licht = Eigenschappen(css, "body");
        var donker = Eigenschappen(css, "body[data-theme=\"dark\"]");
        var ramp = licht.Where(p => p.Key.StartsWith("--rise-brand-", StringComparison.Ordinal)).ToDictionary(p => p.Key, p => p.Value);
        var fouten = new List<string>();
        var aantal = 0;

        foreach (var (naam, thema, kaart) in new[] { ("licht", licht, "#ffffff"), ("donker", donker, "#292929") })
        {
            foreach (var (tekst, ondergrond, minimum, uitleg) in Paren(thema, ramp, kaart))
            {
                aantal++;
                var verhouding = Contrast(tekst, ondergrond);
                if (verhouding < minimum)
                {
                    fouten.Add($"{naam}: {uitleg}: {tekst} op {ondergrond} is {verhouding:F2} : 1 (minimaal {minimum:F1})");
                }
            }
        }

        Assert.AreEqual(16, ramp.Count, "De petrolramp heeft 16 stappen.");
        Assert.AreEqual(14, aantal);
        Assert.AreEqual(0, fouten.Count, string.Join(Environment.NewLine, fouten));
    }

    [TestMethod]
    public void Zonder_gekozen_thema_geldt_op_een_donker_systeem_hetzelfde_merkthema_als_donker()
    {
        var css = Css("rise.css");
        var donker = Eigenschappen(css, "body[data-theme=\"dark\"]");
        var systeem = Eigenschappen(css, "body:not([data-theme])");

        CollectionAssert.AreEquivalent(donker.ToList(), systeem.ToList());
    }

    [TestMethod]
    public void Het_licht_en_het_donkere_thema_zetten_dezelfde_merktokens()
    {
        var css = Css("rise.css");
        var licht = Eigenschappen(css, "body").Keys.Where(k => !k.StartsWith("--rise-brand-", StringComparison.Ordinal)).ToArray();
        var donker = Eigenschappen(css, "body[data-theme=\"dark\"]").Keys.ToArray();

        CollectionAssert.AreEquivalent(licht, donker);
    }
}
