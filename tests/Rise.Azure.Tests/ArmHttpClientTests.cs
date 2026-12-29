using System.Net;
using Azure;
using Azure.Core;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class ArmHttpClientTests
{
    [TestMethod]
    public async Task SendAsync_AddsBearerTokenAndParsesThrottleHeaders()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"ok"}""",
                ("x-ms-request-id", "request-1"),
                ("x-ms-correlation-request-id", "correlation-1"),
                ("x-ms-ratelimit-remaining-subscription-reads", "123"),
                ("x-ms-ratelimit-remaining-subscription-writes", "799"),
                ("x-ms-ratelimit-remaining-subscription-deletes", "77"),
                ("x-ms-ratelimit-remaining-subscription-global-writes", "11999"),
                ("x-ms-ratelimit-remaining-resource",
                    "Microsoft.Compute/PutVMSubscriptionMaximum;1498,Microsoft.Compute/PutVMResource;11")));
        ArmHttpEvidence? evidence = null;
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            evidenceSink: item => evidence = item);

        var response = await client.SendAsync(
            HttpMethod.Get,
            new Uri(
                "https://management.azure.com/subscriptions/sub?api-version=1"));

        Assert.AreEqual(HttpStatusCode.OK, response.StatusCode);
        Assert.AreEqual(123L, response.RemainingArmReadCalls);
        Assert.AreEqual(799L, response.RemainingArmWriteCalls);
        Assert.AreEqual(77L, response.RemainingArmDeleteCalls);
        Assert.AreEqual("11999", response.RemainingGlobalWriteCalls);
        StringAssert.Contains(
            response.RemainingResourceCalls,
            "PutVMResource;11");
        Assert.AreEqual("correlation-1", response.CorrelationRequestId);
        Assert.AreEqual(
            "Bearer fake-access-token",
            handler.Requests.Single().Authorization);
        Assert.AreEqual("correlation-1", evidence?.CorrelationRequestId);
        Assert.AreEqual("request-1", evidence?.RequestId);
        Assert.AreEqual(
            TimeSpan.FromTicks(
                evidence!.CompletedAtUtc.Ticks
                    - evidence.StartedAtUtc.Ticks),
            evidence.Duration);
        Assert.IsFalse(
            evidence?.RequestUri.Contains(
                "fake-access-token",
                StringComparison.Ordinal) ?? false);
    }

    [TestMethod]
    public async Task SendAsync_ParsesRealAzureThrottleHeaders()
    {
        ArmHttpEvidence? evidence = null;
        var handler = new QueueHandler(
            _ => RealFixture.Response(
                "sku-not-available-location.json",
                "sku-not-available-location"));
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            evidenceSink: item => evidence = item);

        var response = await client.SendAsync(
            HttpMethod.Put,
            new Uri("https://management.azure.com/real-vm"),
            "{}");

        Assert.AreEqual(799L, response.RemainingArmWriteCalls);
        Assert.AreEqual("11999", response.RemainingGlobalWriteCalls);
        StringAssert.Contains(
            response.RemainingResourceCalls,
            "PutVMResource;11");
        Assert.AreEqual("11999", evidence?.RemainingGlobalWrites);
        Assert.AreEqual(
            response.CorrelationRequestId,
            evidence?.CorrelationRequestId);
        Assert.IsFalse(
            handler.Requests.Single()
                .Authorization!
                .Contains(
                    "secret",
                    StringComparison.OrdinalIgnoreCase));
    }

    [TestMethod]
    public async Task SendAsync_PreservesAzureErrorAndNumericRetryAfter()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.TooManyRequests,
                RealFixture.Read("quota-exceeded.json"),
                ("Retry-After", "17")));
        using var client = new ArmHttpClient(new FakeCredential(), handler);

        var response = await client.SendAsync(
            HttpMethod.Put,
            new Uri("https://management.azure.com/item"));

        Assert.AreEqual("OperationNotAllowed", response.ReadErrorCode());
        StringAssert.Contains(
            response.ReadErrorMessage(),
            "Total Regional Cores quota");
        Assert.AreEqual(TimeSpan.FromSeconds(17), response.RetryAfter);
        Assert.AreEqual(1, handler.Requests.Count);
    }

    [TestMethod]
    [DataRow("""{"error":{"code":"DeploymentFailed","message":"outer","details":[{"code":"ResourceDeploymentFailure","details":[{"code":"SkuNotAvailable","message":"inner"}]}]}}""", "SkuNotAvailable", "inner")]
    [DataRow("""{"error":{"code":"InvalidParameter","message":"outer","details":[{"code":"Other","message":"inner"}]}}""", "InvalidParameter", "outer")]
    [DataRow("""{"error":{"code":"ResourceOperationFailure","message":"outer","details":[]}}""", "ResourceOperationFailure", "outer")]
    public async Task ReadError_LooksUnderWrapperCodesOnly(string body, string code, string message)
    {
        var handler = new QueueHandler(_ => QueueHandler.Json(HttpStatusCode.Conflict, body));
        using var client = new ArmHttpClient(new FakeCredential(), handler);

        var response = await client.SendAsync(
            HttpMethod.Put,
            new Uri("https://management.azure.com/item"));

        Assert.AreEqual(code, response.ReadErrorCode());
        Assert.AreEqual(message, response.ReadErrorMessage());
    }

    [TestMethod]
    public async Task SendAsync_ParsesHttpDateRetryAfter()
    {
        var now = new DateTimeOffset(
            2026,
            12,
            20,
            0,
            0,
            0,
            TimeSpan.Zero);
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.ServiceUnavailable,
                "{}",
                ("Retry-After", "Sun, 20 Dec 2026 00:00:11 GMT")));
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            timeProvider: new FixedTimeProvider(now));

        var response = await client.SendAsync(
            HttpMethod.Get,
            new Uri("https://management.azure.com/item"));

        Assert.AreEqual(TimeSpan.FromSeconds(11), response.RetryAfter);
    }

    [TestMethod]
    public async Task SendAsync_RetriesOnlyIdempotentRetriableResponseWithRetryAfter()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.ServiceUnavailable,
                "{}",
                ("Retry-After", "3")),
            _ => QueueHandler.Json(HttpStatusCode.OK, "{}"),
            _ => QueueHandler.Json(
                HttpStatusCode.ServiceUnavailable,
                "{}",
                ("Retry-After", "3")));
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            delay: (_, _) => Task.CompletedTask);

        var put = await client.SendAsync(
            HttpMethod.Put,
            new Uri("https://management.azure.com/item"),
            "{}",
            maxAutomaticRetries: 1);
        var post = await client.SendAsync(
            HttpMethod.Post,
            new Uri("https://management.azure.com/action"),
            "{}",
            maxAutomaticRetries: 1);

        Assert.AreEqual(HttpStatusCode.OK, put.StatusCode);
        Assert.AreEqual(2, handler.Requests.Count - 1);
        Assert.AreEqual(HttpStatusCode.ServiceUnavailable, post.StatusCode);
        Assert.AreEqual(3, handler.Requests.Count);
    }

    [TestMethod]
    public async Task GetPagesAsync_FollowsNextLink()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"value":[{"name":"one"}],"nextLink":"https://management.azure.com/page2"}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"value":[{"name":"two"}]}"""));
        using var client = new ArmHttpClient(new FakeCredential(), handler);

        var pages = await client.GetPagesAsync(
            new Uri("https://management.azure.com/page1"));

        Assert.AreEqual(2, pages.Count);
        Assert.AreEqual(
            "https://management.azure.com/page2",
            handler.Requests[1].Uri.AbsoluteUri);
    }

    [TestMethod]
    public async Task WaitForCompletionAsync_PollsUntilSucceeded()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"InProgress"}""",
                ("Retry-After", "1")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Succeeded"}"""));
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            delay: (_, _) => Task.CompletedTask);

        var response = await client.WaitForCompletionAsync(
            new Uri("https://management.azure.com/operation"),
            TimeSpan.FromMinutes(1),
            CancellationToken.None);

        Assert.AreEqual("Succeeded", response.ReadOperationStatus());
        Assert.AreEqual(2, handler.Requests.Count);
    }

    [TestMethod]
    public async Task WaitForCompletionAsync_PrefersAzureAsyncOperationOverLocation()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Updating"}}""",
                ("Azure-AsyncOperation",
                    "https://management.azure.com/operations/azure"),
                ("Location",
                    "https://management.azure.com/operations/location")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Running"}""",
                ("Retry-After", "1")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Succeeded"}"""));
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            delay: (_, _) => Task.CompletedTask);

        var initial = await client.SendAsync(
            HttpMethod.Put,
            new Uri(
                "https://management.azure.com/subscriptions/sub/resource"),
            "{}");
        var completed = await client.WaitForCompletionAsync(
            initial.OperationUri!,
            TimeSpan.FromMinutes(1),
            CancellationToken.None,
            initialRetryAfter: initial.RetryAfter);

        Assert.AreEqual(
            "Succeeded",
            completed.ReadOperationStatus());
        Assert.AreEqual(
            "https://management.azure.com/operations/azure",
            handler.Requests[1].Uri.AbsoluteUri);
        Assert.AreEqual(
            "https://management.azure.com/operations/azure",
            initial.AzureAsyncOperation?.AbsoluteUri);
    }

    [TestMethod]
    public async Task WaitForCompletionAsync_UsesLocationAndHonorsRetryAfter()
    {
        var observedDelay = TimeSpan.Zero;
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Accepted,
                string.Empty,
                ("Location",
                    "https://management.azure.com/operations/location"),
                ("Retry-After", "7")),
            _ => new HttpResponseMessage(
                HttpStatusCode.OK)
            {
                Content = new ByteArrayContent([]),
            });
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            delay: (delay, _) =>
            {
                observedDelay = delay;
                return Task.CompletedTask;
            });

        var initial = await client.SendAsync(
            HttpMethod.Put,
            new Uri(
                "https://management.azure.com/subscriptions/sub/resource"),
            "{}");
        var completed = await client.WaitForCompletionAsync(
            initial.OperationUri!,
            TimeSpan.FromMinutes(1),
            CancellationToken.None,
            initialRetryAfter: initial.RetryAfter);

        Assert.AreEqual(
            "https://management.azure.com/operations/location",
            handler.Requests[1].Uri.AbsoluteUri);
        Assert.AreEqual(
            HttpStatusCode.OK,
            completed.StatusCode);
        Assert.AreEqual(TimeSpan.FromSeconds(7), initial.RetryAfter);
        Assert.AreEqual(TimeSpan.FromSeconds(7), observedDelay);
    }

    [TestMethod]
    public async Task WaitForCompletionAsync_TreatsEmptyOkLocationAsComplete()
    {
        var handler = new QueueHandler(
            _ => new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent([]),
            });
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler);

        var completed = await client.WaitForCompletionAsync(
            new Uri(
                "https://management.azure.com/operations/location"),
            TimeSpan.FromMinutes(1),
            CancellationToken.None);

        Assert.AreEqual(HttpStatusCode.OK, completed.StatusCode);
        Assert.AreEqual(1, handler.Requests.Count);
    }

    [TestMethod]
    public async Task WaitForCompletionAsync_ReadsResourceFallbackAtTimeout()
    {
        var clock = new ManualTimeProvider(
            new DateTimeOffset(
                2026,
                12,
                20,
                0,
                0,
                0,
                TimeSpan.Zero));
        var resourceUri = new Uri(
            "https://management.azure.com/subscriptions/sub/resource");
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"InProgress"}""",
                ("Retry-After", "2")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"Running"}""",
                ("Retry-After", "2")),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"status":"InProgress"}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                """{"properties":{"provisioningState":"Succeeded"}}"""));
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            timeProvider: clock,
            delay: (delay, _) =>
            {
                clock.Advance(delay);
                return Task.CompletedTask;
            });

        var completed = await client.WaitForCompletionAsync(
            new Uri(
                "https://management.azure.com/operations/azure"),
            TimeSpan.FromSeconds(4),
            CancellationToken.None,
            resourceUri: resourceUri);

        Assert.AreEqual(
            "Succeeded",
            completed.ReadOperationStatus());
        Assert.AreEqual(
            resourceUri.AbsoluteUri,
            handler.Requests.Last().Uri.AbsoluteUri);
        Assert.AreEqual(4, handler.Requests.Count);
    }

    [TestMethod]
    public async Task SendAsync_MapsClientTimeoutToUncertainPortResponse()
    {
        var handler = new TimeoutHandler();
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            TimeSpan.FromMilliseconds(20));

        var response = await client.SendAsync(
            HttpMethod.Put,
            new Uri("https://management.azure.com/item"),
            "{}");

        Assert.AreEqual(
            HttpStatusCode.RequestTimeout,
            response.StatusCode);
        Assert.AreEqual("RequestTimeout", response.ReadErrorCode());
    }

    [TestMethod]
    public async Task SendAsync_RefreshesCredentialAndRetriesOnceOnExpiredToken()
    {
        var firstCredential = new CountingCredential("old-token");
        var refreshedCredential = new CountingCredential("new-token");
        var refreshes = 0;
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Unauthorized,
                """{"error":{"code":"ExpiredAuthenticationToken","message":"expired"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                "{}"));
        using var client = new ArmHttpClient(
            firstCredential,
            handler,
            refreshCredentialFactory: () =>
            {
                refreshes++;
                return refreshedCredential;
            });

        var response = await client.SendAsync(
            HttpMethod.Get,
            new Uri(
                "https://management.azure.com/subscriptions/sub"));

        Assert.AreEqual(HttpStatusCode.OK, response.StatusCode);
        Assert.AreEqual(2, handler.Requests.Count);
        Assert.AreEqual(1, refreshes);
        Assert.AreEqual(
            "Bearer old-token",
            handler.Requests[0].Authorization);
        Assert.AreEqual(
            "Bearer new-token",
            handler.Requests[1].Authorization);
        Assert.AreEqual(
            refreshedCredential.ExpiresOn,
            client.KnownTokenExpiresOn);
    }

    [TestMethod]
    public async Task SendAsync_StopsAfterOneRefreshedAuthenticationFailure()
    {
        var refreshes = 0;
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Unauthorized,
                """{"error":{"code":"ExpiredAuthenticationToken","message":"old"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.Unauthorized,
                """{"error":{"code":"InvalidAuthenticationToken","message":"new invalid"}}"""));
        using var client = new ArmHttpClient(
            new CountingCredential("old"),
            handler,
            refreshCredentialFactory: () =>
            {
                refreshes++;
                return new CountingCredential("new");
            });

        var exception =
            await Assert.ThrowsAsync<ArmAuthenticationException>(
                () => client.SendAsync(
                    HttpMethod.Get,
                    new Uri(
                        "https://management.azure.com/subscriptions/sub")));

        Assert.AreEqual(
            "InvalidAuthenticationToken",
            exception.Code);
        Assert.IsTrue(exception.CanRefresh);
        Assert.AreEqual(1, refreshes);
        Assert.AreEqual(2, handler.Requests.Count);
    }

    [TestMethod]
    public async Task SendAsync_RefreshesOnInvalidAuthenticationTokenTenant()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Unauthorized,
                """{"error":{"code":"InvalidAuthenticationTokenTenant","message":"wrong tenant"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.OK,
                "{}"));
        var refreshes = 0;
        using var client = new ArmHttpClient(
            new CountingCredential("wrong-tenant"),
            handler,
            refreshCredentialFactory: () =>
            {
                refreshes++;
                return new CountingCredential("right-tenant");
            });

        var response = await client.SendAsync(
            HttpMethod.Get,
            new Uri(
                "https://management.azure.com/subscriptions/sub"));

        Assert.AreEqual(HttpStatusCode.OK, response.StatusCode);
        Assert.AreEqual(1, refreshes);
        Assert.AreEqual(2, handler.Requests.Count);
    }

    [TestMethod]
    public async Task SendAsync_StaticCredentialAuthenticationFailureCannotRefresh()
    {
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Unauthorized,
                """{"error":{"code":"ExpiredAuthenticationToken","message":"expired"}}"""));
        using var client = new ArmHttpClient(
            new CountingCredential("static"),
            handler);

        var exception =
            await Assert.ThrowsAsync<ArmAuthenticationException>(
                () => client.SendAsync(
                    HttpMethod.Get,
                    new Uri(
                        "https://management.azure.com/subscriptions/sub")));

        Assert.AreEqual(
            "ExpiredAuthenticationToken",
            exception.Code);
        Assert.IsFalse(exception.CanRefresh);
        Assert.AreEqual(1, handler.Requests.Count);
    }

    [TestMethod]
    public async Task SendAsync_EnforcesArmHostAndSubscriptionForBearerRequests()
    {
        var handler = new QueueHandler();
        var subscriptionId =
            "00000000-0000-0000-0000-000000000001";
        using var client = new ArmHttpClient(
            new FakeCredential(),
            handler,
            allowedSubscriptionId: subscriptionId);

        await Assert.ThrowsAsync<InvalidOperationException>(
            () => client.SendAsync(
                HttpMethod.Get,
                new Uri("https://example.invalid/item")));
        await Assert.ThrowsAsync<InvalidOperationException>(
            () => client.SendAsync(
                HttpMethod.Get,
                new Uri(
                    "https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000002/item")));
        Assert.AreEqual(0, handler.Requests.Count);
    }

    private sealed class FixedTimeProvider(DateTimeOffset utc) : TimeProvider
    {
        public override DateTimeOffset GetUtcNow() => utc;
    }

    private sealed class ManualTimeProvider(
        DateTimeOffset utc) : TimeProvider
    {
        private DateTimeOffset current = utc;

        public override DateTimeOffset GetUtcNow() => current;

        public void Advance(TimeSpan duration)
        {
            if (duration < TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(duration));
            }

            current += duration;
        }
    }

    private sealed class TimeoutHandler : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            await Task.Delay(
                Timeout.InfiniteTimeSpan,
                cancellationToken);
            throw new InvalidOperationException(
                "The cancellation must end the fake call.");
        }
    }

    private sealed class CountingCredential(
        string token) : TokenCredential
    {
        public DateTimeOffset ExpiresOn { get; } =
            DateTimeOffset.UtcNow.AddMinutes(10);

        public override AccessToken GetToken(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            new(token, ExpiresOn);

        public override ValueTask<AccessToken> GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            ValueTask.FromResult(
                GetToken(
                    requestContext,
                    cancellationToken));
    }
}
