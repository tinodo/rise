using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Selection;

namespace Rise.Core.Tests.Selection;

[TestClass]
public sealed class SkuCatalogParserTests
{
    private const string Subscription = SelectionTestData.SubscriptionA;

    private const string SizeList = """
        {
          "value": [
            {
              "resourceType": "virtualMachines",
              "name": "Standard_D4s_v5",
              "family": "standardDSv5Family",
              "locations": ["swedencentral"],
              "locationInfo": [
                {"location": "swedencentral", "zones": ["1", "2", "3"]}
              ],
              "capabilities": [
                {"name": "vCPUs", "value": "4"},
                {"name": "vCPUsAvailable", "value": "4"},
                {"name": "MemoryGB", "value": "16"},
                {"name": "HyperVGenerations", "value": "V1,V2"},
                {"name": "PremiumIO", "value": "True"},
                {"name": "CpuArchitectureType", "value": "x64"},
                {"name": "DiskControllerTypes", "value": "SCSI,NVMe"},
                {"name": "RetirementDateUtc", "value": "12/31/9999"}
              ],
              "restrictions": [
                {
                  "type": "Zone",
                  "values": ["swedencentral"],
                  "restrictionInfo": {
                    "locations": ["swedencentral"],
                    "zones": ["3"]
                  },
                  "reasonCode": "NotAvailableForSubscription"
                }
              ]
            },
            {
              "resourceType": "virtualMachines",
              "name": "Standard_E8s_v5",
              "family": "standardESv5Family",
              "locations": ["swedencentral"],
              "locationInfo": [
                {"location": "swedencentral", "zones": ["1", "2"]}
              ],
              "capabilities": [
                {"name": "vCPUs", "value": "8"},
                {"name": "vCPUsAvailable", "value": "4"},
                {"name": "MemoryGB", "value": "64.5"},
                {"name": "GPUs", "value": "1"},
                {"name": "HyperVGenerations", "value": "V2"},
                {"name": "CpuArchitectureType", "value": "Arm64"},
                {"name": "TrustedLaunchDisabled", "value": "True"},
                {"name": "ConfidentialComputingType", "value": "SNP"},
                {"name": "DiskControllerTypes", "value": "NVMe"},
                {"name": "RetirementDateUtc", "value": "01/31/2027"}
              ],
              "restrictions": [
                {
                  "type": "Location",
                  "values": ["swedencentral"],
                  "restrictionInfo": {
                    "locations": ["swedencentral"],
                    "zones": ["1", "2"]
                  },
                  "reasonCode": "NotAvailableForSubscription"
                }
              ]
            },
            {
              "resourceType": "virtualMachines",
              "name": "Standard_D4s_v5",
              "locations": ["westeurope"],
              "capabilities": [
                {"name": "vCPUs", "value": "4"},
                {"name": "MemoryGB", "value": "16"}
              ]
            },
            {
              "resourceType": "disks",
              "name": "Premium_LRS",
              "locations": ["swedencentral"]
            },
            {
              "resourceType": "virtualMachines",
              "name": "Standard_Broken",
              "locations": ["swedencentral"],
              "capabilities": [
                {"name": "MemoryGB", "value": "16"}
              ]
            }
          ]
        }
        """;

    [TestMethod]
    public void Parse_ZoneRestriction_LeavesTheOtherZones()
    {
        var catalog = SkuCatalogParser.Parse(
            Subscription,
            "swedencentral",
            SizeList,
            SelectionTestData.Retrieved);

        var size = catalog.Sizes.Single(item => item.Name == "Standard_D4s_v5");
        CollectionAssert.AreEqual(new[] { "1", "2", "3" }, size.Zones.ToArray());
        CollectionAssert.AreEqual(new[] { "3" }, size.RestrictedZones.ToArray());
        CollectionAssert.AreEqual(new[] { "1", "2" }, size.AvailableZones.ToArray());
        Assert.IsFalse(size.IsLocationRestricted);
        Assert.IsTrue(size.SupportsGeneration2);
        Assert.IsTrue(size.PremiumIo);
        Assert.IsTrue(size.SupportsScsi);
        Assert.IsTrue(size.SupportsNvme);
        Assert.IsNull(size.RetirementDate);
    }

    [TestMethod]
    public void Parse_TextCapabilities_AreReadAsValues()
    {
        var catalog = SkuCatalogParser.Parse(
            Subscription,
            "swedencentral",
            SizeList,
            SelectionTestData.Retrieved);

        var size = catalog.Sizes.Single(item => item.Name == "Standard_E8s_v5");
        Assert.AreEqual(8, size.VCpus);
        Assert.AreEqual(4, size.VCpusAvailable);
        Assert.AreEqual(64.5m, size.MemoryGiB);
        Assert.AreEqual(1m, size.GpuCount);
        Assert.AreEqual(CpuArchitecture.Arm64, size.Architecture);
        Assert.IsTrue(size.TrustedLaunchDisabled);
        Assert.IsTrue(size.ConfidentialComputing);
        Assert.IsTrue(size.SupportsNvme);
        Assert.IsFalse(size.SupportsScsi);
        Assert.IsTrue(size.IsLocationRestricted);
        Assert.AreEqual(new DateOnly(2027, 1, 31), size.RetirementDate);
    }

