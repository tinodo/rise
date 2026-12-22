using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Selection;

namespace Rise.Core.Tests.Selection;

[TestClass]
public sealed class SizeSelectorTests
{
    private static readonly WorkloadRequirements FourToEight = new(
        4,
        8,
        16,
        32);

    [TestMethod]
    public void Evaluate_SizeInsideEveryRange_Fits()
    {
        var reason = SizeSelector.Evaluate(
            FourToEight,
            SelectionTestData.Size(),
            SizeClassification.Default);

        Assert.IsNull(reason);
    }

    [TestMethod]
    public void Evaluate_ConstrainedSize_UsesTheActiveVCpus()
    {
        var size = SelectionTestData.Size(
            "Standard_E16-4s_v5",
            vCpus: 16,
            vCpusAvailable: 4,
            memoryGiB: 32);

        Assert.IsNull(SizeSelector.Evaluate(
            FourToEight,
            size,
            SizeClassification.Default));
    }

    [TestMethod]
    public void Evaluate_Mismatch_GivesTheFirstReasonInRuleOrder()
    {
        var planningEnd = new DateOnly(2027, 3, 1);
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            planningEnd: planningEnd);
        var cases = new (VmSizeInfo Size, SizeRejectionReason Reason)[]
        {
            (SelectionTestData.Size(architecture: CpuArchitecture.Arm64), SizeRejectionReason.NotX64),
            (SelectionTestData.Size(generations: ["V1"]), SizeRejectionReason.NotGeneration2),
            (SelectionTestData.Size(trustedLaunchDisabled: true), SizeRejectionReason.TrustedLaunchUnsupported),
            (SelectionTestData.Size(confidential: true), SizeRejectionReason.ConfidentialComputing),
            (SelectionTestData.Size(vCpus: 2), SizeRejectionReason.VCpusOutsideRange),
            (SelectionTestData.Size(vCpus: 16, memoryGiB: 32), SizeRejectionReason.VCpusOutsideRange),
            (SelectionTestData.Size(memoryGiB: 8), SizeRejectionReason.MemoryOutsideRange),
            (SelectionTestData.Size(memoryGiB: 64), SizeRejectionReason.MemoryOutsideRange),
            (SelectionTestData.Size(gpuCount: 1), SizeRejectionReason.GpuNotWanted),
            (SelectionTestData.Size(scsi: false, nvme: true), SizeRejectionReason.NvmeOnly),
            (SelectionTestData.Size(premiumIo: false), SizeRejectionReason.NoPremiumDisk),
            (SelectionTestData.Size(retirement: planningEnd), SizeRejectionReason.Retired),
        };

        foreach (var (size, reason) in cases)
        {
            Assert.AreEqual(
                reason,
                SizeSelector.Evaluate(
                    requirements,
                    size,
                    SizeClassification.Default),
                size.Name + " " + reason);
        }

