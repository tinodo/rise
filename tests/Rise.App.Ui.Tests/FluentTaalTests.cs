using System.Collections;
using System.Globalization;
using System.Resources;
using Microsoft.FluentUI.AspNetCore.Components;
using Rise.App.Design;

namespace Rise.App.Ui.Tests;

/// <summary>De eigen teksten van Fluent UI (zoals "Hide this message") volgen de gekozen taal van RISE.</summary>
[TestClass]
public sealed class FluentTaalTests
{
    private const string FluentTeksten = "Microsoft.FluentUI.AspNetCore.Components.Localization.LanguageResource";

    private static IReadOnlyDictionary<string, string> FluentSleutels()
    {
        var resources = new ResourceManager(FluentTeksten, typeof(FluentButton).Assembly);
        var set = resources.GetResourceSet(CultureInfo.InvariantCulture, createIfNotExists: true, tryParents: false)
            ?? throw new InvalidOperationException("De taalbestanden van Fluent zijn niet gevonden.");
        var teksten = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (DictionaryEntry regel in set)
        {
            teksten[(string)regel.Key] = (string)regel.Value!;
        }

        return teksten;
    }

    [TestMethod]
    public void In_het_nederlands_spreekt_fluent_nederlands_en_in_het_engels_zijn_eigen_engels()
    {
        var keuze = new TaalKeuze();
        IFluentLocalizer localizer = new FluentTaal(keuze);

        Assert.AreEqual("Dit bericht verbergen", localizer["MessageBar_Dismiss"]);
        Assert.AreEqual("Pagina 2 van 5", localizer["Paginator_Status", 2, 5]);
        keuze.Huidig = Taal.En;
        Assert.AreEqual("Hide this message", localizer["MessageBar_Dismiss"]);
        Assert.AreEqual("Page 2 of 5", localizer["Paginator_Status", 2, 5]);
    }

    [TestMethod]
    public void Elke_tekst_van_fluent_heeft_een_nederlandse_vertaling_en_er_staat_niets_in_wat_fluent_niet_kent()
    {
        var fluent = FluentSleutels();
        var nederlands = TekstenTests.Lees("Rise.App.Design.Resources.Fluent_nl");

        var zonderVertaling = fluent.Keys.Except(nederlands.Keys).OrderBy(k => k, StringComparer.Ordinal).ToArray();
        var onbekend = nederlands.Keys.Except(fluent.Keys).OrderBy(k => k, StringComparer.Ordinal).ToArray();

        // Een nieuwe versie van Fluent kan teksten toevoegen. Dan staat hier welke vertaling er nog bij moet.
        Assert.AreEqual(0, zonderVertaling.Length, "Zonder Nederlandse vertaling: " + string.Join(", ", zonderVertaling));
        Assert.AreEqual(0, onbekend.Length, "Kent Fluent niet meer: " + string.Join(", ", onbekend));
    }

    [TestMethod]
    public void De_vertalingen_van_fluent_hebben_dezelfde_plaatsen_als_het_origineel()
    {
        var fluent = FluentSleutels();
        var nederlands = TekstenTests.Lees("Rise.App.Design.Resources.Fluent_nl");
        var plaats = new System.Text.RegularExpressions.Regex(@"\{(\d+)\}");

        var verschillen = nederlands.Keys.Where(fluent.ContainsKey).Where(k =>
            !plaats.Matches(fluent[k]).Select(m => m.Value).Distinct().OrderBy(x => x, StringComparer.Ordinal)
                .SequenceEqual(plaats.Matches(nederlands[k]).Select(m => m.Value).Distinct().OrderBy(x => x, StringComparer.Ordinal))).ToArray();

        Assert.AreEqual(0, verschillen.Length, "Andere plaatsen dan het origineel: " + string.Join(", ", verschillen));
    }
}
