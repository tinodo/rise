using System.Text.Json;
using Rise.Core.Ports;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class AzureResponseFixtureTests
{
    [TestMethod]
    public void QuotaFixture_OperationNotAllowedWithQuotaText()
    {
        var response = Response("quota-exceeded");
        var classification = FailureClassifier.Classify(
            response.Code,
            response.StatusCode,
            response.Message);

        Assert.AreEqual(
            FailureReason.QuotaExceeded,
            classification.Reason);
        Assert.AreEqual(
            FailureScope.Region,
            classification.Scope);
        Assert.IsFalse(classification.AllowsZoneFallback);
        Assert.IsTrue(classification.BlocksLaterBatches);
    }

    [TestMethod]
    public void OperationNotAllowed_WithoutQuotaTextStaysUnknown()
    {
        var classification = FailureClassifier.Classify(
            "OperationNotAllowed",
            409,
            "The requested operation is not allowed on this resource.");

        Assert.AreEqual(FailureKind.Unknown, classification.Kind);
        Assert.AreEqual(
            FailureReason.UnknownFailure,
            classification.Reason);
    }

    [TestMethod]
    public void SkuFixture_LocationMessageHasRegionalScope()
    {
        var response = Response("sku-not-available-location");
        var classification = FailureClassifier.Classify(
            response.Code,
            response.StatusCode,
            response.Message);

        Assert.AreEqual(
            FailureReason.SkuNotAvailable,
            classification.Reason);
        Assert.AreEqual(
            FailureScope.Region,
            classification.Scope);
        Assert.IsFalse(classification.AllowsZoneFallback);
    }

    [TestMethod]
    public void SkuNotAvailable_CodeAloneKeepsZoneFallback()
    {
        var classification = FailureClassifier.Classify(
            "SkuNotAvailable",
            409,
            "The requested VM size is not available.");

        Assert.AreEqual(
            FailureReason.SkuNotAvailable,
            classification.Reason);
        Assert.IsTrue(classification.AllowsZoneFallback);
    }

    [TestMethod]
    public void PolicyFixture_IsPermanentAndNeverTransient()
    {
        var response = Response("request-disallowed-by-policy");
        var classification = FailureClassifier.Classify(
            response.Code,
            response.StatusCode,
            response.Message
                + " Please try again after policy changes.");

        Assert.AreEqual(
            FailureReason.PolicyDenied,
            classification.Reason);
        Assert.AreEqual(
            FailureKind.PermanentPool,
            classification.Kind);
        Assert.IsFalse(classification.IsSameAttemptRetryAllowed);
    }

    [TestMethod]
    public void KnownAllocationCode_WinsOverQuotaMessage()
    {
        var classification = FailureClassifier.Classify(
            "AllocationFailed",
            409,
            "quota exceeded for an isolated message while the code is allocation");

        Assert.AreEqual(
            FailureReason.AllocationFailed,
            classification.Reason);
        Assert.AreEqual(
            FailureKind.PermanentPool,
            classification.Kind);
    }

    [TestMethod]
    public void NumericSeatReason_IsRejected()
    {
        var classification = FailureClassifier.Classify(
            "999",
            418);

        Assert.AreEqual(
            FailureKind.Unknown,
            classification.Kind);
        Assert.AreEqual(
            FailureReason.UnknownFailure,
            classification.Reason);
    }

    [TestMethod]
    public void QuotaHeaders_AreConservativelyApplied()
    {
        var response = Response("quota-exceeded");
        var headers = Headers("quota-exceeded");
        var call = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);
        var now = new DateTimeOffset(
            2035,
            1,
            1,
            0,
            0,
            0,
            TimeSpan.Zero);
        var seeded = new GovernorSnapshot(
        [
            new GovernorBucketState(
                call.Bucket,
                152,
                now),
        ]);
        var port = new PortCallResult<bool>(
            false,
            false,
            response.Code,
            httpStatus: response.StatusCode,
            azureErrorMessage: response.Message,
            remainingArmWriteCalls: headers.RemainingSubscriptionWrites,
            remainingArmGlobalWriteCalls:
                headers.RemainingSubscriptionGlobalWrites);
        var corrected = Governor.CorrectRemaining(
            seeded,
            call,
            now,
            port.RemainingArmWriteCalls!.Value);

        Assert.AreEqual(799, port.RemainingArmWriteCalls);
        Assert.AreEqual(
            11_999,
            port.RemainingArmGlobalWriteCalls);
        Assert.AreEqual(
            152,
            corrected.Find(call.Bucket)?.AvailableTokens);
    }

    [TestMethod]
    public void SkuHeaders_PreserveComputeRemainingResourcePolicies()
    {
        var response = Response("sku-not-available-location");
        var headers = Headers("sku-not-available-location");
        var remaining = ParseRemainingResource(
            headers.ComputeRemainingResource!);
        var port = new PortCallResult<bool>(
            false,
            false,
            response.Code,
            httpStatus: response.StatusCode,
            azureErrorMessage: response.Message,
            remainingArmWriteCalls:
                headers.RemainingSubscriptionWrites,
            remainingResourceCalls: remaining);

        CollectionAssert.AreEqual(
            new[]
            {
                ("Microsoft.Compute/PutVMResource", 11L),
                ("Microsoft.Compute/PutVMSubscriptionMaximum", 1498L),
            },
            port.RemainingResourceCalls
                .Select(call => (call.Policy, call.Count))
                .ToArray());
    }

    private static FixtureResponse Response(string name)
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "Fixtures",
            "Azure",
            $"{name}.json");
        using var document = JsonDocument.Parse(
            File.ReadAllText(path));
        var error = document.RootElement.GetProperty("error");
        var status = Headers(name).StatusCode;
        return new FixtureResponse(
            status,
            error.GetProperty("code").GetString()!,
            error.GetProperty("message").GetString()!);
    }

    private static FixtureHeaders Headers(string name)
    {
        var path = Path.Combine(
            AppContext.BaseDirectory,
            "Fixtures",
            "Azure",
            $"headers-{name}.json");
        using var document = JsonDocument.Parse(
            File.ReadAllText(path));
        var root = document.RootElement;
        var headers = root.GetProperty("headers");
        var remaining = 0L;
        if (headers.TryGetProperty(
            "x-ms-ratelimit-remaining-subscription-writes",
            out var writes))
        {
            remaining = long.Parse(
                writes.GetString()!,
                System.Globalization.CultureInfo.InvariantCulture);
        }

        var computeRemaining =
            headers.TryGetProperty(
                "x-ms-ratelimit-remaining-resource",
                out var resource)
                ? resource.GetString()
                : null;
        var globalRemaining = 0L;
        if (headers.TryGetProperty(
            "x-ms-ratelimit-remaining-subscription-global-writes",
            out var globalWrites))
        {
            globalRemaining = long.Parse(
                globalWrites.GetString()!,
                System.Globalization.CultureInfo.InvariantCulture);
        }

        return new FixtureHeaders(
            root.GetProperty("statusCode").GetInt32(),
            remaining,
            computeRemaining,
            globalRemaining);
    }

    private static IReadOnlyList<RemainingResourceCall>
        ParseRemainingResource(string raw)
    {
        return raw.Split(',', StringSplitOptions.RemoveEmptyEntries)
            .Select(value =>
            {
                var parts = value.Split(
                    ';',
                    2,
                    StringSplitOptions.TrimEntries);
                return new RemainingResourceCall(
                    parts[0],
                    long.Parse(
                        parts[1],
                        System.Globalization.CultureInfo.InvariantCulture));
            })
            .OrderBy(call => call.Policy, StringComparer.Ordinal)
            .ToArray();
    }

    private sealed record FixtureResponse(
        int StatusCode,
        string Code,
        string Message);

    private sealed record FixtureHeaders(
        int StatusCode,
        long RemainingSubscriptionWrites,
        string? ComputeRemainingResource,
        long RemainingSubscriptionGlobalWrites);
}
