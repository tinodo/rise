using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Plan;

namespace Rise.Core.Tests;

[TestClass]
public sealed class RequirementsPlanCliTests
{
    private static readonly string Sample = Path.Combine(
        AppContext.BaseDirectory,
        "Samples",
        "requirements-demo");

    private const string SampleSubscription = "00000000-0000-0000-0000-000000000101";

    private const string SampleImage = "MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest";

    [TestMethod]
    public void RisePlan_Requirements_ChoosesSizesZonesAndRegionsItself()
    {
        var (exitCode, output, error) = Run("--format", "json");

        Assert.AreEqual(0, exitCode, error);
        using var document = JsonDocument.Parse(output);
        var root = document.RootElement;
        Assert.AreEqual("feasibleWithTarget", root.GetProperty("outcome").GetString());
        Assert.IsFalse(root.GetProperty("canStartWithoutDecision").GetBoolean());
        Assert.AreEqual(0, root.GetProperty("shortfallVms").GetInt64());
        var allocations = root.GetProperty("allocations").EnumerateArray().ToArray();
        Assert.AreEqual(
            root.GetProperty("totalVms").GetInt64(),
            allocations.Sum(item => item.GetProperty("vms").GetInt64()));
        var prices = allocations
            .Select(item => item.GetProperty("expectedPricePerHour").GetDecimal())
            .ToArray();
        CollectionAssert.AreEqual(
            prices.Order().ToArray(),
            prices,
            "De VM's staan in de volgorde van de aanvragen: de goedkoopste eerst.");
        Assert.IsTrue(
            allocations.Select(item => item.GetProperty("region").GetString()).Distinct().Count() >= 2);
        Assert.IsTrue(
            allocations.Select(item => item.GetProperty("vmSize").GetString()).Distinct().Count() >= 2);
        Assert.AreEqual(3, root.GetProperty("summaries").GetArrayLength());
        Assert.IsTrue(root.GetProperty("probability").GetDouble() >= root.GetProperty("targetProbability").GetDouble());
        Assert.IsTrue(root.GetProperty("findings").EnumerateArray().Any(item =>
            item.GetProperty("kind").GetString() == "notProvenAtScale"));
        Assert.IsTrue(allocations.All(item =>
            item.GetProperty("vmSize").GetString()!.StartsWith("Standard_", StringComparison.Ordinal)));
    }

    [TestMethod]
    public void RisePlan_Requirements_TextIsDutchAndStartsWithTheOutcome()
    {
        var (exitCode, output, error) = Run();

        Assert.AreEqual(0, exitCode, error);
        var lines = output.Split('\n');
        Assert.AreEqual("RISE: keuze van VM-maten, zones en regio's", lines[0]);
        Assert.AreEqual(
            "Uitkomst: het plan past binnen de quota, de subnetten en de andere capaciteitsgrenzen en haalt de doelkans.",
            lines[1]);
        StringAssert.Contains(output, "start pas na een besluit van een mens");
        StringAssert.Contains(output, "Hoe de keuze versmalt");
        StringAssert.Contains(output, "in de volgorde waarin RISE de VM's aanvraagt: de goedkoopste eerst");
        StringAssert.Contains(output, "northeurope");
        StringAssert.Contains(output, "Wat blijft er over als een domein helemaal uitvalt");
    }

    [TestMethod]
    public void RisePlan_Requirements_NamesTheImageAndTheDiskControllerOfEveryAllocation()
    {
        var json = Run("--format", "json");
        Assert.AreEqual(0, json.ExitCode, json.Error);
        using var document = JsonDocument.Parse(json.Output);
        var allocations = document.RootElement.GetProperty("allocations").EnumerateArray().ToArray();
        Assert.IsTrue(allocations.Length > 0);
        Assert.IsTrue(allocations.All(item =>
            item.GetProperty("image").GetString() == SampleImage));
        Assert.IsTrue(allocations.All(item =>
            item.GetProperty("diskControllerType").GetString() == "SCSI"));

        var text = Run();
        Assert.AreEqual(0, text.ExitCode, text.Error);
        StringAssert.Contains(text.Output, "Aangewezen images");
        StringAssert.Contains(text.Output, SampleImage + ": schijfcontrollers SCSI en NVMe.");
        StringAssert.Contains(text.Output, "Regio | Maat | Zone | VM's | Uurprijs | Schijfcontroller");
    }

