using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;
using Rise.Runner;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class RunCommandProbeTests
{
    private const string SubscriptionId =
        "00000000-0000-0000-0000-000000000001";

    [TestMethod]
    public async Task ObserveAsync_StartsIdempotentProbeWhenMissing()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(HttpStatusCode.NotFound, "{}"),
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Succeeded"}}"""));
        var probe = Create(handler);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(false, result.Value?[0].Succeeded);
        Assert.AreEqual(HttpMethod.Get, handler.Requests[0].Method);
        Assert.AreEqual(HttpMethod.Put, handler.Requests[1].Method);
        StringAssert.Contains(
            handler.Requests[1].Body,
            "echo rise-probe-ok");
        StringAssert.Contains(
            handler.Requests[1].Uri.AbsoluteUri,
            "rise-probe-v1-1");
        Assert.IsFalse(
            handler.Requests[1]
                .Uri
                .AbsoluteUri
                .Contains(
                    "$expand",
                    StringComparison.Ordinal));
        Assert.AreEqual(
            1,
            result.CallCosts.Single(
                cost => cost.Kind == GovernorCallKind.ArmWrite).Count);
    }

    [TestMethod]
    public async Task ObserveAsync_RequiresSuccessMarkerWithoutWaitingForDelete()
    {
        var outputSink = new List<string>();
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "properties": {
                    "instanceView": {
                      "executionState": "Succeeded",
                      "exitCode": 0,
                      "output": "rise-probe-ok\n"
                    }
                  }
                }
                """),
            _ => QueueHandler.Json(
                HttpStatusCode.NoContent,
                string.Empty));
        var probe = Create(handler, outputSink.Add);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(true, result.Value?[0].Succeeded);
        Assert.AreEqual(1, handler.Requests.Count);
        StringAssert.Contains(outputSink.Single(), "rise-probe-ok");
    }

    [TestMethod]
    public async Task ObserveAsync_RequestsExpandedInstanceViewForReadyProbe()
    {
        var handler = new QueueHandler(
            request =>
            {
                var query =
                    request.RequestUri!.Query;
                var hasExpand =
                    query.Contains(
                        "$expand=instanceView",
                        StringComparison.Ordinal);
                return QueueHandler.Json(
                    HttpStatusCode.OK,
                    hasExpand
                        ? """
                          {
                            "properties": {
                              "provisioningState": "Succeeded",
                              "asyncExecution": true,
                              "instanceView": {
                                "executionState": "Succeeded",
                                "executionMessage": "Execution completed",
                                "exitCode": 0,
                                "output": "rise-probe-ok\n",
                                "error": "",
                                "startTime": "2026-12-20T04:14:30+00:00",
                                "endTime": "2026-12-20T04:14:30+00:00"
                              }
                            }
                          }
                          """
                        : """
                          {
                            "properties": {
                              "provisioningState": "Succeeded",
                              "asyncExecution": true
                            }
                          }
                          """);
            });
        var probe = Create(handler);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(
            true,
            result.Value?.Single().Succeeded);
        var request = handler.Requests.Single();
        Assert.AreEqual(HttpMethod.Get, request.Method);
        StringAssert.Contains(
            request.Uri.AbsoluteUri,
            "?api-version=2026-04-01&$expand=instanceView");
        Assert.IsFalse(
            request.Uri.AbsoluteUri.Contains(
                "%24expand",
                StringComparison.OrdinalIgnoreCase));
    }

    [TestMethod]
    public async Task ObserveAsync_RejectsUnexpectedOutput()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "properties": {
                    "instanceView": {
                      "executionState": "Succeeded",
                      "exitCode": 0,
                      "output": "different"
                    }
                  }
                }
                """));
        var probe = Create(handler);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(false, result.Value?[0].Succeeded);
        Assert.AreEqual(1, handler.Requests.Count);
    }

    [TestMethod]
    public async Task ObserveAsync_AcceptsMarkerWithinWarningOutput()
    {
        RunCommandDiagnostic? diagnostic = null;
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "properties": {
                    "provisioningState": "Succeeded",
                    "instanceView": {
                      "executionState": "Succeeded",
                      "exitCode": 0,
                      "output": "warning: extension banner\nrise-probe-ok\n",
                      "error": "transient display warning"
                    }
                  }
                }
                """));
        var probe = Create(
            handler,
            diagnosticSink: value =>
                diagnostic = value);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(true, result.Value?[0].Succeeded);
        Assert.AreEqual(
            "Succeeded",
            diagnostic?.ExecutionState);
        Assert.AreEqual(0, diagnostic?.ExitCode);
        StringAssert.Contains(
            diagnostic?.Output,
            "rise-probe-ok");
        StringAssert.Contains(
            diagnostic?.Error,
            "display warning");
        Assert.AreEqual(
            diagnostic,
            probe.GetDiagnostic(
                SeatName()));
    }

    [TestMethod]
    public async Task ObserveAsync_TruncatesLargeOutputToFourKiB()
    {
        string? logged = null;
        var output = new string('x', 5_000) + "rise-probe-ok";
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                $$"""
                {
                  "properties": {
                    "instanceView": {
                      "executionState": "Succeeded",
                      "exitCode": 0,
                      "output": {{System.Text.Json.JsonSerializer.Serialize(output)}}
                    }
                  }
                }
                """),
            _ => QueueHandler.Json(
                HttpStatusCode.NoContent,
                string.Empty));
        var probe = Create(
            handler,
            value => logged = value);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(true, result.Value?[0].Succeeded);
        Assert.AreEqual(1, handler.Requests.Count);
        Assert.IsNotNull(logged);
        Assert.IsTrue(
            Encoding.UTF8.GetByteCount(logged![(
                logged.IndexOf(':', StringComparison.Ordinal) + 1)..])
            <= 4_096);
    }

    [TestMethod]
    public async Task DisabledProbe_ReturnsSuccessWithoutHttp()
    {
        var handler = new QueueHandler();
        var probe = Create(handler, enabled: false);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(true, result.Value?[0].Succeeded);
        Assert.AreEqual(0, handler.Requests.Count);
    }

    [TestMethod]
    public async Task ObserveAsync_SkipsProbeBeforeCreateClaimCanIssueNicPut()
    {
        var handler = new QueueHandler();
        var probe = Create(handler);
        var now = new DateTimeOffset(
            2026,
            12,
            20,
            0,
            0,
            0,
            TimeSpan.Zero);
        var creating = SeatStateMachine.Transition(
            Seat.Planned(
                "exam-one",
                1,
                SeatRole.Exam,
                Pool()),
            SeatState.Creating,
            now);

        var result = await probe.ObserveAsync(
            new ProbeObservationRequest(
                "exam-one",
                [creating]),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(false, result.Value?[0].Succeeded);
        Assert.AreEqual(0, handler.Requests.Count);
    }

    [TestMethod]
    public async Task ObserveAsync_TreatsPut404AsNoEvidenceYet()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.NotFound,
                "{}"),
            _ => QueueHandler.Json(
                HttpStatusCode.NotFound,
                """{"error":{"code":"ResourceNotFound","message":"VM not yet present"}}"""));
        var probe = Create(handler);

        var result = await probe.ObserveAsync(
            Request(),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(false, result.Value?[0].Succeeded);
        Assert.AreEqual(2, handler.Requests.Count);
    }

    [TestMethod]
    public async Task TickRunner_MarksVmReadyFromWarningPrefixedProbeOutput()
    {
        var config = new RunConfiguration
        {
            SubscriptionId = SubscriptionId,
            ExamName = "probe-ready",
            Owner = "rise-proof-owner",
            SeatCount = 1,
            Pools =
            [
                new RunPoolConfiguration
                {
                    Region = "westeurope",
                    Zones = ["1"],
                    VmSize = "Standard_B1s",
                    PricePerHourUsd = 0.012m,
                },
            ],
            MaxMinutes = 10,
            TickIntervalSeconds = 2,
            ProbeEnabled = true,
            DeleteAfter = "2026-12-21",
            ResourceGroupPrefix = "rg-riseproof-",
        };
        var now = new DateTimeOffset(
            2026,
            12,
            20,
            0,
            0,
            0,
            TimeSpan.Zero);
        var capacity = RunPlanner.DryRunCapacity(
            config,
            now);
        var plan = RunPlanner.CreatePlan(
            config,
            capacity,
            now);
        var planned = ReconcileExamState.FromPlan(plan)
            .Seats
            .Single();
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            now);
        var submitted = SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            now,
            now.AddMinutes(5));
        var state = new ReconcileExamState(
            plan,
            [submitted]);
        var store = new InMemorySeatStore();
        await store.SeedAsync(state);
        var clock = new VirtualClock(now);
        var wallClock = new FixedTimeProvider(now);
        var probeHandler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """
                {
                  "properties": {
                    "provisioningState": "Succeeded",
                    "instanceView": {
                      "executionState": "Succeeded",
                      "exitCode": 0,
                      "output": "warning: extension banner\nrise-probe-ok\n",
                      "error": ""
                    }
                  }
                }
                """));
        var scope = new AzureDeploymentScope(
            SubscriptionId,
            "westeurope",
            "rg-riseproof-probe-ready",
            $"/subscriptions/{SubscriptionId}/resourceGroups/rg-riseproof-probe-ready/providers/Microsoft.Network/virtualNetworks/rise-vnet/subnets/rise-subnet",
            config.ExamName,
            config.DeleteAfter,
            config.Owner);
        var probe = new RunCommandProbe(
            new ArmHttpClient(
                new FakeCredential(),
                probeHandler),
            [scope],
            true,
            wallClock);
        var runner = new TickRunner(
            clock,
            store,
            new ProbeReadyComputeGateway(
                submitted.Resources.VmName,
                now),
            new StaticCapacityProvider(capacity),
            new DisabledAvdGateway(),
            probe,
            new DisabledIdentityGateway(wallClock),
            new NullEventSink(),
            new TickRunnerOptions(4, 25),
            SeedInitialGovernor(config, now));

        var tick = await runner.RunAsync(
            new TickRequest(
                config.ExamName,
                new ReconcileParameters(
                    avdEnabled: false,
                    readinessEvidenceMaxAgeSeconds: 60)),
            CancellationToken.None);

        var ready = store.GetSeat(
            config.ExamName,
            submitted.SeatNumber);
        Assert.AreEqual(
            SeatState.Ready,
            ready?.State,
            JsonSerializer.Serialize(tick.Decision));
        Assert.AreEqual(1, probeHandler.Requests.Count);
        Assert.AreEqual(
            HttpMethod.Get,
            probeHandler.Requests[0].Method);
        Assert.IsTrue(
            probe.GetDiagnostic(
                    submitted.Resources.VmName)
                ?.Succeeded);
    }

    private static RunCommandProbe Create(
        QueueHandler handler,
        Action<string>? outputSink = null,
        bool enabled = true,
        Action<RunCommandDiagnostic>? diagnosticSink = null) =>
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
            ],
            enabled,
            outputSink: outputSink,
            diagnosticSink: diagnosticSink);

    private static Rise.Core.Ports.ProbeObservationRequest Request() =>
        new(
            "exam-one",
            [
                Seat.Planned(
                    "exam-one",
                    1,
                    SeatRole.Exam,
                    new PoolKey(
                        SubscriptionId,
                        "westeurope",
                        "1",
                        "Standard_B1s")),
            ]);

    private static PoolKey Pool() =>
        new(
            SubscriptionId,
            "westeurope",
            "1",
            "Standard_B1s");

    private static string SeatName() =>
        Seat.Planned(
            "exam-one",
            1,
            SeatRole.Exam,
            Pool())
            .Resources
            .VmName;

    private sealed class StaticCapacityProvider(
        IReadOnlyList<PoolCapacityAnswer> answers) :
        ICapacityProvider
    {
        public Task<PortCallResult<
            IReadOnlyList<PoolCapacityAnswer>>> GetAsync(
                CapacityRequest request,
                CancellationToken cancellationToken) =>
            Task.FromResult<
                PortCallResult<
                    IReadOnlyList<PoolCapacityAnswer>>>(
                new(true, answers));
    }

    private static GovernorSnapshot SeedInitialGovernor(
        RunConfiguration config,
        DateTimeOffset nowUtc)
    {
        var buckets = new Dictionary<string, GovernorBucketState>(
            StringComparer.Ordinal);
        foreach (var kind in Enum.GetValues<GovernorCallKind>())
        {
            var call = new GovernorCall(
                config.SubscriptionId,
                config.Pools[0].Region,
                kind);
            buckets[call.Bucket.StableId] =
                new GovernorBucketState(
                    call.Bucket,
                    1_000_000,
                    nowUtc);
        }

        return new GovernorSnapshot(buckets.Values);
    }

    private sealed class ProbeReadyComputeGateway(
        string vmName,
        DateTimeOffset observedAtUtc) :
        IComputeGateway
    {
        public Task<PortCallResult<ComputeOperationResult>> CreateAsync(
            CreateSeatRequest request,
            CancellationToken cancellationToken) =>
            throw new InvalidOperationException(
                "The ready-observation test must not create a VM.");

        public Task<PortCallResult<IReadOnlyList<VmObservation>>>
            ObserveAsync(
                ObserveVmsRequest request,
                CancellationToken cancellationToken) =>
            Task.FromResult<
                PortCallResult<IReadOnlyList<VmObservation>>>(
                new(
                    true,
                    [
                        new VmObservation(
                            vmName,
                            "Succeeded",
                            "Running",
                            observedAtUtc: observedAtUtc),
                    ]));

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

    private sealed class NullEventSink : IEventSink
    {
        public Task WriteAsync(
            IReadOnlyList<ReconcileEvent> events,
            CancellationToken cancellationToken) =>
            Task.CompletedTask;
    }

    private sealed class FixedTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }
}

[TestClass]
public sealed class JsonLinesEventSinkTests
{
    [TestMethod]
    public async Task WriteAsync_IsIdempotentForStableEventKey()
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "event-sink-test.jsonl");
        File.Delete(path);
        try
        {
            var item = new ReconcileEvent(
                new DateTimeOffset(
                    2026,
                    12,
                    20,
                    0,
                    0,
                    0,
                    TimeSpan.Zero),
                "exam-one",
                1,
                2,
                ReconcileActionKind.Create,
                SeatState.Creating,
                null,
                1,
                "test-rule");
            await using var sink = new JsonLinesEventSink(path);
            await sink.WriteAsync([item], CancellationToken.None);
            await sink.WriteAsync([item], CancellationToken.None);

            var lines = await File.ReadAllLinesAsync(path);
            Assert.AreEqual(1, lines.Length);
            StringAssert.Contains(lines[0], "\"eventId\"");
            StringAssert.Contains(lines[0], "\"exam-one\"");
            StringAssert.Contains(lines[0], "\"action\":\"Create\"");
            StringAssert.Contains(lines[0], "\"state\":\"Creating\"");
        }
        finally
        {
            File.Delete(path);
        }
    }
}
