using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Selection;
using static Rise.Core.Tests.Selection.SelectionTestData;

namespace Rise.Core.Tests.Selection;

[TestClass]
public sealed class CandidateBuilderTests
{
    private static readonly WorkloadRequirements FourCores = new(4, 8, 16, 32);

    [TestMethod]
    public void Build_AnyRegionWithData_GivesCandidates_NoListExcludesARegion()
    {
        var regions = new[] { "northeurope", "swedencentral", "westeurope" };
        var subnets = regions.Select(region => Subnet(region, region)).ToArray();
        var catalogs = regions.Select(region =>
            Catalog(region, SubscriptionA, Size())).ToArray();
        var quotas = regions.Select(region =>
            Quota(region, families: [(DsFamily, 100, 0)])).ToArray();
        var prices = regions.Select(region =>
            Prices(region, ("Standard_D4s_v5", 0.2m))).ToArray();

        var set = CandidateBuilder.Build(
            FourCores,
            subnets,
            catalogs,
            quotas,
            prices);

        CollectionAssert.AreEquivalent(
            regions,
            set.Candidates.Select(candidate => candidate.Region).Distinct().ToArray());
        Assert.AreEqual(9, set.Candidates.Count);
        Assert.AreEqual(0, set.Exclusions.Count);
        Assert.IsTrue(set.Candidates.All(candidate => !candidate.NeedsCanary));
    }

    [TestMethod]
    public void Build_NarrowsDownInTheOrderOfTheDesign()
    {
        var sizes = new[]
        {
            Size("Standard_D4s_v5"),
            Size("Standard_D4as_v5", DasFamily, zones: ["1", "2", "3"], restrictions: [ZoneRestriction("2")]),
            Size("Standard_D8s_v5", vCpus: 8, memoryGiB: 32),
            Size("Standard_D4ds_v5", restrictions: [LocationRestriction()]),
            Size("Standard_D4ls_v5", "standardDLSv5Family"),
            Size("Standard_D4lds_v5", "standardDLDSv5Family", zones: []),
            Size("Standard_D4d_v5", "standardDDv5Family", zones: ["1", "2"], restrictions: [ZoneRestriction("1", "2")]),
            Size("Standard_D4_v5", "standardDv5Family"),
            Size("Standard_D2s_v5", vCpus: 2, memoryGiB: 8),
        };
        var catalog = Catalog("swedencentral", SubscriptionA, sizes);
        var quota = Quota(
            "swedencentral",
            regionalLimit: 100,
            regionalCurrent: 20,
            families:
            [
                (DsFamily, 100, 0),
                (DasFamily, 100, 0),
                ("standardDLSv5Family", 100, 98),
                ("standardDLDSv5Family", 100, 0),
                ("standardDDv5Family", 100, 0),
                ("standardDv5Family", 100, 0),
            ]);
        var prices = Prices(
            "swedencentral",
            ("Standard_D4s_v5", 0.2m),
            ("Standard_D4as_v5", 0.19m),
            ("Standard_D8s_v5", 0.4m),
            ("Standard_D4lds_v5", 0.18m),
            ("Standard_D4d_v5", 0.2m));

        var set = CandidateBuilder.Build(
            FourCores,
            [Subnet("sweden", "swedencentral")],
            [catalog],
            [quota],
            [prices]);

        var summary = set.Summaries.Single();
        Assert.AreEqual(9, summary.CatalogSizes);
        Assert.AreEqual(8, summary.FitSizes);
        Assert.AreEqual(1, summary.LocationRestricted);
        Assert.AreEqual(1, summary.NoQuota);
        Assert.AreEqual(1, summary.NoPrice);
        Assert.AreEqual(6, summary.RemainingSizes);
        Assert.AreEqual(1, summary.SizesWithoutZones);
        Assert.AreEqual(3 + 2 + 3 + 1 + 3, summary.SizeZoneCandidates);

        var ids = set.Candidates.Select(candidate => candidate.Id).ToArray();
        Assert.AreEqual(3 + 2 + 3 + 1, ids.Length);
        Assert.IsTrue(ids.Any(id => id.EndsWith("|1|standard_d4as_v5", StringComparison.Ordinal)));
        Assert.IsFalse(ids.Any(id => id.EndsWith("|2|standard_d4as_v5", StringComparison.Ordinal)));
        Assert.IsTrue(ids.Any(id => id.EndsWith("|none|standard_d4lds_v5", StringComparison.Ordinal)));

        var reasons = set.Exclusions.ToDictionary(
            exclusion => exclusion.SizeName,
            exclusion => exclusion.Reason);
        Assert.AreEqual(CandidateExclusionReason.LocationRestricted, reasons["Standard_D4ds_v5"]);
        Assert.AreEqual(CandidateExclusionReason.NoFamilyQuota, reasons["Standard_D4ls_v5"]);
        Assert.AreEqual(CandidateExclusionReason.AllZonesRestricted, reasons["Standard_D4d_v5"]);
        Assert.AreEqual(CandidateExclusionReason.NoPrice, reasons["Standard_D4_v5"]);
    }