    [TestMethod]
    public void RisePlan_Requirements_TheImageAloneDecidesWhetherNvmeOnlySizesFit()
    {
        var folder = CopySampleCatalog();
        try
        {
            MakeEverySizeNvmeOnly(folder);
            var images = Path.Combine(folder, "images.json");

            File.WriteAllText(images, ImageFacts("SCSI"));
            var scsiOnly = Run(["--catalog-dir", folder, "--format", "json"], replaceCatalog: true);
            Assert.AreEqual(0, scsiOnly.ExitCode, scsiOnly.Error);
            using (var document = JsonDocument.Parse(scsiOnly.Output))
            {
                Assert.AreEqual("infeasible", document.RootElement.GetProperty("outcome").GetString());
                Assert.AreEqual(0, document.RootElement.GetProperty("allocations").GetArrayLength());
            }

            File.Delete(images);
            var noImage = Run(["--catalog-dir", folder, "--format", "json"], replaceCatalog: true);
            Assert.AreEqual(0, noImage.ExitCode, noImage.Error);
            using (var document = JsonDocument.Parse(noImage.Output))
            {
                Assert.AreEqual("infeasible", document.RootElement.GetProperty("outcome").GetString());
            }

            foreach (var controllers in new[] { "NVMe", "SCSI, NVMe" })
            {
                File.WriteAllText(images, ImageFacts(controllers));
                var nvme = Run(["--catalog-dir", folder, "--format", "json"], replaceCatalog: true);
                Assert.AreEqual(0, nvme.ExitCode, nvme.Error);
                using var document = JsonDocument.Parse(nvme.Output);
                Assert.AreEqual("feasibleWithTarget", document.RootElement.GetProperty("outcome").GetString(), controllers);
                var allocations = document.RootElement.GetProperty("allocations").EnumerateArray().ToArray();
                Assert.IsTrue(allocations.Length > 0, controllers);
                Assert.IsTrue(
                    allocations.All(item => item.GetProperty("diskControllerType").GetString() == "NVMe"),
                    controllers);
            }
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    [DataRow("imageSupportsNvme", "true")]
    [DataRow("imageSupportsScsi", "false")]
    public void RisePlan_Requirements_RefusesAHumanChoiceOfDiskController(
        string field,
        string value)
    {
        var text = File.ReadAllText(Path.Combine(Sample, "requirements.json"));
        var changed = text.Replace(
            "\"requiredVms\": 60,",
            $"\"requiredVms\": 60, \"{field}\": {value},",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile(
            "requirements.json",
            changed);

        Assert.AreEqual(2, exitCode);
        Assert.AreEqual(string.Empty, output);
        StringAssert.Contains(error, field);
        StringAssert.Contains(error, "blijkt uit het image zelf");
    }

    [TestMethod]
    public void RisePlan_Requirements_UnknownDiskControllerInTheImageFacts_IsRefused()
    {
        var folder = CopySampleCatalog();
        try
        {
            File.WriteAllText(Path.Combine(folder, "images.json"), ImageFacts("IDE"));

            var (exitCode, output, error) = Run(
                ["--catalog-dir", folder],
                replaceCatalog: true);

            Assert.AreEqual(2, exitCode);
            Assert.AreEqual(string.Empty, output);
            StringAssert.Contains(error, "images.json");
            StringAssert.Contains(error, "IDE");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_ImageReplicas_LimitTheRegions()
    {
        var folder = CopySampleCatalog();
        try
        {
            File.WriteAllText(
                Path.Combine(folder, "images.json"),
                ImageFacts("SCSI, NVMe", ["Sweden Central", "Germany West Central"]));

            var json = Run(["--catalog-dir", folder, "--format", "json"], replaceCatalog: true);
            Assert.AreEqual(0, json.ExitCode, json.Error);
            using var document = JsonDocument.Parse(json.Output);
            var regions = document.RootElement.GetProperty("allocations")
                .EnumerateArray()
                .Select(item => item.GetProperty("region").GetString()!)
                .Distinct()
                .Order()
                .ToArray();
            Assert.IsTrue(regions.Length > 0);
            CollectionAssert.IsSubsetOf(regions, new[] { "germanywestcentral", "swedencentral" });
            Assert.IsTrue(document.RootElement.GetProperty("excluded").EnumerateArray().Any(item =>
                item.GetProperty("reason").GetString() == "noImageInRegion"));

            var text = Run(["--catalog-dir", folder], replaceCatalog: true);
            Assert.AreEqual(0, text.ExitCode, text.Error);
            StringAssert.Contains(
                text.Output,
                SampleImage + ": schijfcontrollers SCSI en NVMe; gerepliceerd naar germanywestcentral, swedencentral.");
            StringAssert.Contains(
                text.Output,
                "doet niet mee: geen aangewezen image is naar deze regio gerepliceerd.");

            File.WriteAllText(
                Path.Combine(folder, "images.json"),
                ImageFacts("SCSI", ["West-Europe"]));
            var invalid = Run(["--catalog-dir", folder], replaceCatalog: true);
            Assert.AreEqual(2, invalid.ExitCode);
            StringAssert.Contains(invalid.Error, "images.json");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_NoImageInAnyRegion_SaysWhy()
    {
        var folder = CopySampleCatalog();
        try
        {
            File.WriteAllText(
                Path.Combine(folder, "images.json"),
                ImageFacts("SCSI", ["francecentral"]));

            var (exitCode, output, error) = Run(["--catalog-dir", folder], replaceCatalog: true);

            Assert.AreEqual(0, exitCode, error);
            StringAssert.Contains(output, "omdat geen aangewezen image naar hun regio is gerepliceerd");
            StringAssert.Contains(output, "Uitkomst: ");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    [DataRow("vmSize", "\"Standard_D4s_v5\"")]
    [DataRow("region", "\"swedencentral\"")]
    [DataRow("zones", "[\"1\"]")]
    public void RisePlan_Requirements_RefusesSizeRegionAndZone(
        string field,
        string value)
    {
        var text = File.ReadAllText(Path.Combine(Sample, "requirements.json"));
        var changed = text.Replace(
            "\"requiredVms\": 60,",
            $"\"requiredVms\": 60, \"{field}\": {value},",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile(
            "requirements.json",
            changed);

        Assert.AreEqual(2, exitCode);
        Assert.AreEqual(string.Empty, output);
        StringAssert.Contains(error, "geen VM-maat, regio of zone");
        StringAssert.Contains(error, field);
    }

    [TestMethod]
    public void RisePlan_Requirements_RefusesARegionInTheSubnets()
    {
        var text = File.ReadAllText(Path.Combine(Sample, "subnets.json"));
        var changed = text.Replace(
            "\"proof\": \"proven\"",
            "\"proof\": \"proven\", \"region\": \"swedencentral\"",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile("subnets.json", changed);

        Assert.AreEqual(2, exitCode);
        Assert.AreEqual(string.Empty, output);
        StringAssert.Contains(error, "volgen uit het virtuele netwerk in Azure");
    }

    [TestMethod]
    public void RisePlan_Requirements_SubnetWithoutFactsFromAzure_IsRefused()
    {
        var text = File.ReadAllText(Path.Combine(Sample, "subnets.json"));
        var changed = text.Replace(
            "vnet-northeurope",
            "vnet-unknown",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile("subnets.json", changed);

        Assert.AreEqual(2, exitCode);
        Assert.AreEqual(string.Empty, output);
        StringAssert.Contains(error, "ontbreken de gegevens uit Azure");
    }

    [TestMethod]
    public void RisePlan_Requirements_RefusesGpuFamilyNamesInTheRequirements()
    {
        var text = File.ReadAllText(Path.Combine(Sample, "requirements.json"));
        var changed = text.Replace(
            "\"gpu\": { \"required\": false }",
            "\"gpu\": { \"required\": true, \"supportedFamilyPatterns\": [\"^x$\"] }",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile(
            "requirements.json",
            changed);

        Assert.AreEqual(2, exitCode);
        Assert.AreEqual(string.Empty, output);
        StringAssert.Contains(error, "onbekend JSON-veld");
        StringAssert.Contains(error, "supportedFamilyPatterns");
    }

    [TestMethod]
    public void RisePlan_Requirements_UnfinishedCollectorRun_IsRefused()
    {
        var folder = Path.Combine(Path.GetTempPath(), "rise-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            File.WriteAllText(
                Path.Combine(folder, RequirementsInputReader.IncompleteMarker),
                "running");

            var (exitCode, output, error) = Run("--catalog-dir", folder, replaceCatalog: true);

            Assert.AreEqual(2, exitCode);
            Assert.AreEqual(string.Empty, output);
            StringAssert.Contains(error, "niet compleet");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_RegionMissingFromTheManifest_IsRefused()
    {
        var folder = Path.Combine(Path.GetTempPath(), "rise-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            File.Copy(
                Path.Combine(Sample, "catalog", "subnets.json"),
                Path.Combine(folder, "subnets.json"));
            File.WriteAllText(
                Path.Combine(folder, "collected.json"),
                Manifest(SampleSubscription, ["swedencentral"], ["swedencentral"]));

            var (exitCode, output, error) = Run("--catalog-dir", folder, replaceCatalog: true);

            Assert.AreEqual(2, exitCode);
            Assert.AreEqual(string.Empty, output);
            StringAssert.Contains(error, "geen afgeronde gegevens in collected.json");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_ManifestMustCoverTheSubscriptionAndTheRegionAndThePrices()
    {
        var folder = CopySampleCatalog();
        try
        {
            string[] regions = ["swedencentral", "germanywestcentral", "northeurope"];
            var manifest = Path.Combine(folder, "collected.json");

            File.WriteAllText(manifest, Manifest(SampleSubscription, regions, regions));
            var complete = Run("--catalog-dir", folder, replaceCatalog: true);
            Assert.AreEqual(0, complete.ExitCode, complete.Error);

            File.WriteAllText(
                manifest,
                Manifest("00000000-0000-0000-0000-000000000102", regions, regions));
            var otherSubscription = Run("--catalog-dir", folder, replaceCatalog: true);
            Assert.AreEqual(2, otherSubscription.ExitCode);
            Assert.AreEqual(string.Empty, otherSubscription.Output);
            StringAssert.Contains(otherSubscription.Error, "geen afgeronde gegevens in collected.json");

            File.WriteAllText(manifest, Manifest(SampleSubscription, regions, []));
            var withoutPrices = Run("--catalog-dir", folder, replaceCatalog: true);
            Assert.AreEqual(2, withoutPrices.ExitCode);
            Assert.AreEqual(string.Empty, withoutPrices.Output);
            StringAssert.Contains(withoutPrices.Error, "zonder -SkipPrices");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_ReservedAddresses_AreSubtractedFromTheUsableAddresses()
    {
        var text = File.ReadAllText(Path.Combine(Sample, "subnets.json"));
        var changed = text.Replace(
            "\"egressPath\": \"hub-sweden\",",
            "\"egressPath\": \"hub-sweden\", \"reservedAddresses\": 100,",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile("subnets.json", changed);

        Assert.AreEqual(0, exitCode, error);
        StringAssert.Contains(
            output,
            "regio swedencentral; uitgaand pad hub-sweden; proefstart geslaagd; 127 adressen bruikbaar.");
        StringAssert.Contains(
            output,
            "regio germanywestcentral; uitgaand pad hub-germany; proefstart geslaagd; 227 adressen bruikbaar.");
    }

    [TestMethod]
    public void RisePlan_Requirements_UnprovenSubnets_AreNotQualified()
    {
        var text = File.ReadAllText(Path.Combine(Sample, "subnets.json"));
        var changed = text.Replace(
            "\"proof\": \"proven\"",
            "\"proof\": \"notProven\"",
            StringComparison.Ordinal);

        var (exitCode, output, error) = RunWithChangedFile("subnets.json", changed);

        Assert.AreEqual(0, exitCode, error);
        StringAssert.Contains(output, "het plan kan nog niet starten");
        StringAssert.Contains(output, "heeft nog geen geslaagde proefstart");
    }

    [TestMethod]
    public void RisePlan_Requirements_MissingCatalogFile_NamesTheFile()
    {
        var empty = Path.Combine(Path.GetTempPath(), "rise-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(empty);
        try
        {
            var (noFacts, _, noFactsError) = Run(
                "--catalog-dir",
                empty,
                replaceCatalog: true);
            Assert.AreEqual(2, noFacts);
            StringAssert.Contains(noFactsError, "subnets.json");
            StringAssert.Contains(noFactsError, "Collect-AzureCatalog.ps1");

            File.Copy(
                Path.Combine(Sample, "catalog", "subnets.json"),
                Path.Combine(empty, "subnets.json"));
            var (exitCode, output, error) = Run(
                "--catalog-dir",
                empty,
                replaceCatalog: true);

            Assert.AreEqual(2, exitCode);
            Assert.AreEqual(string.Empty, output);
            StringAssert.Contains(error, "skus.json");
            StringAssert.Contains(error, "Collect-AzureCatalog.ps1");
        }
        finally
        {
            Directory.Delete(empty, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_CannotBeCombinedWithTheOldForm()
    {
        var output = new StringWriter();
        var error = new StringWriter();

        var exitCode = RisePlanApplication.Run(
            [
                "--requirements",
                Path.Combine(Sample, "requirements.json"),
                "--exam",
                "exam.json",
            ],
            output,
            error);

        Assert.AreEqual(2, exitCode);
        StringAssert.Contains(error.ToString(), "kan niet samen met --requirements");
    }

    [TestMethod]
    public void RisePlan_Requirements_NeedsSubnetsAndCatalog()
    {
        var output = new StringWriter();
        var error = new StringWriter();

        var exitCode = RisePlanApplication.Run(
            ["--requirements", Path.Combine(Sample, "requirements.json")],
            output,
            error);

        Assert.AreEqual(2, exitCode);
        StringAssert.Contains(error.ToString(), "--subnets");
    }

    private static string CopySampleCatalog()
    {
        var folder = Path.Combine(Path.GetTempPath(), "rise-" + Guid.NewGuid().ToString("N"));
        var source = Path.Combine(Sample, "catalog");
        foreach (var file in Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories))
        {
            var target = Path.Combine(folder, Path.GetRelativePath(source, file));
            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            File.Copy(file, target);
        }

        return folder;
    }

    private static string ImageFacts(string controllers, string[]? regions = null)
    {
        var image = new Dictionary<string, object>
        {
            ["reference"] = SampleImage,
            ["features"] = new[] { new { name = "DiskControllerTypes", value = controllers } },
        };
        if (regions is not null)
        {
            image["regions"] = regions;
        }

        return JsonSerializer.Serialize(new[] { image });
    }

    private static void MakeEverySizeNvmeOnly(string catalog)
    {
        var files = Directory.EnumerateFiles(catalog, "skus.json", SearchOption.AllDirectories).ToArray();
        Assert.IsTrue(files.Length > 0);
        foreach (var file in files)
        {
            var text = File.ReadAllText(file);
            var changed = Regex.Replace(
                text,
                "(\"name\": \"DiskControllerTypes\",\\s*\"value\": )\"SCSI\"",
                "$1\"NVMe\"");
            Assert.AreNotEqual(text, changed, file);
            File.WriteAllText(file, changed);
        }
    }

    private static string Manifest(
        string subscription,
        string[] regions,
        string[] priceRegions)
    {
        return JsonSerializer.Serialize(new
        {
            sets = regions.Select(region => new { subscription, region }),
            prices = priceRegions.Select(region => new { region }),
        });
    }

    private static (int ExitCode, string Output, string Error) Run(
        params string[] extra)
    {
        return Run(extra, replaceCatalog: false);
    }

    private static (int ExitCode, string Output, string Error) Run(
        string option,
        string value,
        bool replaceCatalog)
    {
        return Run([option, value], replaceCatalog);
    }

    private static (int ExitCode, string Output, string Error) Run(
        string[] extra,
        bool replaceCatalog)
    {
        var arguments = new List<string>
        {
            "--requirements",
            Path.Combine(Sample, "requirements.json"),
            "--subnets",
            Path.Combine(Sample, "subnets.json"),
        };
        if (!replaceCatalog)
        {
            arguments.Add("--catalog-dir");
            arguments.Add(Path.Combine(Sample, "catalog"));
        }

        arguments.AddRange(extra);
        var output = new StringWriter { NewLine = "\n" };
        var error = new StringWriter { NewLine = "\n" };
        var exitCode = RisePlanApplication.Run(
            arguments.ToArray(),
            output,
            error);
        return (exitCode, output.ToString(), error.ToString());
    }

    private static (int ExitCode, string Output, string Error) RunWithChangedFile(
        string file,
        string content)
    {
        var folder = Path.Combine(Path.GetTempPath(), "rise-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var arguments = new Dictionary<string, string>
            {
                ["--requirements"] = Path.Combine(Sample, "requirements.json"),
                ["--subnets"] = Path.Combine(Sample, "subnets.json"),
            };
            var changed = Path.Combine(folder, file);
            File.WriteAllText(changed, content);
            arguments[file == "requirements.json" ? "--requirements" : "--subnets"] = changed;
            var output = new StringWriter { NewLine = "\n" };
            var error = new StringWriter { NewLine = "\n" };
            var exitCode = RisePlanApplication.Run(
                [
                    "--requirements",
                    arguments["--requirements"],
                    "--subnets",
                    arguments["--subnets"],
                    "--catalog-dir",
                    Path.Combine(Sample, "catalog"),
                ],
                output,
                error);
            return (exitCode, output.ToString(), error.ToString());
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }
}
