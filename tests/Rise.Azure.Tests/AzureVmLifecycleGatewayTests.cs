using System.Net;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureVmLifecycleGatewayTests
{
    private const string SubscriptionId = "00000000-0000-0000-0000-000000000001";
    private const string Operation = "https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Compute/locations/westeurope/operations/00000000-0000-0000-0000-000000000002";

    [TestMethod]
    public async Task AddLoginExtension_PutsTheProvenBodyWhenItIsMissing()
    {
        var handler = new QueueHandler(
            _ => Missing(),
            _ => QueueHandler.Json(HttpStatusCode.Created, """{"properties":{"provisioningState":"Creating"}}"""));
        var seat = Planned();

        var result = await Gateway(handler).AddLoginExtensionAsync(new("exam-one", seat), CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(LoginExtensionState.InProgress, result.Value?.State);
        var put = handler.Requests[1];
        Assert.AreEqual(HttpMethod.Put, put.Method);
        StringAssert.EndsWith(
            put.Uri.AbsolutePath,
            $"/virtualMachines/{seat.Resources.VmName}/extensions/AADLoginForWindows");
        using var body = JsonDocument.Parse(put.Body!);
        Assert.AreEqual("westeurope", body.RootElement.GetProperty("location").GetString());
        var properties = body.RootElement.GetProperty("properties");
        Assert.AreEqual("Microsoft.Azure.ActiveDirectory", properties.GetProperty("publisher").GetString());
        Assert.AreEqual("AADLoginForWindows", properties.GetProperty("type").GetString());
        Assert.AreEqual("2.0", properties.GetProperty("typeHandlerVersion").GetString());
        Assert.IsTrue(properties.GetProperty("autoUpgradeMinorVersion").GetBoolean());
        CollectionAssert.AreEqual(
            new[] { GovernorCallKind.ArmRead, GovernorCallKind.ArmWrite, GovernorCallKind.ComputeUpdateVm },
            result.CallCosts.Select(cost => cost.Kind).ToArray());
    }

    [TestMethod]
    public async Task AddLoginExtension_LeavesAnExistingExtensionAlone()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(HttpStatusCode.OK, """{"properties":{"provisioningState":"Succeeded"}}"""));

        var result = await Gateway(handler).AddLoginExtensionAsync(new("exam-one", Planned()), CancellationToken.None);

        Assert.AreEqual(LoginExtensionState.Succeeded, result.Value?.State);
        Assert.HasCount(1, handler.Requests);
    }

    [TestMethod]
    public async Task ReadLoginExtension_ReportsFailureWithItsMessageAndAbsence()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"properties":{"provisioningState":"Failed","instanceView":{"statuses":[{"code":"ProvisioningState/failed/1","level":"Error","message":"join failed"}]}}}"""),
            _ => Missing());
        var gateway = Gateway(handler);
        var request = new LoginExtensionRequest("exam-one", Planned());

        var failed = await gateway.ReadLoginExtensionAsync(request, CancellationToken.None);
        var missing = await gateway.ReadLoginExtensionAsync(request, CancellationToken.None);

        Assert.AreEqual(LoginExtensionState.Failed, failed.Value?.State);
        Assert.AreEqual("join failed", failed.Value?.ErrorMessage);
        Assert.AreEqual(LoginExtensionState.NotFound, missing.Value?.State);
        StringAssert.Contains(handler.Requests[0].Uri.Query, "$expand=instanceView");
    }

    [TestMethod]
    public async Task Restart_ReturnsTheOperationAndObservesItsEndState()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(HttpStatusCode.Accepted, "", ("Azure-AsyncOperation", Operation)),
            _ => QueueHandler.Json(HttpStatusCode.OK, """{"status":"InProgress"}"""),
            _ => QueueHandler.Json(HttpStatusCode.OK, """{"status":"Succeeded"}"""),
            _ => QueueHandler.Json(HttpStatusCode.OK, """{"status":"Failed","error":{"code":"VMRestartFailed","message":"no"}}"""),
            _ => QueueHandler.Json(HttpStatusCode.Accepted, ""),
            _ => QueueHandler.Json(HttpStatusCode.OK, ""));
        var gateway = Gateway(handler);
        var seat = Planned();

        var accepted = await gateway.RestartAsync(new("exam-one", seat, 1), CancellationToken.None);

        Assert.AreEqual(Operation, accepted.Value?.Operation?.Value);
        Assert.AreEqual(HttpMethod.Post, handler.Requests[0].Method);
        StringAssert.EndsWith(handler.Requests[0].Uri.AbsolutePath, $"/virtualMachines/{seat.Resources.VmName}/restart");
        var states = new List<VmOperationState?>();
        for (var index = 0; index < 5; index++)
        {
            var observed = await gateway.ObserveRestartAsync(accepted.Value!.Operation!, CancellationToken.None);
            states.Add(observed.Value?.State);
            if (observed.Value?.State == VmOperationState.Failed)
            {
                Assert.AreEqual("VMRestartFailed", observed.Value.ErrorCode);
            }
        }

        // De laatste twee antwoorden zijn een Location-bewerking zonder status.
        CollectionAssert.AreEqual(
            new VmOperationState?[]
            {
                VmOperationState.InProgress,
                VmOperationState.Succeeded,
                VmOperationState.Failed,
                VmOperationState.InProgress,
                VmOperationState.Succeeded,
            },
            states);
    }

    [TestMethod]
    public async Task Restart_SendsExactlyOnceWhenTheOutcomeIsUnknownOrRefused()
    {
        var handler = new QueueHandler(
            _ => throw new TaskCanceledException("timeout"),
            _ => QueueHandler.Json(
                HttpStatusCode.Conflict,
                """{"error":{"code":"OperationNotAllowed","message":"busy"}}""",
                ("Retry-After", "30")));
        var gateway = Gateway(handler);
        var seat = Planned();

        var unknown = await gateway.RestartAsync(new("exam-one", seat, 1), CancellationToken.None);
        var refused = await gateway.RestartAsync(new("exam-one", seat, 1), CancellationToken.None);

        Assert.IsFalse(unknown.Succeeded);
        Assert.AreEqual(408, unknown.HttpStatus);
        Assert.IsFalse(refused.Succeeded);
        Assert.AreEqual("OperationNotAllowed", refused.AzureErrorCode);
        Assert.AreEqual(TimeSpan.FromSeconds(30), refused.RetryAfter);
        Assert.HasCount(2, handler.Requests);
    }

    private static HttpResponseMessage Missing() =>
        QueueHandler.Json(
            HttpStatusCode.NotFound,
            """{"error":{"code":"ResourceNotFound","message":"gone"}}""");

    private static Seat Planned() =>
        Seat.Planned(
            "exam-one",
            1,
            SeatRole.Exam,
            new PoolKey(SubscriptionId, "westeurope", "1", "Standard_B1s"));

    private static AzureVmLifecycleGateway Gateway(QueueHandler handler) =>
        new(
            new ArmHttpClient(new FakeCredential(), handler),
            [
                new AzureDeploymentScope(
                    SubscriptionId,
                    "westeurope",
                    "rg-riseproof-exam",
                    $"/subscriptions/{SubscriptionId}/resourceGroups/rg-riseproof-exam/providers/Microsoft.Network/virtualNetworks/rise-vnet/subnets/rise-subnet",
                    "exam-one",
                    "2026-12-20",
                    "rise-proof-owner"),
            ]);
}