    [TestMethod]
    public void Parse_OtherLocationOtherTypeAndBrokenItem_AreNotSizes()
    {
        var catalog = SkuCatalogParser.Parse(
            Subscription,
            "Sweden Central",
            SizeList,
            SelectionTestData.Retrieved);

        CollectionAssert.AreEqual(
            new[] { "Standard_D4s_v5", "Standard_E8s_v5" },
            catalog.Sizes.Select(size => size.Name).ToArray());
        Assert.AreEqual("swedencentral", catalog.Region);
        Assert.AreEqual(1, catalog.SkippedItems);
    }

    [TestMethod]
    public void Parse_ZoneNumbersInValues_AreTheRestrictedZones()
    {
        const string json = """
            [
              {
                "resourceType": "virtualMachines",
                "name": "Standard_D4s_v5",
                "family": "standardDSv5Family",
                "locations": ["northeurope"],
                "locationInfo": [
                  {"location": "northeurope", "zones": ["1", "2", "3"]}
                ],
                "capabilities": [
                  {"name": "vCPUs", "value": "4"},
                  {"name": "MemoryGB", "value": "16"}
                ],
                "restrictions": [
                  {"type": "Zone", "values": ["1", "2"],
                   "reasonCode": "NotAvailableForSubscription"}
                ]
              }
            ]
            """;

        var catalog = SkuCatalogParser.Parse(
            Subscription,
            "northeurope",
            json,
            SelectionTestData.Retrieved);

        var size = catalog.Sizes.Single();
        CollectionAssert.AreEqual(new[] { "3" }, size.AvailableZones.ToArray());
        Assert.IsFalse(size.SupportsGeneration2);
        Assert.AreEqual(CpuArchitecture.Unknown, size.Architecture);
    }

    [TestMethod]
    public void Parse_RetirementDate_AcceptsTheFormsThatAzureAndPeopleUse()
    {
        static string Item(string name, string date)
        {
            return "{\"resourceType\":\"virtualMachines\",\"name\":\"" + name
                + "\",\"locations\":[\"swedencentral\"],\"capabilities\":["
                + "{\"name\":\"vCPUs\",\"value\":\"4\"},{\"name\":\"MemoryGB\",\"value\":\"16\"},"
                + "{\"name\":\"RetirementDateUtc\",\"value\":\"" + date + "\"}]}";
        }

        var json = "[" + string.Join(
            ",",
            Item("Standard_A", "01/31/2027"),
            Item("Standard_B", "01/31/2027 00:00:00"),
            Item("Standard_C", "2027-02-15"),
            Item("Standard_D", "2/3/2027"),
            Item("Standard_E", "12/31/9999"),
            Item("Standard_F", "not a date")) + "]";

        var catalog = SkuCatalogParser.Parse(
            Subscription,
            "swedencentral",
            json,
            SelectionTestData.Retrieved);

        var dates = catalog.Sizes.ToDictionary(
            size => size.Name,
            size => size.RetirementDate);
        Assert.AreEqual(new DateOnly(2027, 1, 31), dates["Standard_A"]);
        Assert.AreEqual(new DateOnly(2027, 1, 31), dates["Standard_B"]);
        Assert.AreEqual(new DateOnly(2027, 2, 15), dates["Standard_C"]);
        Assert.AreEqual(new DateOnly(2027, 2, 3), dates["Standard_D"]);
        Assert.IsNull(dates["Standard_E"]);
        Assert.IsNull(dates["Standard_F"]);
    }

    [TestMethod]
    public void Parse_RestrictionForAnotherLocation_IsIgnored()
    {
        const string json = """
            [
              {
                "resourceType": "virtualMachines",
                "name": "Standard_D4s_v5",
                "locations": ["swedencentral"],
                "capabilities": [
                  {"name": "vCPUs", "value": "4"},
                  {"name": "MemoryGB", "value": "16"}
                ],
                "restrictions": [
                  {"type": "Location", "values": ["westeurope"],
                   "reasonCode": "NotAvailableForSubscription"}
                ]
              }
            ]
            """;

        var catalog = SkuCatalogParser.Parse(
            Subscription,
            "swedencentral",
            json,
            SelectionTestData.Retrieved);

        Assert.IsFalse(catalog.Sizes.Single().IsLocationRestricted);
    }

    [TestMethod]
    public void Parse_NotAList_Throws()
    {
        Assert.ThrowsExactly<ArgumentException>(() =>
            SkuCatalogParser.Parse(
                Subscription,
                "swedencentral",
                "{\"name\": \"x\"}",
                SelectionTestData.Retrieved));
    }
}
