using System.Net;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureAvdCommandGatewayTests
{
    private const string SubscriptionId = "00000000-0000-0000-0000-000000000001";

    private const string HostPoolId =
        $"/subscriptions/{SubscriptionId}/resourceGroups/rg-exam-avd/providers/Microsoft.DesktopVirtualization/hostPools/hp-exam-one";

    private const string SessionHostId = $"{HostPoolId}/sessionHosts/exam-vm-01.contoso.test";

    private const string SessionHostUri =
        $"https://management.azure.com{SessionHostId}?api-version=2026-04-16";

    private const string Secret = "secret-registration-token";

    private static readonly DateTimeOffset Now =
        new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);

    [TestMethod]
    public async Task SetDrainAsync_WritesTheValueAndReadsItBack()
    {
        var handler = new QueueHandler(
            _ => Ok(new JsonObject()),
            _ => Ok(SessionHost(allowNewSession: false)));

        var result = await Gateway(handler).SetDrainAsync(
            new AvdDrainRequest("exam-one", SessionHostId, true),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.IsTrue(result.Value!.DrainModeEnabled);
        Assert.AreEqual(HttpMethod.Patch, handler.Requests[0].Method);
        Assert.AreEqual(SessionHostUri, handler.Requests[0].Uri.AbsoluteUri);
        Assert.AreEqual("{\"properties\":{\"allowNewSession\":false}}", handler.Requests[0].Body);
        Assert.AreEqual(HttpMethod.Get, handler.Requests[1].Method);
        CollectionAssert.AreEquivalent(
            new[] { GovernorCallKind.ArmWrite, GovernorCallKind.ArmRead },
            result.CallCosts.Select(cost => cost.Kind).ToArray());
    }

    [TestMethod]
    public async Task SetDrainAsync_FailsWhenTheReadBackDiffers()
    {
        var handler = new QueueHandler(
            _ => Ok(new JsonObject()),
            _ => Ok(SessionHost(allowNewSession: true)));

        var result = await Gateway(handler).SetDrainAsync(
            new AvdDrainRequest("exam-one", SessionHostId, true),
            CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual("DrainNotConfirmed", result.AzureErrorCode);
    }

    [TestMethod]
    [DataRow(false, HttpStatusCode.OK)]
    [DataRow(true, HttpStatusCode.NoContent)]
    [DataRow(false, HttpStatusCode.NotFound)]
    public async Task RemoveSessionHostAsync_SucceedsOnlyAfterA404OnTheSameId(
        bool force,
        HttpStatusCode deleteStatus)
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(deleteStatus, string.Empty),
            _ => Error(HttpStatusCode.NotFound, "NotFound"));

        var result = await Gateway(handler).RemoveSessionHostAsync(
            new AvdSessionHostRemovalRequest("exam-one", SessionHostId, force),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(HttpMethod.Delete, handler.Requests[0].Method);
        Assert.AreEqual(
            force ? $"{SessionHostUri}&force=true" : SessionHostUri,
            handler.Requests[0].Uri.AbsoluteUri);
        Assert.AreEqual(SessionHostUri, handler.Requests[1].Uri.AbsoluteUri);
    }

    [TestMethod]
    public async Task RemoveSessionHostAsync_FailsWhenTheHostIsStillThereOrTheDeleteIsRefused()
    {
        var stillThere = new QueueHandler(
            _ => Ok(new JsonObject()),
            _ => Ok(SessionHost(allowNewSession: false)));
        var refused = new QueueHandler(
            _ => Error(HttpStatusCode.Conflict, "SessionHostHasSessions"));

        var present = await Gateway(stillThere).RemoveSessionHostAsync(
            new AvdSessionHostRemovalRequest("exam-one", SessionHostId),
            CancellationToken.None);
        var conflict = await Gateway(refused).RemoveSessionHostAsync(
            new AvdSessionHostRemovalRequest("exam-one", SessionHostId),
            CancellationToken.None);

        Assert.IsFalse(present.Succeeded);
        Assert.AreEqual("SessionHostStillPresent", present.AzureErrorCode);
        Assert.IsFalse(conflict.Succeeded);
        Assert.AreEqual("SessionHostHasSessions", conflict.AzureErrorCode);
        Assert.AreEqual(409, conflict.HttpStatus);
        Assert.HasCount(1, refused.Requests);
    }

    [TestMethod]
    [DataRow($"{HostPoolId}-other/sessionHosts/exam-vm-01")]
    [DataRow($"{HostPoolId}/sessionHosts/..")]
    [DataRow(HostPoolId)]
    public async Task RemoveSessionHostAsync_RefusesAnIdOutsideTheExamHostPool(string id)
    {
        var handler = new QueueHandler();

        await Assert.ThrowsExactlyAsync<ArgumentException>(() =>
            Gateway(handler).RemoveSessionHostAsync(
                new AvdSessionHostRemovalRequest("exam-one", id),
                CancellationToken.None));

        Assert.IsEmpty(handler.Requests);
    }

    [TestMethod]
    [DataRow(10, 65)]
    [DataRow(600, 600)]
    public async Task IssueRegistrationTokenAsync_AsksForTheValidityWithAnAzureMinimum(
        int requestedMinutes,
        int expectedMinutes)
    {
        var expiry = Now.AddMinutes(expectedMinutes);
        var handler = new QueueHandler(
            _ => Ok(new JsonObject()),
            _ => Ok(new JsonObject { ["token"] = Secret, ["expirationTime"] = expiry.ToString("O") }));

        var result = await Gateway(handler).IssueRegistrationTokenAsync(
            new AvdRegistrationTokenRequest("exam-one", TimeSpan.FromMinutes(requestedMinutes)),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(Secret, result.Value!.Value);
        Assert.AreEqual(expiry, result.Value.ExpiresAtUtc);
        var body = JsonNode.Parse(handler.Requests[0].Body!)!["properties"]!["registrationInfo"]!;
        Assert.AreEqual($"{expiry:yyyy-MM-ddTHH:mm:ss.fff}Z", (string?)body["expirationTime"]);
        Assert.AreEqual("Update", (string?)body["registrationTokenOperation"]);
        Assert.AreEqual(HttpMethod.Post, handler.Requests[1].Method);
        Assert.EndsWith(
            "/hostPools/hp-exam-one/retrieveRegistrationToken?api-version=2026-04-16",
            handler.Requests[1].Uri.AbsoluteUri);
        Assert.DoesNotContain(Secret, result.Value.ToString());
        Assert.DoesNotContain(Secret, JsonSerializer.Serialize(result));
    }

    [TestMethod]
    public async Task IssueRegistrationTokenAsync_UsesTheTokenOfTheUpdateWhenRetrieveHasNone()
    {
        var handler = new QueueHandler(
            _ => Ok(new JsonObject
            {
                ["properties"] = new JsonObject
                {
                    ["registrationInfo"] = new JsonObject { ["token"] = Secret },
                },
            }),
            _ => Ok(new JsonObject()));
        var missing = new QueueHandler(
            _ => Ok(new JsonObject()),
            _ => Ok(new JsonObject()));
        var request = new AvdRegistrationTokenRequest("exam-one", TimeSpan.FromHours(3));

        var result = await Gateway(handler).IssueRegistrationTokenAsync(request, CancellationToken.None);
        var none = await Gateway(missing).IssueRegistrationTokenAsync(request, CancellationToken.None);

        Assert.AreEqual(Secret, result.Value!.Value);
        Assert.AreEqual(Now.AddHours(3), result.Value.ExpiresAtUtc);
        Assert.IsFalse(none.Succeeded);
        Assert.AreEqual("RegistrationTokenMissing", none.AzureErrorCode);
    }

    [TestMethod]
    public async Task IssueRegistrationTokenAsync_RefusesMoreThanTwentySevenDays()
    {
        var handler = new QueueHandler();

        await Assert.ThrowsExactlyAsync<ArgumentOutOfRangeException>(() =>
            Gateway(handler).IssueRegistrationTokenAsync(
                new AvdRegistrationTokenRequest("exam-one", TimeSpan.FromDays(28)),
                CancellationToken.None));

        Assert.IsEmpty(handler.Requests);
    }

    [TestMethod]
    public async Task RevokeRegistrationTokenAsync_DeletesTheTokenOfTheExamHostPool()
    {
        var handler = new QueueHandler(_ => Ok(new JsonObject()));

        var result = await Gateway(handler).RevokeRegistrationTokenAsync("exam-one", CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(HttpMethod.Patch, handler.Requests[0].Method);
        Assert.AreEqual(
            $"https://management.azure.com{HostPoolId}?api-version=2026-04-16",
            handler.Requests[0].Uri.AbsoluteUri);
        Assert.AreEqual(
            "{\"properties\":{\"registrationInfo\":{\"registrationTokenOperation\":\"Delete\"}}}",
            handler.Requests[0].Body);
    }

    private static AzureAvdCommandGateway Gateway(QueueHandler handler) =>
        new(
            new ArmHttpClient(new FakeCredential(), handler),
            new Dictionary<string, string> { ["exam-one"] = HostPoolId },
            new FixedTimeProvider(Now));

    private static JsonObject SessionHost(bool allowNewSession) =>
        new()
        {
            ["id"] = SessionHostId,
            ["properties"] = new JsonObject { ["allowNewSession"] = allowNewSession },
        };

    private static HttpResponseMessage Ok(JsonObject body) =>
        QueueHandler.Json(HttpStatusCode.OK, body.ToJsonString());

    private static HttpResponseMessage Error(HttpStatusCode status, string code) =>
        QueueHandler.Json(
            status,
            new JsonObject { ["error"] = new JsonObject { ["code"] = code } }.ToJsonString());

    private sealed class FixedTimeProvider(DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }
}
