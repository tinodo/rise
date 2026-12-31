using System.Xml.Linq;

namespace Rise.App.Architecture.Tests;

/// <summary>
/// De lagen van de app staan vast: wat mag naar wat verwijzen. De regels lezen de projectbestanden, dus een
/// verkeerde verwijzing valt op voordat er code van wordt gebruikt.
/// </summary>
[TestClass]
public sealed class ArchitectuurTests
{
    private static readonly string Wortel = ZoekWortel();

    /// <summary>De enige host die in Azure draait; alleen die mag de Functions-worker gebruiken.</summary>
    private const string Hosting = "Rise.App.Host.Swa";

    private const string Functions = "Microsoft.Azure.Functions.";

    private static string ZoekWortel()
    {
        var map = new DirectoryInfo(AppContext.BaseDirectory);
        while (map is not null && !File.Exists(Path.Combine(map.FullName, "Rise.App.sln")))
        {
            map = map.Parent;
        }

        return map?.FullName ?? throw new InvalidOperationException("Rise.App.sln is niet gevonden boven " + AppContext.BaseDirectory);
    }

    private static IEnumerable<string> Projecten() =>
        Directory.GetDirectories(Path.Combine(Wortel, "src"), "Rise.App.*").Select(d => Path.GetFileName(d));

    private static (string[] Projecten, string[] Pakketten) Verwijzingen(string project)
    {
        var bestand = Path.Combine(Wortel, "src", project, project + ".csproj");
        var xml = XDocument.Load(bestand);
        var projecten = xml.Descendants("ProjectReference")
            .Select(e => Path.GetFileNameWithoutExtension((string)e.Attribute("Include")!))
            .OrderBy(n => n, StringComparer.Ordinal)
            .ToArray();
        var pakketten = xml.Descendants("PackageReference")
            .Select(e => (string)e.Attribute("Include")!)
            .OrderBy(n => n, StringComparer.Ordinal)
            .ToArray();
        return (projecten, pakketten);
    }

    [TestMethod]
    public void De_app_heeft_de_verwachte_projecten()
    {
        CollectionAssert.AreEquivalent(
            new[] { "Rise.App.Api", "Rise.App.Contracts", "Rise.App.Demo", "Rise.App.Design", "Rise.App.Domain", "Rise.App.Host.Dev", "Rise.App.Host.Swa", "Rise.App.Web" },
            Projecten().ToArray());
    }

    [TestMethod]
    public void Contracts_verwijst_nergens_naar()
    {
        var (projecten, pakketten) = Verwijzingen("Rise.App.Contracts");

        Assert.AreEqual(0, projecten.Length);
        Assert.AreEqual(0, pakketten.Length);
    }

    [TestMethod]
    public void Domain_kent_alleen_contracts_en_geen_pakketten_dus_geen_azure()
    {
        var (projecten, pakketten) = Verwijzingen("Rise.App.Domain");

        CollectionAssert.AreEqual(new[] { "Rise.App.Contracts" }, projecten);
        Assert.AreEqual(0, pakketten.Length);
    }

    [TestMethod]
    public void Api_kent_alleen_contracts_en_domain_en_geen_host_of_scherm()
    {
        var (projecten, pakketten) = Verwijzingen("Rise.App.Api");

        CollectionAssert.AreEqual(new[] { "Rise.App.Contracts", "Rise.App.Domain" }, projecten);
        Assert.AreEqual(0, pakketten.Length);
    }

    [TestMethod]
    public void Design_kent_alleen_contracts_en_fluent()
    {
        var (projecten, pakketten) = Verwijzingen("Rise.App.Design");

        CollectionAssert.AreEqual(new[] { "Rise.App.Contracts" }, projecten);
        CollectionAssert.AreEquivalent(
            new[] { "Microsoft.Extensions.Validation", "Microsoft.FluentUI.AspNetCore.Components", "Microsoft.FluentUI.AspNetCore.Components.Icons" },
            pakketten);
    }

    [TestMethod]
    public void Web_kent_alleen_contracts_en_design_en_dus_geen_api_domain_of_azure()
    {
        var (projecten, pakketten) = Verwijzingen("Rise.App.Web");

        CollectionAssert.AreEqual(new[] { "Rise.App.Contracts", "Rise.App.Design" }, projecten);
        CollectionAssert.AreEqual(new[] { "Microsoft.AspNetCore.Components.WebAssembly" }, pakketten);
    }

    [TestMethod]
    public void De_voorbeeldwereld_kent_alleen_de_api_de_contracten_en_het_domein()
    {
        var (projecten, pakketten) = Verwijzingen("Rise.App.Demo");

        CollectionAssert.AreEqual(new[] { "Rise.App.Api", "Rise.App.Contracts", "Rise.App.Domain" }, projecten);
        Assert.AreEqual(0, pakketten.Length);
    }

    [TestMethod]
    public void Alleen_de_ontwikkelhost_kent_api_en_web_samen()
    {
        var (projecten, _) = Verwijzingen("Rise.App.Host.Dev");

        CollectionAssert.AreEqual(new[] { "Rise.App.Api", "Rise.App.Demo", "Rise.App.Web" }, projecten);
        foreach (var project in Projecten().Where(p => p != "Rise.App.Host.Dev"))
        {
            Assert.IsFalse(Verwijzingen(project).Projecten.Contains("Rise.App.Host.Dev"), $"{project} verwijst naar de ontwikkelhost.");
        }
    }

