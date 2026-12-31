using System.Net;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureComputeGatewayTests
{
    private static readonly string SubscriptionId =
        "00000000-0000-0000-0000-000000000001";

    [TestMethod]
    public async Task CreateAsync_BuildsPrivateNicAndGeneration2Vm()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Creating"}}""",
                ("Azure-AsyncOperation",
                    "https://management.azure.com/operations/vm-1")));
        var gateway = CreateGateway(handler, supportsGeneration2: true);
        var seat = Seat.Planned(
            "exam-one",
            7,
            SeatRole.Exam,
            Pool());

        var result = await gateway.CreateAsync(
            new CreateSeatRequest("exam-one", seat),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(
            "https://management.azure.com/operations/vm-1",
            result.Value?.Operation?.Value);
        Assert.AreEqual(2, handler.Requests.Count);
        var nicBodyIds = ResourceIds(
            handler.Requests[0].Body!);
        CollectionAssert.AreEqual(
            new[]
            {
                "$.properties.ipConfigurations[0].properties.subnet.id",
            },
            nicBodyIds.Keys.ToArray());
        AssertRelativeResourceIds(nicBodyIds.Values);
        var vmBodyIds = ResourceIds(
            handler.Requests[1].Body!);
        CollectionAssert.AreEqual(
            new[]
            {
                "$.properties.networkProfile.networkInterfaces[0].id",
            },
            vmBodyIds.Keys.ToArray());
        AssertRelativeResourceIds(vmBodyIds.Values);
        Assert.AreEqual(HttpMethod.Put, handler.Requests[0].Method);
        StringAssert.Contains(
            handler.Requests[0].Uri.AbsoluteUri,
            ArmApiVersions.Network);
        StringAssert.Contains(
            handler.Requests[1].Uri.AbsoluteUri,
            ArmApiVersions.Compute);
        Assert.IsFalse(
            handler.Requests[0]
                .Body!
                .Contains(
                    "publicIPAddress",
                    StringComparison.Ordinal));
        var vm = JsonDocument.Parse(handler.Requests[1].Body!);
        Assert.AreEqual(
            "Standard_B1s",
            vm.RootElement
                .GetProperty("properties")
                .GetProperty("hardwareProfile")
                .GetProperty("vmSize")
                .GetString());
        Assert.AreEqual(
            "22_04-lts-gen2",
            vm.RootElement
                .GetProperty("properties")
                .GetProperty("storageProfile")
                .GetProperty("imageReference")
                .GetProperty("sku")
                .GetString());
        Assert.AreEqual(
            "Delete",
            vm.RootElement
                .GetProperty("properties")
                .GetProperty("networkProfile")
                .GetProperty("networkInterfaces")[0]
                .GetProperty("properties")
                .GetProperty("deleteOption")
                .GetString());
        var key = vm.RootElement
            .GetProperty("properties")
            .GetProperty("osProfile")
            .GetProperty("linuxConfiguration")
            .GetProperty("ssh")
            .GetProperty("publicKeys")[0]
            .GetProperty("keyData")
            .GetString();
        StringAssert.StartsWith(key, "ssh-rsa ");
        Assert.IsFalse(
            handler.Requests[1]
                .Body!
                .Contains(
                    "\"adminPassword\"",
                    StringComparison.Ordinal));
        var tags = vm.RootElement.GetProperty("tags");
        Assert.AreEqual(
            "rise-proof",
            tags.GetProperty("purpose").GetString());
        Assert.AreEqual(
            "exam-one",
            tags.GetProperty("rise-exam").GetString());
        Assert.AreEqual(
            "7",
            tags.GetProperty("rise-seat").GetString());
        Assert.AreEqual(
            "1",
            tags.GetProperty("rise-attempt").GetString());
        Assert.AreEqual(
            "rise-proof-owner",
            tags.GetProperty("owner").GetString());
        Assert.AreEqual(
            "2026-12-20",
            tags.GetProperty("delete-after").GetString());
        Assert.AreEqual(2, result.CallCosts.Count(
            cost => cost.Kind == GovernorCallKind.ArmWrite));
    }

    [TestMethod]
    public async Task CreateAsync_TranslatesNicFailureWithoutCreatingVm()
    {
        var handler = new QueueHandler(
            _ => RealFixture.Response(
                "request-disallowed-by-policy.json",
                "request-disallowed-by-policy"));
        var gateway = CreateGateway(handler);

        var result = await gateway.CreateAsync(
            new CreateSeatRequest(
                "exam-one",
                Seat.Planned(
                    "exam-one",
                    1,
                    SeatRole.Exam,
                    Pool())),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual(
            "RequestDisallowedByPolicy",
            result.AzureErrorCode);
        Assert.AreEqual(403, result.HttpStatus);
        StringAssert.Contains(
            result.AzureErrorMessage,
            "Allowed locations");
        Assert.AreEqual(1, handler.Requests.Count);
    }

    [TestMethod]
    [DataRow(
        "quota-exceeded.json",
        "quota-exceeded",
        409,
        "OperationNotAllowed")]
    [DataRow(
        "sku-not-available-location.json",
        "sku-not-available-location",
        409,
        "SkuNotAvailable")]
    [DataRow(
        "sku-not-available-location-zonal.json",
        "sku-not-available-location",
        409,
        "SkuNotAvailable")]
    [DataRow(
        "bad-request-hypervisor-generation.json",
        "quota-exceeded",
        400,
        "BadRequest")]
    public async Task CreateAsync_PreservesRealVmPutFailure(
        string fixture,
        string headersCase,
        int status,
        string code)
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ =>
            {
                var response = RealFixture.Response(
                    fixture,
                    headersCase);
                response.StatusCode = (HttpStatusCode)status;
                return response;
            });
        var gateway = CreateGateway(
            handler,
            supportsGeneration2: code == "BadRequest");

        var result = await gateway.CreateAsync(
            new CreateSeatRequest(
                "exam-one",
                Seat.Planned(
                    "exam-one",
                    1,
                    SeatRole.Exam,
                    Pool())),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual(code, result.AzureErrorCode);
        Assert.AreEqual(status, result.HttpStatus);
        StringAssert.Contains(
            result.AzureErrorMessage,
            RealFixture.Read(fixture).Contains(
                "Total Regional Cores",
                StringComparison.Ordinal)
                ? "Total Regional Cores"
                : code == "SkuNotAvailable"
                    ? "currently not available"
                    : "Hypervisor Generation");
        if (code != "BadRequest")
        {
            Assert.AreEqual(799L, result.RemainingArmWriteCalls);
            Assert.AreEqual(
                11_999L,
                result.RemainingArmGlobalWriteCalls);
            if (code == "SkuNotAvailable")
            {
                CollectionAssert.Contains(
                    result.RemainingResourceCalls
                        .Select(call =>
                            $"{call.Policy};{call.Count}")
                        .ToArray(),
                    "Microsoft.Compute/PutVMResource;11");
            }
        }
    }

    [TestMethod]
    public async Task RealVmPut_QuotaCheckPrecedesSkuCheck()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ => RealFixture.Response(
                "quota-exceeded.json",
                "quota-exceeded"),
            _ => RealFixture.Response(
                "sku-not-available-location.json",
                "sku-not-available-location"));
        var gateway = CreateGateway(handler);

        var result = await gateway.CreateAsync(
            new CreateSeatRequest(
                "exam-one",
                Seat.Planned(
                    "exam-one",
                    1,
                    SeatRole.Exam,
                    Pool())),
            CancellationToken.None);

        Assert.AreEqual("OperationNotAllowed", result.AzureErrorCode);
        Assert.AreEqual(2, handler.Requests.Count);
    }

    [TestMethod]
    public async Task ObserveAsync_UsesOneStatusOnlyListAndParsesPowerState()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "value": [
                    {
                      "name": "vm-one",
                      "properties": {
                        "provisioningState": "Succeeded",
                        "instanceView": {
                          "statuses": [
                            {
                              "code": "PowerState/running",
                              "message": "VM running"
                            }
                          ]
                        }
                      }
                    }
                  ]
                }
                """));
        var gateway = CreateGateway(handler);

        var result = await gateway.ObserveAsync(
            new ObserveVmsRequest(
                "exam-one",
                SubscriptionId,
                "westeurope",
                ["vm-one", "missing"]),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(1, result.Value?.Count);
        Assert.AreEqual("running", result.Value?[0].PowerState);
        StringAssert.Contains(
            handler.Requests.Single().Uri.AbsoluteUri,
            "statusOnly=true");
        Assert.AreEqual(1, handler.Requests.Count);
    }

    [TestMethod]
    public async Task ObserveOperationAsync_TranslatesFailedOperation()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Failed","error":{"code":"AllocationFailed","message":"capacity"}}"""));
        var gateway = CreateGateway(handler);
        var seat = Seat.Planned(
            "exam-one",
            1,
            SeatRole.Exam,
            Pool());

        var result = await gateway.ObserveOperationAsync(
            new ObserveOperationRequest(
                seat,
                new OperationReference(
                    "https://management.azure.com/operations/one")),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(
            "AllocationFailed",
            result.Value?.Error?.Code);
    }

    [TestMethod]
    public async Task ObserveOperationAsync_ReadsTheCauseUnderAGenericWrapperCode()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {"status":"Failed","error":{"code":"ResourceOperationFailure","message":"The resource operation completed with terminal provisioning state 'Failed'.",
                "details":[{"code":"ZonalAllocationFailed","message":"Allocation failed. We do not have sufficient capacity for the requested VM size in this zone."}]}}
                """));
        var gateway = CreateGateway(handler);
        var seat = Seat.Planned("exam-one", 1, SeatRole.Exam, Pool());

        var result = await gateway.ObserveOperationAsync(
            new ObserveOperationRequest(
                seat,
                new OperationReference("https://management.azure.com/operations/one")),
            CancellationToken.None);

        Assert.AreEqual("ZonalAllocationFailed", result.Value?.Error?.Code);
        StringAssert.StartsWith(result.Value?.Error?.Message, "Allocation failed.");
    }

    [TestMethod]
    public async Task DeleteSeatAsync_DeletesVmNicAndDiskWithTheDiskApiVersion()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(HttpStatusCode.NoContent, string.Empty),
            _ => QueueHandler.Json(HttpStatusCode.NoContent, string.Empty),
            _ => QueueHandler.Json(HttpStatusCode.NoContent, string.Empty));
        var gateway = CreateGateway(handler);
        var seat = Seat.Planned("exam-one", 7, SeatRole.Exam, Pool());

        var result = await gateway.DeleteSeatAsync(
            new DeleteSeatRequest("exam-one", seat, seat.Resources),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(3, handler.Requests.Count);
        Assert.IsTrue(handler.Requests.All(request => request.Method == HttpMethod.Delete));
        StringAssert.EndsWith(
            handler.Requests[0].Uri.AbsoluteUri,
            $"/virtualMachines/{seat.Resources.VmName}?api-version={ArmApiVersions.Compute}");
        StringAssert.EndsWith(
            handler.Requests[1].Uri.AbsoluteUri,
            $"/networkInterfaces/{seat.Resources.NicName}?api-version={ArmApiVersions.Network}");
        StringAssert.EndsWith(
            handler.Requests[2].Uri.AbsoluteUri,
            $"/disks/{seat.Resources.OsDiskName}?api-version={ArmApiVersions.Disks}");
    }

    [TestMethod]
    public async Task DeleteSeatAsync_ReportsADeleteOperationThatEndsFailed()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Accepted,
                string.Empty,
                ("Azure-AsyncOperation", "https://management.azure.com/delete-operation")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Failed","error":{"code":"ConflictingUserInput","message":"no"}}"""));
        var gateway = CreateGateway(handler);
        var seat = Seat.Planned("exam-one", 7, SeatRole.Exam, Pool());

        var result = await gateway.DeleteSeatAsync(
            new DeleteSeatRequest("exam-one", seat, seat.Resources),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual("ConflictingUserInput", result.AzureErrorCode);
    }

    [TestMethod]
    public async Task DeleteResourceGroupAsync_WaitsAndConfirmsMissing()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Accepted,
                "{}",
                ("Location",
                    "https://management.azure.com/delete-operation")),
            _ => QueueHandler.Json(
                HttpStatusCode.NotFound,
                """{"error":{"code":"ResourceGroupNotFound","message":"gone"}}"""));
        var gateway = CreateGateway(handler);

        var result = await gateway.DeleteResourceGroupAsync(
            new DeleteResourceGroupRequest(
                "exam-one",
                Pool(),
                "rg-riseproof-exam"),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(
            HttpMethod.Delete,
            handler.Requests[0].Method);
        Assert.AreEqual(
            HttpMethod.Get,
            handler.Requests[1].Method);
        Assert.AreEqual(2, handler.Requests.Count);
    }

    [TestMethod]
    public async Task ResourceGroupCleanup_ReportsAcceptedPendingWithoutMonitor()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Accepted,
                "{}"));
        var gateway = CreateGateway(handler);

        var result = await gateway
            .DeleteResourceGroupForCleanupAsync(
                new DeleteResourceGroupRequest(
                    "exam-one",
                    Pool(),
                    "rg-riseproof-exam"),
                CancellationToken.None);

        Assert.AreEqual(
            ResourceGroupCleanupState.DeleteAcceptedPending,
            result.State);
        Assert.AreEqual(202, result.HttpStatus);
        Assert.IsTrue(result.AcceptedByAzure);
    }

    [TestMethod]
    public async Task ResourceGroupCleanup_ReportsDeleteRejected()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Conflict,
                """{"error":{"code":"ScopeLocked","message":"locked"}}"""));
        var gateway = CreateGateway(handler);

        var result = await gateway
            .DeleteResourceGroupForCleanupAsync(
                new DeleteResourceGroupRequest(
                    "exam-one",
                    Pool(),
                    "rg-riseproof-exam"),
                CancellationToken.None);

        Assert.AreEqual(
            ResourceGroupCleanupState.DeleteNotAccepted,
            result.State);
        Assert.AreEqual(409, result.HttpStatus);
        Assert.IsFalse(result.AcceptedByAzure);
        Assert.AreEqual("ScopeLocked", result.AzureErrorCode);
    }

    [TestMethod]
    public async Task DeleteResourceGroupAsync_RejectsUnexpectedScope()
    {
        var gateway = CreateGateway(new QueueHandler());

        await Assert.ThrowsAsync<InvalidOperationException>(
            () => gateway.DeleteResourceGroupAsync(
                new DeleteResourceGroupRequest(
                    "exam-one",
                    Pool(),
                    "rg-someone-else"),
                CancellationToken.None));
    }

    [TestMethod]
    public void AzureDeploymentScope_RejectsAbsoluteSubnetId()
    {
        Assert.Throws<ArgumentException>(
            () => new AzureDeploymentScope(
                SubscriptionId,
                "westeurope",
                "rg-riseproof-exam",
                $"https://management.azure.com/subscriptions/{SubscriptionId}/resourceGroups/rg-riseproof-exam/providers/Microsoft.Network/virtualNetworks/rise-vnet/subnets/rise-subnet",
                "exam-one",
                "2026-12-20",
                "rise-proof-owner"));
    }

    private static AzureComputeGateway CreateGateway(
        QueueHandler handler,
        bool supportsGeneration2 = false)
    {
        var pool = Pool();
        var profiles = new AzureSkuProfileStore();
        profiles.Set(
            pool,
            new AzureSkuProfile(
                "standardBSFamily",
                1,
                supportsGeneration2,
                true,
                false,
                ["1", "2", "3"]));
        var client = new ArmHttpClient(new FakeCredential(), handler);
        return new AzureComputeGateway(
            client,
            [
                new AzureDeploymentScope(
                    SubscriptionId,
                    "westeurope",
                    "rg-riseproof-exam",
                    $"/subscriptions/{SubscriptionId}/resourceGroups/rg-riseproof-exam/providers/Microsoft.Network/virtualNetworks/rise-vnet/subnets/rise-subnet",
                    "exam-one",
                    "2026-12-20",
                    "rise-proof-owner"),
            ],
            profiles);
    }

    private static PoolKey Pool() =>
        new(
            SubscriptionId,
            "westeurope",
            "1",
            "Standard_B1s");

    private static IReadOnlyDictionary<string, string> ResourceIds(
        string body)
    {
        using var document = JsonDocument.Parse(body);
        var ids = new SortedDictionary<string, string>(
            StringComparer.Ordinal);
        CollectResourceIds(
            document.RootElement,
            "$",
            ids);
        return ids;
    }

    private static void CollectResourceIds(
        JsonElement element,
        string path,
        IDictionary<string, string> ids)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (var property in element.EnumerateObject())
                {
                    var childPath =
                        $"{path}.{property.Name}";
                    if ((property.Name.Equals(
                                "id",
                                StringComparison.OrdinalIgnoreCase)
                            || property.Name.EndsWith(
                                "Id",
                                StringComparison.Ordinal))
                        && property.Value.ValueKind
                            == JsonValueKind.String)
                    {
                        ids[childPath] =
                            property.Value.GetString()!;
                    }

                    CollectResourceIds(
                        property.Value,
                        childPath,
                        ids);
                }

                break;
            case JsonValueKind.Array:
                var index = 0;
                foreach (var item in element.EnumerateArray())
                {
                    CollectResourceIds(
                        item,
                        $"{path}[{index}]",
                        ids);
                    index++;
                }

                break;
        }
    }

    private static void AssertRelativeResourceIds(
        IEnumerable<string> values)
    {
        foreach (var value in values)
        {
            StringAssert.StartsWith(value, "/");
            Assert.IsFalse(
                value.Contains(
                    "management.azure.com",
                    StringComparison.OrdinalIgnoreCase));
            Assert.IsFalse(
                Uri.TryCreate(
                    value,
                    UriKind.Absolute,
                    out _));
        }
    }
}
