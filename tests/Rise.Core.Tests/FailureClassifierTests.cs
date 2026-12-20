using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class FailureClassifierTests
{
    [TestMethod]
    [DataRow(
        "AllocationFailed",
        FailureReason.AllocationFailed,
        FailureKind.PermanentPool)]
    [DataRow(
        "ZonalAllocationFailed",
        FailureReason.ZonalAllocationFailed,
        FailureKind.PermanentZone)]
    [DataRow(
        "OverconstrainedAllocationRequest",
        FailureReason.AllocationFailed,
        FailureKind.PermanentVmSize)]
    [DataRow(
        "SkuNotAvailable",
        FailureReason.SkuNotAvailable,
        FailureKind.PermanentVmSize)]
    [DataRow(
        "VmSkuNotAvailableInRegion",
        FailureReason.SkuNotAvailable,
        FailureKind.PermanentVmSize)]
    [DataRow(
        "AvailabilityZoneNotAvailable",
        FailureReason.SkuNotAvailable,
        FailureKind.PermanentZone)]
    [DataRow(
        "QuotaExceeded",
        FailureReason.QuotaExceeded,
        FailureKind.PermanentPool)]
    [DataRow(
        "RequestDisallowedByPolicy",
        FailureReason.PolicyDenied,
        FailureKind.PermanentPool)]
    public void Classify_KnownAzureCodes(
        string code,
        FailureReason reason,
        FailureKind kind)
    {
        var result = FailureClassifier.Classify(code);

        Assert.AreEqual(reason, result.Reason);
        Assert.AreEqual(kind, result.Kind);
    }

    [TestMethod]
    public void Classify_429RetainsRetryAfter()
    {
        var delay = TimeSpan.FromSeconds(37);
        var result = FailureClassifier.Classify(
            "SubscriptionRequestsThrottled",
            429,
            retryAfter: delay);

        Assert.AreEqual(FailureKind.Transient, result.Kind);
        Assert.AreEqual(delay, result.RetryAfter);
        Assert.IsNull(result.Reason);
    }

    [TestMethod]
    public void Classify_5xxIsTransient()
    {
        Assert.AreEqual(
            FailureKind.Transient,
            FailureClassifier.Classify(
                "InternalServerError",
                503).Kind);
    }

    [TestMethod]
    [DataRow("OperationTimeout", 500, "")]
    [DataRow("RequestTimeout", 408, "")]
    [DataRow(null, 504, "Gateway timed out")]
    public void Classify_TimeoutVariants(
        string? code,
        int status,
        string message)
    {
        var result = FailureClassifier.Classify(code, status, message);

        Assert.AreEqual(FailureReason.OperationTimeout, result.Reason);
        Assert.AreEqual(FailureKind.Transient, result.Kind);
    }

    [TestMethod]
    public void Classify_InvalidTemplateSkuMessage()
    {
        var result = FailureClassifier.Classify(
            "InvalidTemplateDeployment",
            message:
                "The requested size is currently not available in location and zones.");

        Assert.AreEqual(FailureReason.SkuNotAvailable, result.Reason);
        Assert.AreEqual(FailureKind.PermanentVmSize, result.Kind);
    }

    [TestMethod]
    public void Classify_QuotaMessageUnderOperationNotAllowed()
    {
        var result = FailureClassifier.Classify(
            "OperationNotAllowed",
            message:
                "Operation exceeds approved Total Regional Cores quota.");

        Assert.AreEqual(FailureReason.QuotaExceeded, result.Reason);
    }

    [TestMethod]
    public void Classify_UnknownIsSafe()
    {
        var result = FailureClassifier.Classify(
            "BrandNewFutureCode",
            418,
            "No recognized detail");

        Assert.AreEqual(FailureKind.Unknown, result.Kind);
        Assert.AreEqual(FailureReason.UnknownFailure, result.Reason);
        StringAssert.Contains(
            result.RuleOrParameter,
            "do not retry blindly");
    }
}