    [TestMethod]
    public void De_hosting_kent_alleen_de_api_de_voorbeeldwereld_en_de_functions_worker()
    {
        var (projecten, pakketten) = Verwijzingen(Hosting);

        CollectionAssert.AreEqual(new[] { "Rise.App.Api", "Rise.App.Demo" }, projecten);
        CollectionAssert.AreEqual(
            new[] { "Microsoft.Azure.Functions.Worker", "Microsoft.Azure.Functions.Worker.Extensions.Http", "Microsoft.Azure.Functions.Worker.Sdk" },
            pakketten);
        foreach (var project in Projecten())
        {
            Assert.IsFalse(Verwijzingen(project).Projecten.Contains(Hosting), $"{project} verwijst naar de hosting.");
        }
    }

    [TestMethod]
    public void Geen_enkel_project_van_de_app_gebruikt_de_azure_sdk_of_code_van_de_engine()
    {
        foreach (var project in Projecten())
        {
            var (projecten, pakketten) = Verwijzingen(project);
            var azure = pakketten.Where(p => p.StartsWith("Azure.", StringComparison.OrdinalIgnoreCase) || p.StartsWith("Microsoft.Azure.", StringComparison.OrdinalIgnoreCase));
            if (project == Hosting)
            {
                azure = azure.Where(p => !p.StartsWith(Functions, StringComparison.Ordinal));
            }

            Assert.IsFalse(azure.Any(), $"{project} gebruikt de Azure SDK.");
            Assert.IsTrue(projecten.All(p => p.StartsWith("Rise.App.", StringComparison.Ordinal)), $"{project} verwijst naar code van de engine.");
        }
    }

    [TestMethod]
    public void De_engine_kent_de_app_niet()
    {
        foreach (var bestand in Directory.GetFiles(Path.Combine(Wortel, "src"), "*.csproj", SearchOption.AllDirectories)
                     .Where(b => !Path.GetFileName(b).StartsWith("Rise.App.", StringComparison.Ordinal)))
        {
            var tekst = File.ReadAllText(bestand);
            Assert.IsFalse(tekst.Contains("Rise.App.", StringComparison.Ordinal), $"{Path.GetFileName(bestand)} verwijst naar de app.");
        }
    }

    [TestMethod]
    public void Groen_wordt_alleen_in_de_bewijscomponent_gebruikt()
    {
        var bestanden = Projecten()
            .SelectMany(p => Directory.GetFiles(Path.Combine(Wortel, "src", p), "*.razor", SearchOption.AllDirectories))
            .Where(b => File.ReadAllText(b).Contains("rise-groen", StringComparison.Ordinal))
            .Select(b => Path.GetFileName(b))
            .ToArray();

        CollectionAssert.AreEqual(new[] { "BewijsUitkomst.razor" }, bestanden);
    }

    [TestMethod]
    public void De_broncode_van_de_app_noemt_geen_azure_sdk_geen_azure_adressen_en_geen_code_van_de_engine()
    {
        var verboden = new[]
        {
            @"\busing\s+Azure\.",
            @"Microsoft\.Azure\.",
            @"management\.azure\.com",
            @"core\.windows\.net",
            @"vault\.azure\.net",
            @"graph\.microsoft\.com",
            @"login\.microsoftonline\.com",
            @"\busing\s+Rise\.(Core|Plan|Azure|Runner|Sim|Simulation)\b",
        };
        var overtredingen = new List<string>();
        foreach (var project in Projecten())
        {
            var map = Path.Combine(Wortel, "src", project);
            var bestanden = Directory.GetFiles(map, "*.*", SearchOption.AllDirectories)
                .Where(b => b.EndsWith(".cs", StringComparison.Ordinal) || b.EndsWith(".razor", StringComparison.Ordinal) || b.EndsWith(".json", StringComparison.Ordinal) || b.EndsWith(".html", StringComparison.Ordinal) || b.EndsWith(".csproj", StringComparison.Ordinal))
                .Where(b => !b.Contains($"{Path.DirectorySeparatorChar}bin{Path.DirectorySeparatorChar}", StringComparison.Ordinal) && !b.Contains($"{Path.DirectorySeparatorChar}obj{Path.DirectorySeparatorChar}", StringComparison.Ordinal));
            foreach (var bestand in bestanden)
            {
                var tekst = File.ReadAllText(bestand);
                if (project == Hosting)
                {
                    tekst = tekst.Replace(Functions, string.Empty, StringComparison.Ordinal);
                }

                overtredingen.AddRange(verboden
                    .Where(patroon => System.Text.RegularExpressions.Regex.IsMatch(tekst, patroon))
                    .Select(patroon => $"{Path.GetRelativePath(Wortel, bestand)}: {patroon}"));
            }
        }

        Assert.AreEqual(0, overtredingen.Count, string.Join(Environment.NewLine, overtredingen));
    }
}
