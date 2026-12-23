using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Selection;
using static Rise.Core.Tests.Selection.SelectionTestData;

namespace Rise.Core.Tests.Selection;

[TestClass]
public sealed class SubnetIntakeTests
{
    [TestMethod]
    public void Blocks_OnlyForAStateOtherThanSucceededOrForADelegation()
    {
        Assert.IsFalse(new SubnetIntake("Succeeded").Blocks);
        Assert.IsFalse(new SubnetIntake("succeeded").Blocks);
        Assert.IsFalse(
            new SubnetIntake("Succeeded", customDnsServers: 3, peeringsNotInSync: 2).Blocks,
            "DNS servers and peerings are a warning, not a reason to leave the subnet out.");
        Assert.IsTrue(new SubnetIntake("Updating").Blocks);
        Assert.IsTrue(new SubnetIntake("Failed").Blocks);
        Assert.IsTrue(new SubnetIntake("Succeeded", ["Microsoft.Web/serverFarms"]).Blocks);
    }

    [TestMethod]
    public void Delegations_ADelegationWithoutServiceNameStillCounts()
    {
        var intake = new SubnetIntake("Succeeded", [" ", "Microsoft.Sql/managedInstances", string.Empty]);

        Assert.IsTrue(intake.IsDelegated);
        CollectionAssert.AreEqual(
            new[] { "Microsoft.Sql/managedInstances", SubnetIntake.UnknownService },
            intake.Delegations.ToArray());
    }

    [TestMethod]
    public void Constructor_RefusesAnEmptyStateAndNegativeCounts()
    {
        Assert.ThrowsExactly<ArgumentException>(() => new SubnetIntake(" "));
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new SubnetIntake("Succeeded", customDnsServers: -1));
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new SubnetIntake("Succeeded", peeringsNotInSync: -1));
    }

    [TestMethod]
    public void FreeAddresses_AndTheReserve_ExplainWhyASmallSubnetIsNotUsable()
    {
        // The smallest subnet: Azure keeps 5 of its 8 addresses.
        var subnet = Subnet("tiny", "swedencentral", ipLimit: 3, ipCurrent: 0);

        Assert.AreEqual(3, subnet.FreeIpAddresses);
        Assert.AreEqual(10, subnet.IpReserve(10, 0.05));
        Assert.AreEqual(0, subnet.UsableIpAddresses(10, 0.05));
        Assert.AreEqual(3, subnet.UsableIpAddresses(0, 0));

        var large = Subnet("large", "swedencentral", ipLimit: 251, ipCurrent: 11);
        Assert.AreEqual(13, large.IpReserve(10, 0.05));
        Assert.AreEqual(227, large.UsableIpAddresses(10, 0.05));
    }
}
