using System.Net;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureAvdGatewayTests
{
    private const string SubscriptionId = "00000000-0000-0000-0000-000000000001";

    private const string HostPoolId =
        $"/subscriptions/{SubscriptionId}/resourceGroups/rg-exam-avd/providers/Microsoft.DesktopVirtualization/hostPools/hp-exam-one";

    private static readonly DateTimeOffset Now =
        new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);

    [TestMethod]
    public async Task ObserveAsync_ReadsEveryPageOfTheExamHostPool()
    {
        var seats = Seats(1, 2);
        var handler = new QueueHandler(
            _ => Page("https://management.azure.com/next-page", Host(seats[1], VmId(seats[1]))),
            _ => Page(null, Host(seats[0], VmId(seats[0]))));

        var result = await ObserveAsync(handler, seats);

        Assert.IsTrue(result.Succeeded);
        CollectionAssert.AreEqual(
            seats.Select(seat => seat.Resources.VmName).ToArray(),
            result.Value!.Select(observation => observation.VmName).ToArray());
        Assert.AreEqual(
            $"https://management.azure.com{HostPoolId}/sessionHosts?api-version=2026-04-16",
            handler.Requests[0].Uri.AbsoluteUri);
        Assert.AreEqual(2, result.CallCosts.Count);
    }

    [TestMethod]
    public async Task ObserveAsync_JudgesAHostByItsVmIdAndByItsNameOnlyWithoutOne()
    {
        var seats = Seats(1, 2, 3, 4);
        // The third host has the right computer name but another VM: not ours.
        var handler = new QueueHandler(
            _ => Page(
                null,
                Host(seats[0], VmId(seats[0]).ToUpperInvariant()),
                Host(seats[1], resourceId: null),
                Host(seats[2], VmId(seats[2]) + "-old")));

        var result = await ObserveAsync(handler, seats);

        CollectionAssert.AreEqual(
            new[] { seats[0].Resources.VmName, seats[1].Resources.VmName },
            result.Value!.Select(observation => observation.VmName).ToArray());
        Assert.AreEqual(
            $"{HostPoolId}/sessionHosts/{seats[0].Resources.ComputerName}.contoso.test",
            result.Value![0].SessionHostObjectId);
        Assert.AreEqual(Now, result.Value![0].LastHeartbeatUtc);
    }

    // RISE follows the status that AVD reports and judges the heartbeat age only when asked to.
    [TestMethod]
    [DataRow("Available", false, 0, false, true, true, null)]
    [DataRow("Available", false, 60, false, true, true, null)]
    [DataRow("Available", false, 10, false, true, true, 10)]
    [DataRow("Available", false, 11, false, false, false, 10)]
    [DataRow("Available", true, 0, false, false, true, null)]
    [DataRow("NeedsAssistance", true, 0, false, false, true, null)]
    [DataRow("NeedsAssistance", true, 0, true, true, true, null)]
    [DataRow("Unavailable", false, 0, true, false, false, null)]
    public async Task ObserveAsync_CallsAHostReadyOnlyWhenHealthyAndAlive(
        string status,
        bool failedCheck,
        int heartbeatAgeMinutes,
        bool acceptNeedsAssistance,
        bool expectedReady,
        bool expectedUsable,
        int? maximumHeartbeatAgeMinutes)
    {
        var seat = Seats(1)[0];
        var handler = new QueueHandler(
            _ => Page(
                null,
                Host(
                    seat,
                    VmId(seat),
                    status,
                    failedCheck,
                    heartbeat: Now.AddMinutes(-heartbeatAgeMinutes))));

        var result = await ObserveAsync(
            handler,
            [seat],
            new AzureAvdReadinessOptions
            {
                AcceptNeedsAssistance = acceptNeedsAssistance,
                MaximumHeartbeatAge = maximumHeartbeatAgeMinutes is { } limit
                    ? TimeSpan.FromMinutes(limit)
                    : null,
            });

        var host = result.Value!.Single();
        Assert.AreEqual((expectedReady, expectedUsable), (host.SessionHostReady, host.SessionHostUsable));
        Assert.AreEqual(
            (status, failedCheck ? "UrlsAccessibleCheck" : null),
            (host.Status, host.FailedHealthChecks));
    }

    [TestMethod]
    [DataRow(true, true, false)]
    [DataRow(false, true, true)]
    [DataRow(null, false, null)]
    public async Task ObserveAsync_ReportsDrainOnlyWhenAvdStatesIt(
        bool? allowNewSession,
        bool confirmed,
        bool? drainMode)
    {
        var seat = Seats(1)[0];
        var handler = new QueueHandler(
            _ => Page(null, Host(seat, VmId(seat), allowNewSession: allowNewSession)));

        var observation = (await ObserveAsync(handler, [seat])).Value!.Single();

        Assert.AreEqual(confirmed, observation.DrainConfirmed);
        Assert.AreEqual(drainMode, observation.DrainModeEnabled);
    }

    [TestMethod]
    [DataRow(3)]
    [DataRow(null)]
    public async Task ObserveAsync_ReadsTheUserSessionsOnAHost(int? sessions)
    {
        var seat = Seats(1)[0];
        var handler = new QueueHandler(
            _ => Page(null, Host(seat, VmId(seat), sessions: sessions)));

        var observation = (await ObserveAsync(handler, [seat])).Value!.Single();

        Assert.AreEqual(sessions, observation.Sessions);
    }

    [TestMethod]
    public async Task ObserveAsync_FailsWhenAnyPageFails()
    {
        var seats = Seats(1);
        var handler = new QueueHandler(
            _ => Page("https://management.azure.com/next-page", Host(seats[0], VmId(seats[0]))),
            _ => QueueHandler.Json(
                HttpStatusCode.Forbidden,
                """{"error":{"code":"AuthorizationFailed","message":"no"}}"""));

        var result = await ObserveAsync(handler, seats);

        Assert.IsFalse(result.Succeeded);
        Assert.IsNull(result.Value);
        Assert.AreEqual("AuthorizationFailed", result.AzureErrorCode);
        Assert.AreEqual(403, result.HttpStatus);
        Assert.AreEqual(2, result.CallCosts.Count);
    }

    private static Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        QueueHandler handler,
        IReadOnlyCollection<Seat> seats,
        AzureAvdReadinessOptions? options = null) =>
        new AzureAvdGateway(
            new ArmHttpClient(new FakeCredential(), handler),
            new Dictionary<string, string> { ["exam-one"] = HostPoolId },
            [
                new AzureDeploymentScope(
                    SubscriptionId,
                    "westeurope",
                    "rg-exam",
                    $"/subscriptions/{SubscriptionId}/resourceGroups/rg-exam/providers/Microsoft.Network/virtualNetworks/vnet/subnets/subnet",
                    "exam-one",
                    "2026-12-31",
                    "rise-test"),
            ],
            options,
            new FixedTimeProvider(Now))
        .ObserveAsync(new AvdObservationRequest("exam-one", seats), CancellationToken.None);

    private static Seat[] Seats(params int[] numbers) =>
        numbers
            .Select(number => Seat.Planned(
                "exam-one",
                number,
                SeatRole.Exam,
                new PoolKey(SubscriptionId, "westeurope", "1", "Standard_D4s_v5")))
            .ToArray();

    private static string VmId(Seat seat) =>
        $"/subscriptions/{SubscriptionId}/resourceGroups/rg-exam/providers/Microsoft.Compute/virtualMachines/{seat.Resources.VmName}";

    private static JsonObject Host(
        Seat seat,
        string? resourceId,
        string status = "Available",
        bool failedCheck = false,
        bool? allowNewSession = true,
        DateTimeOffset? heartbeat = null,
        int? sessions = null)
    {
        var properties = new JsonObject
        {
            ["status"] = status,
            ["lastHeartBeat"] = (heartbeat ?? Now).ToString("O"),
            ["sessionHostHealthCheckResults"] = new JsonArray(
                new JsonObject { ["healthCheckResult"] = "HealthCheckSucceeded" },
                new JsonObject
                {
                    ["healthCheckName"] = "UrlsAccessibleCheck",
                    ["healthCheckResult"] = failedCheck ? "HealthCheckFailed" : "HealthCheckSucceeded",
                }),
        };
        if (resourceId is not null)
        {
            properties["resourceId"] = resourceId;
        }

        if (allowNewSession is { } allowed)
        {
            properties["allowNewSession"] = allowed;
        }

        if (sessions is { } count)
        {
            properties["sessions"] = count;
        }

        var computerName = $"{seat.Resources.ComputerName}.contoso.test";
        return new JsonObject
        {
            ["id"] = $"{HostPoolId}/sessionHosts/{computerName}",
            ["name"] = $"hp-exam-one/{computerName}",
            ["properties"] = properties,
        };
    }

    private static HttpResponseMessage Page(string? nextLink, params JsonObject[] hosts)
    {
        var body = new JsonObject { ["value"] = new JsonArray(hosts) };
        if (nextLink is not null)
        {
            body["nextLink"] = nextLink;
        }

        return QueueHandler.Json(HttpStatusCode.OK, body.ToJsonString());
    }

    private sealed class FixedTimeProvider(DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }
}
