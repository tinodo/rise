using System.Text.Json;
using System.Text.Json.Nodes;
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

    [TestMethod]
    public void RisePlan_Requirements_TooSmallSubnet_SaysWhatIsFreeReservedAndUsable()
    {
        var folder = CopySampleCatalog();
        try
        {
            // The smallest subnet in Azure: 3 of its 8 addresses are free.
            ChangeCatalogSubnets(
                folder,
                text => new Regex("\"limit\": 251, \"current\": 11")
                    .Replace(text, "\"limit\": 3, \"current\": 0", 1));

            var (exitCode, output, error) = Run(["--catalog-dir", folder], replaceCatalog: true);

            Assert.AreEqual(0, exitCode, error);
            StringAssert.Contains(
                output,
                "Subnet rg-network/vnet-swedencentral/avd doet niet mee: "
                + "te klein: 3 vrij, reserve 10, 0 bruikbaar.");
            Assert.IsFalse(
                output.Contains("\nAdvies\n", StringComparison.Ordinal),
                "The other subnets are enough: there is nothing to advise.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_NotEnoughAddresses_AdvisesAnExtraOrALargerSubnet()
    {
        var folder = CopySampleCatalog();
        try
        {
            // 59 addresses, 40 in use and a reserve of 10: 9 usable per subnet, 27 in all.
            ChangeCatalogSubnets(
                folder,
                text => text.Replace(
                    "\"limit\": 251, \"current\": 11",
                    "\"limit\": 59, \"current\": 40",
                    StringComparison.Ordinal));

            var (exitCode, output, error) = Run(["--catalog-dir", folder], replaceCatalog: true);

            Assert.AreEqual(0, exitCode, error);
            StringAssert.Contains(output, "\nAdvies\n");
            StringAssert.Contains(
                output,
                "De subnetten die meedoen hebben samen 27 adressen bruikbaar; "
                + "het examen heeft er minstens 60 nodig (één per VM). "
                + "Wijs een extra subnet aan, of laat het netwerkteam een subnet vergroten.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_AddressAdvice_FollowsTheNumberOfSubnetsThatTakePart()
    {
        // One subnet of the three: 9 usable addresses (59 free after 40 in use, reserve 10).
        var one = JsonNode.Parse(File.ReadAllText(Path.Combine(Sample, "subnets.json")))!.AsArray();
        while (one.Count > 1)
        {
            one.RemoveAt(1);
        }

        var folder = CopySampleCatalog();
        try
        {
            ChangeCatalogSubnets(
                folder,
                text => text.Replace(
                    "\"limit\": 251, \"current\": 11",
                    "\"limit\": 59, \"current\": 40",
                    StringComparison.Ordinal));
            var singular = RunWithChangedFile("subnets.json", one.ToJsonString(), folder);
            Assert.AreEqual(0, singular.ExitCode, singular.Error);
            StringAssert.Contains(
                singular.Output,
                "Het subnet dat meedoet heeft 9 adressen bruikbaar; "
                + "het examen heeft er minstens 60 nodig (één per VM). "
                + "Wijs een extra subnet aan, of laat het netwerkteam het subnet vergroten.");

            // Every subnet too small: none takes part.
            ChangeCatalogSubnets(
                folder,
                text => text.Replace(
                    "\"limit\": 59, \"current\": 40",
                    "\"limit\": 3, \"current\": 0",
                    StringComparison.Ordinal));
            var none = Run(["--catalog-dir", folder], replaceCatalog: true);
            Assert.AreEqual(0, none.ExitCode, none.Error);
            StringAssert.Contains(
                none.Output,
                "Geen subnet heeft bruikbare adressen; "
                + "het examen heeft er minstens 60 nodig (één per VM). "
                + "Wijs een groter subnet aan, of laat het netwerkteam een subnet vergroten.");
            Assert.IsFalse(
                none.Output.Contains("RISE ruimte om uit te wijken", StringComparison.Ordinal),
                "No subnet takes part, so there is no region to speak of.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_SubnetsInOneRegion_SayThatRiseCannotMoveAway()
    {
        var all = Run();
        Assert.AreEqual(0, all.ExitCode, all.Error);
        Assert.IsFalse(
            all.Output.Contains("RISE ruimte om uit te wijken", StringComparison.Ordinal),
            "Three regions take part.");
        Assert.IsFalse(
            all.Output.Contains("\nAdvies\n", StringComparison.Ordinal),
            "The sample has nothing to advise.");

        var array = JsonNode.Parse(File.ReadAllText(Path.Combine(Sample, "subnets.json")))!.AsArray();
        while (array.Count > 1)
        {
            array.RemoveAt(1);
        }

        var single = RunWithChangedFile("subnets.json", array.ToJsonString());
        Assert.AreEqual(0, single.ExitCode, single.Error);
        StringAssert.Contains(
            single.Output,
            "Het subnet dat meedoet ligt in swedencentral. "
            + "Heeft Azure daar geen plek, dan kan RISE nergens anders heen. "
            + "Een aangewezen subnet in een andere regio geeft RISE ruimte om uit te wijken.");

        // Three subnets that all lie in one region.
        var folder = CopySampleCatalog();
        try
        {
            ChangeCatalogSubnets(
                folder,
                text => text
                    .Replace("\"germanywestcentral\"", "\"swedencentral\"", StringComparison.Ordinal)
                    .Replace("\"northeurope\"", "\"swedencentral\"", StringComparison.Ordinal));
            var plural = Run(["--catalog-dir", folder], replaceCatalog: true);
            Assert.AreEqual(0, plural.ExitCode, plural.Error);
            StringAssert.Contains(
                plural.Output,
                "Alle subnetten die meedoen liggen in swedencentral. "
                + "Heeft Azure daar geen plek, dan kan RISE nergens anders heen.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_Intake_LeavesOutWhatIsNotReadyOrDelegated_AndWarnsAboutTheRest()
    {
        var folder = CopySampleCatalog();
        try
        {
            ChangeCatalogSubnets(folder, text =>
            {
                var array = JsonNode.Parse(text)!.AsArray();
                array[0]!["intake"]!["provisioningState"] = "Updating";
                array[1]!["intake"]!["delegations"] = new JsonArray("Microsoft.Web/serverFarms");
                array[1]!["intake"]!["customDnsServers"] = 1;
                array[2]!["intake"]!["peeringsNotInSync"] = 2;
                return array.ToJsonString();
            });

            var text = Run(["--catalog-dir", folder], replaceCatalog: true);
            Assert.AreEqual(0, text.ExitCode, text.Error);
            StringAssert.Contains(
                text.Output,
                "Subnet rg-network/vnet-swedencentral/avd doet niet mee: "
                + "het subnet staat in Azure op 'Updating' in plaats van 'Succeeded'.");
            StringAssert.Contains(
                text.Output,
                "Subnet rg-network/vnet-germanywestcentral/avd doet niet mee: "
                + "het subnet is gedelegeerd aan Microsoft.Web/serverFarms; RISE plaatst daar geen VM's.");
            Assert.IsFalse(
                text.Output.Contains("/subscriptions/", StringComparison.Ordinal),
                "A subnet is shown by group, network and name: the subscription stays out of the text.");
            StringAssert.Contains(
                text.Output,
                "Intake (gelezen uit Azure): afgekeurd: het subnet staat in Azure op 'Updating' in plaats van 'Succeeded'.");
            StringAssert.Contains(
                text.Output,
                "Intake (gelezen uit Azure): afgekeurd: het subnet is gedelegeerd aan Microsoft.Web/serverFarms. "
                + "Ook let op: het virtuele netwerk gebruikt eigen DNS-servers (1); "
                + "deze lezing zegt niet of de namen oplossen.");
            StringAssert.Contains(
                text.Output,
                "Intake (gelezen uit Azure): waarschuwing: het virtuele netwerk gebruikt eigen DNS-servers (2); "
                + "deze lezing zegt niet of de namen oplossen; "
                + "2 peerings zijn niet verbonden of niet in sync.");

            var json = Run(["--catalog-dir", folder, "--format", "json"], replaceCatalog: true);
            Assert.AreEqual(0, json.ExitCode, json.Error);
            using var document = JsonDocument.Parse(json.Output);
            var reasons = document.RootElement.GetProperty("excluded")
                .EnumerateArray()
                .Select(item => item.GetProperty("reason").GetString())
                .ToArray();
            CollectionAssert.IsSubsetOf(new[] { "subnetNotReady", "subnetDelegated" }, reasons);
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_IntakeWithoutAStateFromAzure_SaysThatAzureGivesNone()
    {
        var folder = CopySampleCatalog();
        try
        {
            ChangeCatalogSubnets(folder, text =>
            {
                var array = JsonNode.Parse(text)!.AsArray();
                array[0]!["intake"]!["provisioningState"] = "Unknown";
                return array.ToJsonString();
            });

            var (exitCode, output, error) = Run(["--catalog-dir", folder], replaceCatalog: true);

            Assert.AreEqual(0, exitCode, error);
            StringAssert.Contains(
                output,
                "Subnet rg-network/vnet-swedencentral/avd doet niet mee: "
                + "Azure geeft geen provisioningState voor dit subnet.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_UnprovenSubnets_AdviseOnlyWhatThePlanCanUse()
    {
        var array = JsonNode.Parse(File.ReadAllText(Path.Combine(Sample, "subnets.json")))!.AsArray();
        array[1]!["proof"] = "notProven";
        array[2]!["proof"] = "notProven";

        // One proven region cannot hold 60 VMs: the plan falls back to all subnets, so three regions take part.
        var fallback = RunWithChangedFile("subnets.json", array.ToJsonString());
        Assert.AreEqual(0, fallback.ExitCode, fallback.Error);
        StringAssert.Contains(fallback.Output, "het plan kan nog niet starten");
        Assert.IsFalse(
            fallback.Output.Contains("RISE ruimte om uit te wijken", StringComparison.Ordinal));

        // 20 VMs fit in the one proven region: the plan leaves the others out and can only use that region.
        var folder = Path.Combine(Path.GetTempPath(), "rise-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var requirements = JsonNode.Parse(File.ReadAllText(Path.Combine(Sample, "requirements.json")))!.AsObject();
            requirements["requiredVms"] = 20;
            var requirementsPath = Path.Combine(folder, "requirements.json");
            var subnetsPath = Path.Combine(folder, "subnets.json");
            File.WriteAllText(requirementsPath, requirements.ToJsonString());
            File.WriteAllText(subnetsPath, array.ToJsonString());
            var output = new StringWriter { NewLine = "\n" };
            var error = new StringWriter { NewLine = "\n" };

            var exitCode = RisePlanApplication.Run(
                [
                    "--requirements",
                    requirementsPath,
                    "--subnets",
                    subnetsPath,
                    "--catalog-dir",
                    Path.Combine(Sample, "catalog"),
                ],
                output,
                error);

            Assert.AreEqual(0, exitCode, error.ToString());
            StringAssert.Contains(output.ToString(), "2 subnetten doen niet mee");
            StringAssert.Contains(
                output.ToString(),
                "Het subnet dat meedoet ligt in swedencentral.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void RisePlan_Requirements_CatalogWithoutIntake_StillWorks_AndSaysThatTheDataIsMissing()
    {
        var folder = CopySampleCatalog();
        try
        {
            ChangeCatalogSubnets(
                folder,
                text => new Regex(",\\s*\"intake\":\\s*\\{[^}]*\\}").Replace(text, string.Empty));

            var (exitCode, output, error) = Run(["--catalog-dir", folder], replaceCatalog: true);

            Assert.AreEqual(0, exitCode, error);
            Assert.IsFalse(output.Contains("Intake (gelezen uit Azure)", StringComparison.Ordinal));
            StringAssert.Contains(
                output,
                "Van 3 subnetten ontbreken de intakegegevens in de catalogus. "
                + "Haal de catalogus opnieuw op met tools\\Collect-AzureCatalog.ps1.");
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    [DataRow("provisioningState")]
    [DataRow("delegations")]
    [DataRow("customDnsServers")]
    [DataRow("peeringsNotInSync")]
    public void RisePlan_Requirements_IntakeWithAFieldMissing_IsRefused(string field)
    {
        var folder = CopySampleCatalog();
        try
        {
            ChangeCatalogSubnets(folder, text =>
            {
                var array = JsonNode.Parse(text)!.AsArray();
                Assert.IsTrue(array[0]!["intake"]!.AsObject().Remove(field));
                return array.ToJsonString();
            });

            var (exitCode, output, error) = Run(["--catalog-dir", folder], replaceCatalog: true);

            Assert.AreEqual(2, exitCode);
            Assert.AreEqual(string.Empty, output);
            StringAssert.Contains(error, "intake." + field);
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    private static void ChangeCatalogSubnets(string folder, Func<string, string> change)
    {
        var path = Path.Combine(folder, "subnets.json");
        var text = File.ReadAllText(path);
        var changed = change(text);
        Assert.AreNotEqual(text, changed);
        File.WriteAllText(path, changed);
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
        string content,
        string? catalogDirectory = null)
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
                    catalogDirectory ?? Path.Combine(Sample, "catalog"),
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