    [TestMethod]
    public void Build_ZonalOnly_LeavesOutSizesWithoutZones()
    {
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            zonePolicy: ZonePolicy.ZonalOnly);
        var set = CandidateBuilder.Build(
            requirements,
            [Subnet("sweden", "swedencentral")],
            [Catalog("swedencentral", SubscriptionA, Size(zones: []))],
            [Quota("swedencentral", families: [(DsFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        Assert.AreEqual(0, set.Candidates.Count);
        Assert.AreEqual(
            CandidateExclusionReason.RegionalNotAllowed,
            set.Exclusions.Single().Reason);
    }

    [TestMethod]
    public void Build_SubnetStates_DecideWhoGetsCandidates()
    {
        var subnets = new[]
        {
            Subnet("proven", "swedencentral", proof: SubnetProof.Proven),
            Subnet("new", "swedencentral", proof: SubnetProof.NotProven),
            Subnet("failed", "swedencentral", proof: SubnetProof.Failed),
            Subnet("full", "swedencentral", ipLimit: 251, ipCurrent: 251),
            Subnet("nodata", "francecentral"),
        };

        var set = CandidateBuilder.Build(
            FourCores,
            subnets,
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [Quota("swedencentral", families: [(DsFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        Assert.AreEqual(2, set.Candidates.Count);
        Assert.IsFalse(set.Candidates.Single(c => c.Subnet.VirtualNetwork == "vnet-proven").NeedsCanary);
        Assert.IsTrue(set.Candidates.Single(c => c.Subnet.VirtualNetwork == "vnet-new").NeedsCanary);

        var reasons = set.Exclusions.ToDictionary(
            exclusion => exclusion.SubnetId.Split('/')[8],
            exclusion => exclusion.Reason);
        Assert.AreEqual(CandidateExclusionReason.SubnetFailed, reasons["vnet-failed"]);
        Assert.AreEqual(CandidateExclusionReason.SubnetFull, reasons["vnet-full"]);
        Assert.AreEqual(CandidateExclusionReason.NoCatalog, reasons["vnet-nodata"]);
    }

    [TestMethod]
    public void Build_IntakeThatBlocks_ExcludesTheSubnetWithItsOwnReason()
    {
        var subnets = new[]
        {
            Subnet("ready", "swedencentral", intake: new SubnetIntake("Succeeded")),
            Subnet("updating", "swedencentral", intake: new SubnetIntake("Updating")),
            Subnet(
                "delegated",
                "swedencentral",
                intake: new SubnetIntake("Succeeded", ["Microsoft.Web/serverFarms"])),
            Subnet(
                "warned",
                "swedencentral",
                intake: new SubnetIntake("Succeeded", customDnsServers: 2, peeringsNotInSync: 1)),
            Subnet("unread", "swedencentral"),
        };

        var set = CandidateBuilder.Build(
            FourCores,
            subnets,
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [Quota("swedencentral", families: [(DsFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        CollectionAssert.AreEquivalent(
            new[] { "vnet-ready", "vnet-warned", "vnet-unread" },
            set.Candidates.Select(c => c.Subnet.VirtualNetwork).Distinct().ToArray());
        var reasons = set.Exclusions.ToDictionary(
            exclusion => exclusion.SubnetId.Split('/')[8],
            exclusion => exclusion.Reason);
        Assert.AreEqual(2, reasons.Count);
        Assert.AreEqual(CandidateExclusionReason.SubnetNotReady, reasons["vnet-updating"]);
        Assert.AreEqual(CandidateExclusionReason.SubnetDelegated, reasons["vnet-delegated"]);
    }

    [TestMethod]
    public void Build_SubnetWithoutUsableAddresses_IsFullAfterTheReserve()
    {
        // 6 addresses are free, but the reserve of 10 leaves none.
        var set = CandidateBuilder.Build(
            FourCores,
            [Subnet("sweden", "swedencentral", ipLimit: 251, ipCurrent: 245)],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [Quota("swedencentral", families: [(DsFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))],
            subnetReserveMinimumIps: 10,
            subnetReservePercent: 0.05);

        Assert.AreEqual(0, set.Candidates.Count);
        Assert.AreEqual(
            CandidateExclusionReason.SubnetFull,
            set.Exclusions.Single().Reason);
    }

    [TestMethod]
    public void Build_NoQuotaSnapshot_ExcludesTheSubnet()
    {
        var set = CandidateBuilder.Build(
            FourCores,
            [Subnet("sweden", "swedencentral")],
            [Catalog("swedencentral", SubscriptionA, Size())],
            [],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        Assert.AreEqual(0, set.Candidates.Count);
        Assert.AreEqual(
            CandidateExclusionReason.NoQuotaSnapshot,
            set.Exclusions.Single().Reason);
    }

    [TestMethod]
    public void Build_TwoSubscriptionsInOneRegion_AreSeparateCandidates()
    {
        var set = CandidateBuilder.Build(
            FourCores,
            [
                Subnet("a", "swedencentral", SubscriptionA),
                Subnet("b", "swedencentral", SubscriptionB),
            ],
            [
                Catalog("swedencentral", SubscriptionA, Size(zones: ["1"])),
                Catalog("swedencentral", SubscriptionB, Size(zones: ["1"], restrictions: [LocationRestriction()])),
            ],
            [
                Quota("swedencentral", families: [(DsFamily, 100, 0)]),
                Quota("swedencentral", subscriptionId: SubscriptionB, families: [(DsFamily, 100, 0)]),
            ],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        Assert.AreEqual(1, set.Candidates.Count);
        Assert.AreEqual(SubscriptionA, set.Candidates[0].SubscriptionId);
        Assert.AreEqual(2, set.Summaries.Count);
    }

    [TestMethod]
    public void Build_TheImageDecidesTheDiskControllerOfEachSize()
    {
        var older = Size("Standard_D4s_v5", zones: ["1"]);
        var newer = Size(
            "Standard_D4as_v6",
            DasFamily,
            scsi: false,
            nvme: true,
            zones: ["1"]);
        var scsiImage = new ImageInfo("image-scsi", true, false);
        var nvmeImage = new ImageInfo("image-nvme", false, true);
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            imageSupportsNvme: true,
            imageSupportsScsi: true);

        var set = CandidateBuilder.Build(
            requirements,
            [Subnet("sweden", "swedencentral")],
            [Catalog("swedencentral", SubscriptionA, older, newer)],
            [Quota("swedencentral", families: [(DsFamily, 100, 0), (DasFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m), ("Standard_D4as_v6", 0.19m))],
            images: [scsiImage, nvmeImage]);

        var bySize = set.Candidates.ToDictionary(candidate => candidate.Size.Name);
        Assert.AreEqual(2, bySize.Count);
        Assert.AreEqual(DiskController.Scsi, bySize["Standard_D4s_v5"].Controller);
        Assert.AreEqual("image-scsi", bySize["Standard_D4s_v5"].Image.Reference);
        Assert.AreEqual(DiskController.Nvme, bySize["Standard_D4as_v6"].Controller);
        Assert.AreEqual("image-nvme", bySize["Standard_D4as_v6"].Image.Reference);
    }

    [TestMethod]
    public void Build_DesignatedImages_DecideInsteadOfTheRequirementFlags()
    {
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            imageSupportsNvme: true,
            imageSupportsScsi: true);
        var set = CandidateBuilder.Build(
            requirements,
            [Subnet("sweden", "swedencentral")],
            [Catalog(
                "swedencentral",
                SubscriptionA,
                Size("Standard_D4s_v5", zones: ["1"]),
                Size("Standard_D4as_v6", DasFamily, scsi: false, nvme: true, zones: ["1"]))],
            [Quota("swedencentral", families: [(DsFamily, 100, 0), (DasFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m), ("Standard_D4as_v6", 0.19m))],
            images: [new ImageInfo("image-scsi", true, false)]);

        Assert.AreEqual("Standard_D4s_v5", set.Candidates.Single().Size.Name);
        Assert.AreEqual(1, set.Summaries.Single().FitSizes);
        Assert.AreEqual(0, set.Exclusions.Count);
    }

    [TestMethod]
    public void Build_WithoutADesignatedImage_UsesTheRequirementFlags()
    {
        var set = CandidateBuilder.Build(
            FourCores,
            [Subnet("sweden", "swedencentral")],
            [Catalog("swedencentral", SubscriptionA, Size(zones: ["1"]))],
            [Quota("swedencentral", families: [(DsFamily, 100, 0)])],
            [Prices("swedencentral", ("Standard_D4s_v5", 0.2m))]);

        var candidate = set.Candidates.Single();
        Assert.AreEqual(DiskController.Scsi, candidate.Controller);
        Assert.AreEqual(string.Empty, candidate.Image.Reference);
    }

    [TestMethod]
    public void Build_SubnetInARegionWithoutAReplica_IsLeftOutWithAReason()
    {
        var regions = new[] { "swedencentral", "westeurope" };
        var set = CandidateBuilder.Build(
            FourCores,
            regions.Select(region => Subnet(region, region)).ToArray(),
            regions.Select(region => Catalog(region, SubscriptionA, Size(zones: ["1"]))).ToArray(),
            regions.Select(region => Quota(region, families: [(DsFamily, 100, 0)])).ToArray(),
            regions.Select(region => Prices(region, ("Standard_D4s_v5", 0.2m))).ToArray(),
            images: [new ImageInfo("gallery-image", true, false, ["westeurope"])]);

        Assert.AreEqual("westeurope", set.Candidates.Single().Region);
        var exclusion = set.Exclusions.Single();
        Assert.AreEqual("*", exclusion.SizeName);
        Assert.AreEqual(CandidateExclusionReason.NoImageInRegion, exclusion.Reason);
        Assert.IsTrue(exclusion.SubnetId.Contains("vnet-swedencentral", StringComparison.Ordinal));
    }

    [TestMethod]
    public void Build_EachRegionTakesTheSizesOfItsOwnImages()
    {
        var older = Size("Standard_D4s_v5", zones: ["1"]);
        var newer = Size(
            "Standard_D4as_v6",
            DasFamily,
            scsi: false,
            nvme: true,
            zones: ["1"]);
        var regions = new[] { "swedencentral", "westeurope" };
        var scsiInSweden = new ImageInfo("image-scsi", true, false, ["swedencentral"]);
        var nvmeInWestEurope = new ImageInfo("image-nvme", false, true, ["westeurope"]);

        var set = CandidateBuilder.Build(
            new WorkloadRequirements(4, 8, 16, 32, imageSupportsNvme: true, imageSupportsScsi: true),
            regions.Select(region => Subnet(region, region)).ToArray(),
            regions.Select(region => Catalog(region, SubscriptionA, older, newer)).ToArray(),
            regions.Select(region => Quota(
                region,
                families: [(DsFamily, 100, 0), (DasFamily, 100, 0)])).ToArray(),
            regions.Select(region => Prices(
                region,
                ("Standard_D4s_v5", 0.2m),
                ("Standard_D4as_v6", 0.19m))).ToArray(),
            images: [scsiInSweden, nvmeInWestEurope]);

        var byRegion = set.Candidates.ToDictionary(candidate => candidate.Region);
        Assert.AreEqual(2, byRegion.Count);
        Assert.AreEqual("Standard_D4s_v5", byRegion["swedencentral"].Size.Name);
        Assert.AreEqual("image-scsi", byRegion["swedencentral"].Image.Reference);
        Assert.AreEqual(DiskController.Scsi, byRegion["swedencentral"].Controller);
        Assert.AreEqual("Standard_D4as_v6", byRegion["westeurope"].Size.Name);
        Assert.AreEqual("image-nvme", byRegion["westeurope"].Image.Reference);
        Assert.AreEqual(DiskController.Nvme, byRegion["westeurope"].Controller);
        Assert.IsTrue(set.Summaries.All(summary => summary.FitSizes == 1));
    }
}
