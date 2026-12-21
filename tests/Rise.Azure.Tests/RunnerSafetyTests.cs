using System.Net;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Runner;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class RunnerSafetyTests
{
    private const string AllowedSubscription =
        "00000000-0000-0000-0000-000000000000";

    [TestMethod]
    public void Validate_RejectsMoreThanTwentyVmsInRun()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(seatCount: 21),
                Allowed()));

        Assert.AreEqual("MaximumVmsPerRun", exception.Rule);
    }

    [TestMethod]
    public void Validate_RejectsSubscriptionOutsideFixedList()
    {
        var config = Valid(
            subscriptionId:
                "00000000-0000-0000-0000-000000000001");

        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                config,
                Allowed()));

        Assert.AreEqual("AllowedSubscription", exception.Rule);
    }

    [TestMethod]
    public void Validate_RejectsVmSizeOutsideFixedList()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(vmSize: "Standard_D2s_v5"),
                Allowed()));

        Assert.AreEqual("AllowedVmSize", exception.Rule);
    }

    [TestMethod]
    public void Validate_RejectsResourceGroupPrefixOutsideScope()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(prefix: "rg-other-"),
                Allowed()));

        Assert.AreEqual("ResourceGroupPrefix", exception.Rule);
    }

    [TestMethod]
    public void Validate_RejectsEstimateAboveFiveUsd()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(
                    price: 2m,
                    maxMinutes: 60),
                Allowed()));

        Assert.AreEqual("MaximumEstimatedCost", exception.Rule);
    }

    [TestMethod]
    public void Validate_AcceptsQuotaInjectionFortyVCpus()
    {
        RunnerSafetyPolicy.Validate(
            Valid(),
            Allowed(),
            RunnerFaultParser.Parse(
                "overstate-quota:westeurope=40"));
    }

    [TestMethod]
    public void Validate_RejectsQuotaInjectionAboveTwoHundredVCpus()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(),
                Allowed(),
                new RunnerFault(
                    RunnerFaultKind.OverstateQuota,
                    "westeurope",
                    201)));

        Assert.AreEqual("OverstateQuotaLimit", exception.Rule);
        StringAssert.Contains(
            exception.Message,
            "200");
    }

    [TestMethod]
    public void Validate_RejectsQuotaInjectionWithoutValue()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(),
                Allowed(),
                new RunnerFault(
                    RunnerFaultKind.OverstateQuota,
                    "westeurope")));

        Assert.AreEqual("OverstateQuotaLimit", exception.Rule);
    }

    [TestMethod]
    public void RequiredTags_UseOwnerAndDeleteAfterFromConfig()
    {
        var tags = RunnerSafetyPolicy.RequiredTags(Valid());

        Assert.AreEqual(4, tags.Count);
        Assert.AreEqual("rise-proof", tags["purpose"]);
        Assert.AreEqual("exam-safe", tags["rise-proof"]);
        Assert.AreEqual("rise-proof-owner", tags["owner"]);
        Assert.AreEqual("2026-12-21", tags["delete-after"]);
    }

    [TestMethod]
    [DataRow("")]
    [DataRow("owner name")]
    [DataRow("123456789012345678901234567890123")]
    public void Validate_RejectsMissingOrInvalidOwner(string owner)
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerSafetyPolicy.Validate(
                Valid(owner: owner),
                Allowed()));

        Assert.AreEqual("Owner", exception.Rule);
    }

    [TestMethod]
    public void ConfigReader_RejectsMissingOwnerField()
    {
        var source = File.ReadAllText(
            Path.Combine(
                AppContext.BaseDirectory,
                "example-config.json"));
        var node = JsonNode.Parse(source)!
            .AsObject();
        node.Remove("owner");
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "missing-owner-config.json");
        File.WriteAllText(path, node.ToJsonString());
        try
        {
            var exception = Assert.Throws<RunnerSafetyException>(
                () => RunConfigurationReader.Read(path));

            Assert.AreEqual("ConfigFile", exception.Rule);
            StringAssert.Contains(
                exception.Message,
                "Owner");
        }
        finally
        {
            File.Delete(path);
        }
    }

    [TestMethod]
    public async Task CleanupGuard_AlwaysCleansUpAfterException()
    {
        var cleaned = 0;
        var expected = new InvalidOperationException("stop");
        var guard = new CleanupGuard(
            TimeSpan.FromSeconds(5));

        var exception = await Assert.ThrowsAsync<InvalidOperationException>(
            () => guard.ExecuteAsync(
                _ => throw expected,
                cancellation =>
                {
                    cancellation.ThrowIfCancellationRequested();
                    cleaned++;
                    return Task.CompletedTask;
                }));

        Assert.AreSame(expected, exception);
        Assert.AreEqual(1, cleaned);
    }

    [TestMethod]
    public async Task CleanupGuard_CleansUpWhenWorkCancellationIsCtrlC()
    {
        var cleaned = false;
        var guard = new CleanupGuard(
            TimeSpan.FromSeconds(5));
        using var cancellation =
            new CancellationTokenSource();

        await Assert.ThrowsAsync<OperationCanceledException>(
            async () =>
            {
                var execution = guard.ExecuteAsync(
                    async token =>
                    {
                        cancellation.Cancel();
                        await Task.Delay(
                            TimeSpan.FromMinutes(1),
                            token);
                    },
                    _ =>
                    {
                        cleaned = true;
                        return Task.CompletedTask;
                    },
                    cancellation.Token);
                await execution;
            });

        Assert.IsTrue(cleaned);
    }

    [TestMethod]
    public void CleanupGuard_EnforcesThirtyMinuteOverallBudget()
    {
        Assert.AreEqual(
            TimeSpan.FromMinutes(30),
            new CleanupGuard().Timeout);
    }

    [TestMethod]
    public async Task BoundedComputeGateway_RejectsTwentyFirstUniqueVm()
    {
        var fake = new FakeComputeGateway();
        var gateway = new BoundedComputeGateway(
            fake,
            AllowedSubscription,
            "rg-riseproof-");
        for (var seatNumber = 1; seatNumber <= 20; seatNumber++)
        {
            var response = await gateway.CreateAsync(
                Request(seatNumber),
                CancellationToken.None);
            Assert.IsTrue(response.Succeeded);
        }

        var exception = await Assert.ThrowsAsync<RunnerSafetyException>(
            () => gateway.CreateAsync(
                Request(21),
                CancellationToken.None));

        Assert.AreEqual("MaximumVmsPerRun", exception.Rule);
        Assert.AreEqual(20, fake.CreateCalls);
    }

    [TestMethod]
    public async Task BoundedComputeGateway_EnforcesConcurrentTwentyVmLimit()
    {
        var fake = new FakeComputeGateway();
        var gateway = new BoundedComputeGateway(
            fake,
            AllowedSubscription,
            "rg-riseproof-");
        var calls = Enumerable.Range(1, 21)
            .Select(seatNumber =>
                gateway.CreateAsync(
                    Request(seatNumber),
                    CancellationToken.None))
            .ToArray();
        var rejected = 0;
        foreach (var call in calls)
        {
            try
            {
                await call;
            }
            catch (RunnerSafetyException)
            {
                rejected++;
            }
        }

        Assert.AreEqual(20, fake.CreateCalls);
        Assert.AreEqual(1, rejected);
    }

    [TestMethod]
    public async Task BoundedComputeGateway_RejectsAnotherSubscription()
    {
        var gateway = new BoundedComputeGateway(
            new FakeComputeGateway(),
            AllowedSubscription,
            "rg-riseproof-");
        var request = new CreateSeatRequest(
            "exam-safe",
            Seat.Planned(
                "exam-safe",
                1,
                SeatRole.Exam,
                new PoolKey(
                    "00000000-0000-0000-0000-000000000001",
                    "westeurope",
                    "1",
                    "Standard_B1s")));

        var exception = await Assert.ThrowsAsync<RunnerSafetyException>(
            () => gateway.CreateAsync(
                request,
                CancellationToken.None));

        Assert.AreEqual("SubscriptionScope", exception.Rule);
    }

    [TestMethod]
    public async Task BoundedComputeGateway_ForwardsQuotaFailureForCacheInvalidation()
    {
        string? observedCode = null;
        string? observedMessage = null;
        var gateway = new BoundedComputeGateway(
            new FailingComputeGateway(
                "OperationNotAllowed",
                "Total Regional Cores quota exceeded"),
            AllowedSubscription,
            "rg-riseproof-",
            failureObserver: (_, code, message) =>
            {
                observedCode = code;
                observedMessage = message;
            });

        var result = await gateway.CreateAsync(
            Request(1),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual("OperationNotAllowed", observedCode);
        StringAssert.Contains(
            observedMessage,
            "quota");
    }

    [TestMethod]
    public async Task BoundedComputeGateway_RejectsCleanupOutsideProofPrefix()
    {
        var gateway = new BoundedComputeGateway(
            new FakeComputeGateway(),
            AllowedSubscription,
            "rg-riseproof-");

        var exception = await Assert.ThrowsAsync<RunnerSafetyException>(
            () => gateway.DeleteResourceGroupAsync(
                new DeleteResourceGroupRequest(
                    "exam-safe",
                    Pool(),
                    "rg-someone-else"),
                CancellationToken.None));

        Assert.AreEqual("ResourceGroupScope", exception.Rule);
    }

    [TestMethod]
    public void ArgumentParser_RejectsDuplicateFault()
    {
        var exception = Assert.Throws<RunnerSafetyException>(
            () => RunnerArgumentParser.Parse(
            [
                "--config",
                "run.json",
                "--fault",
                "policy-deny:westeurope",
                "--fault",
                "policy-deny:swedencentral",
            ]));

        Assert.AreEqual("CliSyntax", exception.Rule);
    }

    [TestMethod]
    public async Task DryRun_DoesNotConstructAnAzureClient()
    {
        var constructed = false;
        var output = new StringWriter();
        var error = new StringWriter();
        var configPath = Path.Combine(
            AppContext.BaseDirectory,
            "example-config.json");

        var exitCode = await RiseRunApplication.RunAsync(
            [
                "--config",
                configPath,
                "--dry-run",
            ],
            output,
            error,
            new RiseRunOptions
            {
                ClientFactory = (_, _, _) =>
                {
                    constructed = true;
                    throw new InvalidOperationException(
                        "Azure client must not be constructed.");
                },
                AllowedSubscriptionsPath = Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json"),
                TimeProvider = new FixedTimeProvider(
                    DateTimeOffset.Parse(
                        "2026-12-20T00:00:00Z",
                        System.Globalization.CultureInfo.InvariantCulture)),
            });

        Assert.AreEqual(0, exitCode, error.ToString());
        Assert.IsFalse(constructed);
        StringAssert.Contains(
            output.ToString(),
            "geen Azure-aanroep wordt uitgevoerd");
        StringAssert.Contains(
            output.ToString(),
            "owner=rise-proof-owner");
        StringAssert.Contains(
            output.ToString(),
            "20 minuten per groep, 30 minuten overall");
    }

    [TestMethod]
    public async Task AccessCheck_UsesExactlyOneSubscriptionGetAndNoWrites()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                $$"""
                {
                  "subscriptionId": "{{AllowedSubscription}}",
                  "displayName": "RISE proof",
                  "state": "Enabled"
                }
                """));
        var output = new StringWriter();
        var error = new StringWriter();

        var exitCode = await RiseRunApplication.RunAsync(
            [
                "--config",
                Path.Combine(
                    AppContext.BaseDirectory,
                    "example-config.json"),
                "--check-access",
            ],
            output,
            error,
            new RiseRunOptions
            {
                ClientFactory = (_, requestStarted, completed) =>
                    new ArmHttpClient(
                        new FakeCredential(),
                        handler,
                        evidenceSink: completed,
                        requestStartedSink: requestStarted),
                AllowedSubscriptionsPath = Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json"),
            });

        Assert.AreEqual(0, exitCode, error.ToString());
        Assert.AreEqual(1, handler.Requests.Count);
        var request = handler.Requests.Single();
        Assert.AreEqual(HttpMethod.Get, request.Method);
        Assert.AreEqual(
            $"https://management.azure.com/subscriptions/{AllowedSubscription}?api-version=2022-12-01",
            request.Uri.AbsoluteUri);
        Assert.IsNull(request.Body);
        StringAssert.Contains(
            output.ToString(),
            "Toegangscontrole HTTP: 200");
        StringAssert.Contains(
            output.ToString(),
            "Weergavenaam: RISE proof");
        StringAssert.Contains(
            output.ToString(),
            "Subscription-status: Enabled");
    }

    [TestMethod]
    public async Task AccessCheck_ReportsFailureWithoutASecondRequest()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Forbidden,
                """{"error":{"code":"AuthorizationFailed","message":"denied"}}"""));
        var output = new StringWriter();

        var exitCode = await RiseRunApplication.RunAsync(
            [
                "--config",
                Path.Combine(
                    AppContext.BaseDirectory,
                    "example-config.json"),
                "--check-access",
            ],
            output,
            new StringWriter(),
            new RiseRunOptions
            {
                ClientFactory = (_, requestStarted, completed) =>
                    new ArmHttpClient(
                        new FakeCredential(),
                        handler,
                        evidenceSink: completed,
                        requestStartedSink: requestStarted),
                AllowedSubscriptionsPath = Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json"),
            });

        Assert.AreEqual(1, exitCode);
        Assert.AreEqual(1, handler.Requests.Count);
        StringAssert.Contains(
            output.ToString(),
            "Toegangscontrole HTTP: 403");
        StringAssert.Contains(
            output.ToString(),
            "Foutcode: AuthorizationFailed");
    }

    [TestMethod]
    public async Task AccessCheck_PrintsKnownTokenExpiryUtc()
    {
        var expires = new DateTimeOffset(
            2026,
            12,
            20,
            5,
            0,
            0,
            TimeSpan.Zero);
        var token = JwtWithExpiry(expires);
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                $$"""
                {
                  "subscriptionId": "{{AllowedSubscription}}",
                  "displayName": "RISE proof",
                  "state": "Enabled"
                }
                """));
        var output = new StringWriter();
        var oldEnvironmentToken =
            Environment.GetEnvironmentVariable(
                RiseArmCredentialFactory
                    .AccessTokenEnvironmentVariable);
        Environment.SetEnvironmentVariable(
            RiseArmCredentialFactory
                .AccessTokenEnvironmentVariable,
            token);
        try
        {

            var exitCode = await RiseRunApplication.RunAsync(
                [
                    "--config",
                    Path.Combine(
                        AppContext.BaseDirectory,
                        "example-config.json"),
                    "--check-access",
                ],
                output,
                new StringWriter(),
                new RiseRunOptions
                {
                    ClientFactory = (
                        _,
                        requestStarted,
                        completed) =>
                        new ArmHttpClient(
                            new StaticAccessTokenCredential(
                                token,
                                new FixedTimeProvider(
                                    expires.AddMinutes(-5))),
                            handler,
                            evidenceSink: completed,
                            requestStartedSink: requestStarted),
                    AllowedSubscriptionsPath = Path.Combine(
                        AppContext.BaseDirectory,
                        "allowed-subscriptions.json"),
                });

            Assert.AreEqual(0, exitCode);
            StringAssert.Contains(
                output.ToString(),
                $"Token verloopt UTC: {expires:O}");
            StringAssert.Contains(
                output.ToString(),
                "Tokenbron: RISE_ARM_ACCESS_TOKEN");
            StringAssert.Contains(
                output.ToString(),
                "WAARSCHUWING: RISE_ARM_ACCESS_TOKEN");
            Assert.IsFalse(
                output.ToString().Contains(
                    token,
                    StringComparison.Ordinal));
        }
        finally
        {
            Environment.SetEnvironmentVariable(
                RiseArmCredentialFactory
                    .AccessTokenEnvironmentVariable,
                oldEnvironmentToken);
        }
    }

    [TestMethod]
    public async Task InvalidModes_DoNotConstructAzureClient()
    {
        var constructed = false;

        var exitCode = await RiseRunApplication.RunAsync(
            [
                "--config",
                Path.Combine(
                    AppContext.BaseDirectory,
                    "example-config.json"),
                "--dry-run",
                "--check-access",
            ],
            new StringWriter(),
            new StringWriter(),
            new RiseRunOptions
            {
                ClientFactory = (_, _, _) =>
                {
                    constructed = true;
                    throw new InvalidOperationException();
                },
                AllowedSubscriptionsPath = Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json"),
            });

        Assert.AreEqual(2, exitCode);
        Assert.IsFalse(constructed);
    }

    [TestMethod]
    public async Task FailedDryRun_DoesNotConstructAzureClient()
    {
        var constructed = false;

        var exitCode = await RiseRunApplication.RunAsync(
            [
                "--config",
                Path.Combine(
                    AppContext.BaseDirectory,
                    "missing-run-config.json"),
                "--dry-run",
            ],
            new StringWriter(),
            new StringWriter(),
            new RiseRunOptions
            {
                ClientFactory = (_, _, _) =>
                {
                    constructed = true;
                    throw new InvalidOperationException();
                },
                AllowedSubscriptionsPath = Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json"),
            });

        Assert.AreEqual(2, exitCode);
        Assert.IsFalse(constructed);
    }

    [TestMethod]
    public async Task SafetyRefusal_DoesNotConstructAzureClient()
    {
        var constructed = false;

        var exitCode = await RiseRunApplication.RunAsync(
            [
                "--config",
                Path.Combine(
                    AppContext.BaseDirectory,
                    "example-config.json"),
                "--fault",
                "overstate-quota:westeurope=201",
            ],
            new StringWriter(),
            new StringWriter(),
            new RiseRunOptions
            {
                ClientFactory = (_, _, _) =>
                {
                    constructed = true;
                    throw new InvalidOperationException();
                },
                AllowedSubscriptionsPath = Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json"),
            });

        Assert.AreEqual(2, exitCode);
        Assert.IsFalse(constructed);
    }

    [TestMethod]
    public async Task EnvironmentAccessToken_IsPreferredAndNeverAddedToEvidence()
    {
        const string testToken = "unit-test-token";
        var fallbackCreated = false;
        var credential = RiseArmCredentialFactory.Create(
            testToken,
            () =>
            {
                fallbackCreated = true;
                return new FakeCredential();
            });
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                "{}"));
        var ledger = new AzureRunLedger();
        using var client = new ArmHttpClient(
            credential,
            handler,
            evidenceSink: ledger.Record);

        await client.SendAsync(
            HttpMethod.Get,
            new Uri(
                "https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000000"));

        Assert.IsFalse(fallbackCreated);
        Assert.AreEqual(
            $"Bearer {testToken}",
            handler.Requests.Single().Authorization);
        var evidenceJson = JsonSerializer.Serialize(
            ledger.Snapshot());
        Assert.IsFalse(
            evidenceJson.Contains(
                testToken,
                StringComparison.Ordinal));
    }

    [TestMethod]
    public async Task PolicyFault_UsesResourceGroupRestAssignmentAndWaitsForDeny()
    {
        var policyDenied =
            RealFixture.Response(
                "request-disallowed-by-policy.json",
                "request-disallowed-by-policy");
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ => policyDenied);
        var config = Valid();
        config.Pools.RemoveAt(1);
        var controller = new AzureRunController(
            new ArmHttpClient(
                new FakeCredential(),
                handler),
            config,
            new AzureSkuProfileStore(),
            (_, _) => Task.CompletedTask);
        await controller
            .ProvisionAsync(CancellationToken.None);
        StringAssert.Contains(
            handler.Requests[0].Body,
            "\"purpose\":\"rise-proof\"");
        StringAssert.Contains(
            handler.Requests[0].Body,
            "\"rise-proof\":\"exam-safe\"");
        StringAssert.Contains(
            handler.Requests[0].Body,
            "\"owner\":\"rise-proof-owner\"");
        StringAssert.Contains(
            handler.Requests[0].Body,
            "\"delete-after\":\"2026-12-21\"");

        await controller.ActivatePolicyFaultAsync(
            new RunnerFault(
                RunnerFaultKind.PolicyDeny,
                "westeurope"),
            CancellationToken.None);

        var assignment = handler.Requests[2];
        StringAssert.Contains(
            assignment.Uri.AbsoluteUri,
            "/resourceGroups/rg-riseproof-");
        StringAssert.Contains(
            assignment.Uri.AbsoluteUri,
            "providers/Microsoft.Authorization/policyAssignments/rise-policy-deny");
        StringAssert.Contains(
            assignment.Body,
            "/policyDefinitions/e56962a6-4747-49cd-b67b-bf8b01975c4c");
        StringAssert.Contains(
            assignment.Body,
            "\"swedencentral\"");
        using var assignmentBody =
            JsonDocument.Parse(assignment.Body!);
        var policyDefinitionId =
            assignmentBody.RootElement
                .GetProperty("properties")
                .GetProperty("policyDefinitionId")
                .GetString();
        StringAssert.StartsWith(
            policyDefinitionId,
            "/providers/Microsoft.Authorization/");
        Assert.IsFalse(
            policyDefinitionId!
                .Contains(
                    "management.azure.com",
                    StringComparison.OrdinalIgnoreCase));
        Assert.AreEqual(
            HttpMethod.Put,
            handler.Requests[3].Method);
        StringAssert.Contains(
            handler.Requests[3].Uri.AbsoluteUri,
            "/virtualNetworks/rise-policy-check-01");
        Assert.AreEqual(4, handler.Requests.Count);
    }

    private static RunConfiguration Valid(
        int seatCount = 2,
        string subscriptionId = AllowedSubscription,
        string vmSize = "Standard_B1s",
        decimal price = 0.012m,
        int maxMinutes = 10,
        string prefix = "rg-riseproof-",
        string owner = "rise-proof-owner") =>
        new()
        {
            SubscriptionId = subscriptionId,
            ExamName = "exam-safe",
            Owner = owner,
            SeatCount = seatCount,
            Pools =
            [
                new RunPoolConfiguration
                {
                    Region = "westeurope",
                    Zones = ["1", "2"],
                    VmSize = vmSize,
                    PricePerHourUsd = price,
                },
                new RunPoolConfiguration
                {
                    Region = "swedencentral",
                    Zones = ["1", "2"],
                    VmSize = vmSize,
                    PricePerHourUsd = price,
                },
            ],
            MaxMinutes = maxMinutes,
            TickIntervalSeconds = 2,
            ProbeEnabled = true,
            DeleteAfter = "2026-12-21",
            ResourceGroupPrefix = prefix,
        };

    private static HashSet<string> Allowed() =>
        [AllowedSubscription];

    private static CreateSeatRequest Request(int seatNumber) =>
        new(
            "exam-safe",
            Seat.Planned(
                "exam-safe",
                seatNumber,
                SeatRole.Exam,
                new PoolKey(
                    AllowedSubscription,
                    "westeurope",
                    "1",
                    "Standard_B1s")));

    private static PoolKey Pool() =>
        new(
            AllowedSubscription,
            "westeurope",
            "1",
            "Standard_B1s");

    private class FakeComputeGateway : IComputeGateway
    {
        private int createCalls;

        public int CreateCalls => Volatile.Read(
            ref createCalls);

        public virtual Task<PortCallResult<ComputeOperationResult>> CreateAsync(
            CreateSeatRequest request,
            CancellationToken cancellationToken)
        {
            Interlocked.Increment(ref createCalls);
            return Task.FromResult(
                new PortCallResult<ComputeOperationResult>(
                    true,
                    new ComputeOperationResult(null, null)));
        }

        public Task<PortCallResult<IReadOnlyList<VmObservation>>>
            ObserveAsync(
                ObserveVmsRequest request,
                CancellationToken cancellationToken) =>
            Task.FromResult<
                PortCallResult<IReadOnlyList<VmObservation>>>(
                new(true, []));

        public Task<PortCallResult<VmObservation?>>
            ObserveOperationAsync(
                ObserveOperationRequest request,
                CancellationToken cancellationToken) =>
            Task.FromResult(
                new PortCallResult<VmObservation?>(true));

        public Task<PortCallResult<bool>> DeleteSeatAsync(
            DeleteSeatRequest request,
            CancellationToken cancellationToken) =>
            Task.FromResult(
                new PortCallResult<bool>(true, true));

        public Task<PortCallResult<ComputeOperationResult>>
            DeleteResourceGroupAsync(
                DeleteResourceGroupRequest request,
                CancellationToken cancellationToken) =>
            Task.FromResult(
                new PortCallResult<ComputeOperationResult>(
                    true,
                    new ComputeOperationResult(null, null)));
    }

    private sealed class FailingComputeGateway(
        string code,
        string message) : FakeComputeGateway
    {
        public override Task<PortCallResult<ComputeOperationResult>> CreateAsync(
            CreateSeatRequest request,
            CancellationToken cancellationToken) =>
            Task.FromResult(
                new PortCallResult<ComputeOperationResult>(
                    false,
                    azureErrorCode: code,
                    azureErrorMessage: message,
                    httpStatus: 409));
    }

    private sealed class FixedTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }

    private static string JwtWithExpiry(
        DateTimeOffset expires)
    {
        var payload = JsonSerializer.SerializeToUtf8Bytes(
            new
            {
                exp = expires.ToUnixTimeSeconds(),
            });
        return string.Join(
            ".",
            "eyJhbGciOiJub25lIn0",
            Convert.ToBase64String(payload)
                .TrimEnd('=')
                .Replace('+', '-')
                .Replace('/', '_'),
            string.Empty);
    }
}