        var later = SelectionTestData.Size(retirement: planningEnd.AddDays(1));
        Assert.IsNull(SizeSelector.Evaluate(
            requirements,
            later,
            SizeClassification.Default));
    }

    [TestMethod]
    public void Evaluate_ImageThatSupportsNvme_AcceptsNvmeOnlySizes()
    {
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            imageSupportsNvme: true);
        var size = SelectionTestData.Size(scsi: false, nvme: true);

        Assert.IsNull(SizeSelector.Evaluate(
            requirements,
            size,
            SizeClassification.Default));
    }

    [TestMethod]
    public void Evaluate_ImageThatSupportsOnlyNvme_RejectsScsiOnlySizesAndKeepsTheOthers()
    {
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            imageSupportsNvme: true,
            imageSupportsScsi: false);

        Assert.AreEqual(
            SizeRejectionReason.ScsiOnly,
            SizeSelector.Evaluate(
                requirements,
                SelectionTestData.Size(),
                SizeClassification.Default));
        Assert.IsNull(SizeSelector.Evaluate(
            requirements,
            SelectionTestData.Size(scsi: false, nvme: true),
            SizeClassification.Default));
        Assert.IsNull(SizeSelector.Evaluate(
            requirements,
            SelectionTestData.Size(scsi: true, nvme: true),
            SizeClassification.Default));
    }

    [TestMethod]
    public void Requirements_ImageWithoutAnyDiskController_IsRefused()
    {
        Assert.ThrowsExactly<ArgumentException>(() => new WorkloadRequirements(
            4,
            8,
            16,
            32,
            imageSupportsNvme: false,
            imageSupportsScsi: false));
    }

    [TestMethod]
    public void Evaluate_RelaxedPlatformRequirements_AcceptsOlderSizes()
    {
        var requirements = new WorkloadRequirements(
            4,
            8,
            16,
            32,
            requirePremiumDisk: false,
            requireGeneration2: false,
            requireTrustedLaunch: false,
            requireX64: false);
        var size = SelectionTestData.Size(
            architecture: CpuArchitecture.Arm64,
            generations: ["V1"],
            trustedLaunchDisabled: true,
            confidential: true,
            premiumIo: false);

        Assert.IsNull(SizeSelector.Evaluate(
            requirements,
            size,
            SizeClassification.Default));
    }

    [TestMethod]
    public void Evaluate_GpuWanted_NeedsGpusAndAnAvdFamily()
    {
        var requirements = new WorkloadRequirements(
            4,
            16,
            16,
            128,
            GpuRequirement.AtLeast(1));
        var supported = SelectionTestData.Size(
            "Standard_NV12s_v3",
            family: "standardNVSv3Family",
            vCpus: 12,
            memoryGiB: 112,
            gpuCount: 1);
        var unsupported = SelectionTestData.Size(
            "Standard_ND12s",
            family: "standardNDSFamily",
            vCpus: 12,
            memoryGiB: 112,
            gpuCount: 1);
        var noGpu = SelectionTestData.Size("Standard_D8s_v5", vCpus: 8);

        Assert.IsNull(SizeSelector.Evaluate(
            requirements,
            supported,
            SizeClassification.Default));
        Assert.AreEqual(
            SizeRejectionReason.GpuFamilyNotSupported,
            SizeSelector.Evaluate(
                requirements,
                unsupported,
                SizeClassification.Default));
        Assert.AreEqual(
            SizeRejectionReason.GpuMissing,
            SizeSelector.Evaluate(
                requirements,
                noGpu,
                SizeClassification.Default));

        var custom = new WorkloadRequirements(
            4,
            16,
            16,
            128,
            GpuRequirement.AtLeast(1, ["^standardNDSFamily$"]));
        Assert.IsNull(SizeSelector.Evaluate(
            custom,
            unsupported,
            SizeClassification.Default));
    }

    [TestMethod]
    public void Evaluate_Fairness_UsesTheSizeName()
    {
        var burstable = SelectionTestData.Size("Standard_B4ms");
        var oldGeneration = SelectionTestData.Size("Standard_D4s_v3");
        var withoutSuffix = SelectionTestData.Size("Standard_DS4");
        var amd = SelectionTestData.Size("Standard_D4as_v5");
        var arm = SelectionTestData.Size("Standard_D4pls_v5");
        var intel = SelectionTestData.Size("Standard_D4s_v5");
        var unknownName = SelectionTestData.Size("Custom4");

        var noBurstable = Requirements(new FairnessRequirements(excludeBurstable: true));
        var series = Requirements(new FairnessRequirements(minimumSeriesVersion: 4));
        var intelOnly = Requirements(new FairnessRequirements(cpuVendor: CpuVendorPreference.Intel));

        Assert.AreEqual(SizeRejectionReason.Burstable, Evaluate(noBurstable, burstable));
        Assert.IsNull(Evaluate(noBurstable, intel));
        Assert.AreEqual(SizeRejectionReason.SeriesVersionTooOld, Evaluate(series, oldGeneration));
        Assert.AreEqual(SizeRejectionReason.SeriesVersionTooOld, Evaluate(series, withoutSuffix));
        Assert.AreEqual(SizeRejectionReason.SeriesVersionUnknown, Evaluate(series, unknownName));
        Assert.IsNull(Evaluate(series, intel));
        Assert.AreEqual(SizeRejectionReason.VendorMismatch, Evaluate(intelOnly, amd));
        Assert.AreEqual(SizeRejectionReason.VendorUnknown, Evaluate(intelOnly, arm));
        Assert.IsNull(Evaluate(intelOnly, intel));
    }

    [TestMethod]
    public void Evaluate_PartOfAGpu_DoesNotCountAsAWholeGpu()
    {
        // The catalog reports GPUs=1 for every NVadsA10 v5 size below 36 vCPUs.
        var sixth = SelectionTestData.Size(
            "Standard_NV6ads_A10_v5",
            family: "StandardNVADSA10v5Family",
            vCpus: 6,
            memoryGiB: 55,
            gpuCount: 1);
        var whole = SelectionTestData.Size(
            "Standard_NV36ads_A10_v5",
            family: "StandardNVADSA10v5Family",
            vCpus: 36,
            memoryGiB: 440,
            gpuCount: 1);
        var wholeGpu = new WorkloadRequirements(4, 36, 16, 512, GpuRequirement.AtLeast(1));
        var anyGpu = new WorkloadRequirements(4, 36, 16, 512, GpuRequirement.AtLeast(0.15m));

        Assert.AreEqual(SizeRejectionReason.GpuMissing, Evaluate(wholeGpu, sixth));
        Assert.IsNull(Evaluate(wholeGpu, whole));
        Assert.IsNull(Evaluate(anyGpu, sixth));
    }

    [TestMethod]
    public void Select_SplitsTheCatalogAndCountsTheReasons()
    {
        var sizes = new[]
        {
            SelectionTestData.Size("Standard_D8s_v5", vCpus: 8, memoryGiB: 32),
            SelectionTestData.Size("Standard_D4s_v5"),
            SelectionTestData.Size("Standard_D2s_v5", vCpus: 2, memoryGiB: 8),
            SelectionTestData.Size("Standard_D16s_v5", vCpus: 16, memoryGiB: 64),
            SelectionTestData.Size("Standard_NC4", gpuCount: 1),
        };

        var selection = SizeSelector.Select(FourToEight, sizes);

        CollectionAssert.AreEqual(
            new[] { "Standard_D4s_v5", "Standard_D8s_v5" },
            selection.Fitting.Select(size => size.Name).ToArray());
        Assert.AreEqual(3, selection.Rejected.Count);
        Assert.AreEqual(
            2,
            selection.CountsByReason[SizeRejectionReason.VCpusOutsideRange]);
        Assert.AreEqual(
            1,
            selection.CountsByReason[SizeRejectionReason.GpuNotWanted]);
    }

    private static WorkloadRequirements Requirements(
        FairnessRequirements fairness)
    {
        return new WorkloadRequirements(4, 8, 16, 32, fairness: fairness);
    }

    private static SizeRejectionReason? Evaluate(
        WorkloadRequirements requirements,
        VmSizeInfo size)
    {
        return SizeSelector.Evaluate(
            requirements,
            size,
            SizeClassification.Default);
    }
}
