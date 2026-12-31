using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Cleanup;

namespace Rise.Core.Tests;

[TestClass]
public sealed class ExamCleanupTests
{
    [TestMethod]
    public void Select_TakesTaggedResourcesWithTheirDisksAndHostsAndLeavesOtherExams()
    {
        var own = NamingPolicy.Default.For("exam-one", 1, 1);
        var canary = NamingPolicy.Default.For("exam-one", 2, 1, SeatRole.Canary);
        var bare = NamingPolicy.Default.For("exam-one", 3, 1);
        var other = NamingPolicy.Default.For("exam-two", 1, 1);
        var machine = Resource(ExamResourceKind.VirtualMachine, own.VmName, "exam-one") with
        {
            OsDiskId = "/disks/renamed",
        };
        var inventory = new ExamInventory(
            [
                machine,
                Resource(ExamResourceKind.NetworkInterface, own.NicName, "exam-one"),
                Resource(ExamResourceKind.OsDisk, canary.OsDiskName),
                Resource(ExamResourceKind.OsDisk, "renamed") with { Id = "/disks/renamed" },
                Resource(ExamResourceKind.OsDisk, other.OsDiskName),
                Resource(ExamResourceKind.VirtualMachine, other.VmName, "exam-two"),
                Resource(ExamResourceKind.VirtualMachine, bare.VmName),
                Resource(ExamResourceKind.NetworkInterface, bare.NicName, "exam-two"),
            ],
            [
                new ListedSessionHost("by-machine", "renamedhost", machine.Id, 0),
                new ListedSessionHost("by-name", bare.ComputerName, null, 0),
                new ListedSessionHost("foreign", other.ComputerName, "/vms/foreign", 0),
            ]);

        var holdings = ExamHoldings.Select("exam-one", inventory);

        CollectionAssert.AreEqual(new[] { own.VmName }, holdings.VirtualMachines.Select(item => item.Name).ToArray());
        CollectionAssert.AreEqual(new[] { own.NicName }, holdings.NetworkInterfaces.Select(item => item.Name).ToArray());
        CollectionAssert.AreEqual(
            new[] { canary.OsDiskName, "renamed" },
            holdings.OsDisks.Select(item => item.Name).ToArray());
        CollectionAssert.AreEqual(
            new[] { "by-machine", "by-name" },
            holdings.SessionHosts.Select(host => host.Id).ToArray());
        CollectionAssert.AreEqual(
            new[] { bare.VmName, bare.NicName },
            holdings.Untagged.Select(item => item.Name).ToArray());
        Assert.AreEqual(6, holdings.Count);
    }

    private static ListedExamResource Resource(ExamResourceKind kind, string name, string? examTag = null) =>
        new(
            kind,
            $"/resources/{name}",
            name,
            examTag is null
                ? new Dictionary<string, string>()
                : new Dictionary<string, string> { ["purpose"] = "rise-proof", ["rise-exam"] = examTag });
}
