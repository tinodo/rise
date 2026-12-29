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
    [DataRow(
        "EnforcementNotProven",
        FailureReason.EnforcementNotProven,
        FailureKind.PermanentSeat)]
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
    [DataRow(HostStep.FirstStart, "entra-join-timeout", FailureReason.JoinFailed, LifecycleFailureClass.Wave)]
    [DataRow(HostStep.FirstStart, "self-check-failed", FailureReason.FirstStartFailed, LifecycleFailureClass.Host)]
    [DataRow(HostStep.Restart, "no-new-boot", FailureReason.RestartFailed, LifecycleFailureClass.Host)]
    [DataRow(HostStep.Enforcement, "applocker-not-enforcing", FailureReason.EnforcementNotProven, LifecycleFailureClass.Host)]
    [DataRow(HostStep.Register, "cmdline-auditing-enabled", FailureReason.AgentNotRegistered, LifecycleFailureClass.Wave)]
    [DataRow(HostStep.Probe, "a-code-nobody-knows", FailureReason.ProbeFailed, LifecycleFailureClass.Host)]
    public void ClassifyHostStep_GivesReasonAndClass(
        HostStep step,
        string code,
        FailureReason reason,
        LifecycleFailureClass lifecycleClass)
    {
        var result = FailureClassifier.ClassifyHostStep(step, code);

        Assert.AreEqual(reason, result.Reason);
        Assert.AreEqual(lifecycleClass, result.LifecycleClass);
        Assert.AreEqual(code, result.Signal!.Code);
    }

    [TestMethod]
    public void ClassifyHostStep_EveryStepReplacesTheHostAndLeavesCapacityAlone()
    {
        foreach (var step in Enum.GetValues<HostStep>())
        {
            var result = FailureClassifier.ClassifyHostStep(step, null);

            Assert.AreEqual(FailureKind.PermanentSeat, result.Kind, step.ToString());
            Assert.AreNotEqual(FailureReason.OperationTimeout, result.Reason, step.ToString());
            Assert.AreEqual(LifecycleFailureClass.Host, result.LifecycleClass, step.ToString());
            Assert.IsFalse(result.IsSameAttemptRetryAllowed, step.ToString());
            Assert.IsFalse(
                result.BlocksLaterBatches || result.AllowsZoneFallback || result.AllowsVmSizeFallback,
                step.ToString());
        }
    }

    [TestMethod]
    public void ClassifyHostStep_WaveReasonsCanBeReplaced()
    {
        var result = FailureClassifier.ClassifyHostStep(
            HostStep.FirstStart,
            "entra-join-timeout",
            new HashSet<string>());

        Assert.AreEqual(LifecycleFailureClass.Host, result.LifecycleClass);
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

    // The host's own VM limit is no Azure policy: the pool stays usable and the same attempt is tried again.
    [TestMethod]
    public void Classify_OwnVmLimitRetriesTheSameAttemptLaterAndBlocksNothing()
    {
        var result = FailureClassifier.Classify("RiseVmLimitReached");

        Assert.AreEqual(
            (FailureKind.Transient, (FailureReason?)null, FailureScope.Seat),
            (result.Kind, result.Reason, result.Scope));
        Assert.IsTrue(result.IsSameAttemptRetryAllowed);
        Assert.IsFalse(result.BlocksLaterBatches);
        Assert.IsFalse(result.AllowsZoneFallback || result.AllowsVmSizeFallback);
        Assert.AreEqual(TimeSpan.FromSeconds(60), result.RetryAfter);
        Assert.AreEqual(
            TimeSpan.FromSeconds(5),
            FailureClassifier.Classify("RiseVmLimitReached", retryAfter: TimeSpan.FromSeconds(5)).RetryAfter);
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
