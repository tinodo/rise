using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Selection;
using static Rise.Core.Tests.Selection.SelectionTestData;

namespace Rise.Core.Tests.Selection;

[TestClass]
public sealed class ImageInfoTests
{
    [TestMethod]
    [DataRow("SCSI", true, false)]
    [DataRow("NVMe", false, true)]
    [DataRow("SCSI, NVMe", true, true)]
    [DataRow("[\"SCSI\",\"NVMe\"]", true, true)]
    [DataRow("nvme;scsi", true, true)]
    public void DiskControllers_ReadsTheListOfAnImageFeature(
        string value,
        bool scsi,
        bool nvme)
    {
        foreach (var name in new[] { "DiskControllerTypes", "DiskControllerType", "diskcontrollertype" })
        {
            Assert.AreEqual(
                (scsi, nvme),
                ImageFeatureParser.DiskControllers([(name, value)]),
                name + " " + value);
        }
    }

    [TestMethod]
    public void DiskControllers_ImageWithoutTheFeature_SupportsScsiOnly()
    {
        Assert.AreEqual(
            (true, false),
            ImageFeatureParser.DiskControllers([("SecurityType", "TrustedLaunchSupported")]));
        Assert.AreEqual((true, false), ImageFeatureParser.DiskControllers([]));
    }

    [TestMethod]
    [DataRow("IDE")]
    [DataRow("SCSI, Floppy")]
    [DataRow("")]
    [DataRow(" , ")]
    public void DiskControllers_UnknownOrEmptyValue_IsRefused(string value)
    {
        Assert.ThrowsExactly<ArgumentException>(() =>
            ImageFeatureParser.DiskControllers([("DiskControllerTypes", value)]));
    }

    [TestMethod]
    public void ControllerFor_ScsiWinsWhenBothFit_AndNvmeIsTheOnlyWayOtherwise()
    {
        var both = new ImageInfo("image", true, true);
        var nvmeOnly = new ImageInfo("image", false, true);
        var scsiOnly = new ImageInfo("image", true, false);
        var older = Size();
        var newer = Size(scsi: false, nvme: true);
        var hybrid = Size(scsi: true, nvme: true);

        Assert.AreEqual(DiskController.Scsi, both.ControllerFor(older));
        Assert.AreEqual(DiskController.Nvme, both.ControllerFor(newer));
        Assert.AreEqual(DiskController.Scsi, both.ControllerFor(hybrid));
        Assert.IsNull(nvmeOnly.ControllerFor(older));
        Assert.AreEqual(DiskController.Nvme, nvmeOnly.ControllerFor(hybrid));
        Assert.IsNull(scsiOnly.ControllerFor(newer));
        Assert.AreEqual(DiskController.Scsi, scsiOnly.ControllerFor(hybrid));
    }

    [TestMethod]
    public void ImageInfo_WithoutAnyController_IsRefused()
    {
        Assert.ThrowsExactly<ArgumentException>(() => new ImageInfo("image", false, false));
    }
}
