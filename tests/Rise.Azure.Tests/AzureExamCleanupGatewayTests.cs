using System.Net;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Cleanup;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureExamCleanupGatewayTests
{
    private const string Subscription = "00000000-0000-0000-0000-000000000101";
    private const string ExamGroup = $"/subscriptions/{Subscription}/resourceGroups/rg-exam";
    private const string Machine = $"{ExamGroup}/providers/Microsoft.Compute/virtualMachines/vm-one";
    private const string HostPool =
        $"/subscriptions/{Subscription}/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/hostPools/hp-exam";

    [TestMethod]
    public async Task ListAsync_ReadsTheExamGroupsAndTheSessionHostsAndSkipsAMissingGroup()
    {
        static HttpResponseMessage Gone() => QueueHandler.Json(
            HttpStatusCode.NotFound,
            """{"error":{"code":"ResourceGroupNotFound","message":"gone"}}""");
        var handler = new QueueHandler(
            _ => List(new
            {
                id = Machine,
                name = "vm-one",
                tags = new Dictionary<string, string> { ["rise-exam"] = "exam-one" },
                properties = new
                {
                    osProfile = new { computerName = "rabc" },
                    storageProfile = new { osDisk = new { managedDisk = new { id = "/disk-one" } } },
                },
            }),
            _ => List(new { id = "/nic-one", name = "nic-one", properties = new { virtualMachine = new { id = Machine } } }),
            _ => List(new { id = "/disk-one", name = "osdisk-one", managedBy = Machine }),
            _ => Gone(),
            _ => Gone(),
            _ => Gone(),
            _ => List(new
            {
                id = $"{HostPool}/sessionHosts/rabc.contoso.com",
                name = "hp-exam/rabc.contoso.com",
                properties = new { resourceId = Machine, sessions = 2 },
            }));

        var result = await Gateway(handler, "rg-exam", "rg-gone").ListAsync("exam-one", CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        var inventory = result.Value!;
        Assert.IsTrue(inventory.HostPoolFound);
        Assert.AreEqual(3, inventory.Resources.Count);
        var machine = inventory.Resources[0];
        Assert.AreEqual("rabc", machine.ComputerName);
        Assert.AreEqual("/disk-one", machine.OsDiskId);
        Assert.AreEqual("exam-one", machine.Tags["rise-exam"]);
        Assert.AreEqual(Machine, inventory.Resources[1].AttachedToId);
        Assert.AreEqual(Machine, inventory.Resources[2].AttachedToId);
        var host = inventory.SessionHosts.Single();
        Assert.AreEqual("rabc", host.ComputerName);
        Assert.AreEqual(Machine, host.VirtualMachineId);
        Assert.AreEqual(2, host.Sessions);
    }

    [TestMethod]
    public async Task ListAsync_WithoutAHostPoolSaysSoAndAnyOtherErrorFails()
    {
        static HttpResponseMessage Empty() => QueueHandler.Json(HttpStatusCode.OK, """{"value":[]}""");
        var missing = new QueueHandler(
            _ => Empty(),
            _ => Empty(),
            _ => Empty(),
            _ => QueueHandler.Json(HttpStatusCode.NotFound, """{"error":{"code":"ResourceNotFound"}}"""));
        var denied = new QueueHandler(
            _ => QueueHandler.Json(HttpStatusCode.Forbidden, """{"error":{"code":"AuthorizationFailed"}}"""));

        var withoutPool = await Gateway(missing, "rg-exam").ListAsync("exam-one", CancellationToken.None);
        var failed = await Gateway(denied, "rg-exam").ListAsync("exam-one", CancellationToken.None);

        Assert.IsTrue(withoutPool.Succeeded);
        Assert.IsFalse(withoutPool.Value!.HostPoolFound);
        Assert.IsFalse(failed.Succeeded);
        Assert.AreEqual("AuthorizationFailed", failed.AzureErrorCode);
    }

    [TestMethod]
    public async Task DeleteAsync_RefusesAnythingOutsideTheExamGroups()
    {
        var handler = new QueueHandler();
        var gateway = Gateway(handler, "rg-exam");
        var tags = new Dictionary<string, string>();

        foreach (var id in new[]
        {
            $"/subscriptions/{Subscription}/resourceGroups/rg-other/providers/Microsoft.Compute/virtualMachines/vm-one",
            $"{ExamGroup}/providers/Microsoft.Network/virtualNetworks/vnet",
            ExamGroup,
        })
        {
            await Assert.ThrowsAsync<ArgumentException>(() => gateway.DeleteAsync(
                new ListedExamResource(ExamResourceKind.VirtualMachine, id, "name", tags),
                CancellationToken.None));
        }

        Assert.AreEqual(0, handler.Requests.Count);
    }

    [TestMethod]
    public async Task DeleteAsync_ReportsADeleteOperationThatEndsFailed()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Accepted,
                string.Empty,
                ("Azure-AsyncOperation", "https://management.azure.com/delete-operation")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Failed","error":{"code":"OperationNotAllowed","message":"no"}}"""));

        var result = await Gateway(handler, "rg-exam").DeleteAsync(
            new ListedExamResource(ExamResourceKind.VirtualMachine, Machine, "vm-one", new Dictionary<string, string>()),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual("OperationNotAllowed", result.AzureErrorCode);
        Assert.AreEqual(HttpMethod.Delete, handler.Requests[0].Method);
        StringAssert.Contains(handler.Requests[0].Uri.ToString(), ArmApiVersions.Compute);
    }

    private static HttpResponseMessage List(params object[] items) =>
        QueueHandler.Json(HttpStatusCode.OK, JsonSerializer.Serialize(new { value = items }));

    private static AzureExamCleanupGateway Gateway(QueueHandler handler, params string[] groups) =>
        new(
            new ArmHttpClient(new FakeCredential(), handler),
            groups.Select(group => new ExamCleanupScope(Subscription, group)),
            new Dictionary<string, string> { ["exam-one"] = HostPool });
}
