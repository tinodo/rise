using System.Collections.Frozen;

namespace Rise.Core;

// Host: replace this host. Wave: every host of this image or profile would fail the same way.
public enum LifecycleFailureClass
{
    Host,
    Wave,
}

public enum FailureKind
{
    Transient,
    PermanentPool,
    PermanentVmSize,
    PermanentZone,
    PermanentSeat,
    PermanentAuthorization,
    Unknown,
    Temporary = Transient,
}

public enum FailureScope
{
    Seat,
    Pool,
    VmSize,
    Zone,
    Region,
    Subscription,
    Unknown,
}

public sealed record FailureSignal
{
    /// <summary>Code van een mislukte VM waarvan Azure in de VM-lijst geen reden geeft.</summary>
    public const string UncodedProvisioningFailure = "ProvisioningFailed";

    public FailureSignal(
        string? code = null,
        int? httpStatus = null,
        string? message = null,
        TimeSpan? retryAfter = null,
        GovernorCallKind? callKind = null)
    {
        if (retryAfter is { } delay && delay < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(retryAfter));
        }

        Code = code?.Trim();
        HttpStatus = httpStatus;
        Message = message?.Trim();
        RetryAfter = retryAfter;
        CallKind = callKind;
    }

    public string? Code { get; }

    public int? HttpStatus { get; }

    public string? Message { get; }

    public TimeSpan? RetryAfter { get; }

    public GovernorCallKind? CallKind { get; }
}

public sealed record FailureClassification
{
    public FailureClassification(
        FailureReason? reason,
        FailureKind kind,
        TimeSpan? retryAfter,
        string ruleOrParameter,
        bool retrySameAttempt = false,
        FailureScope scope = FailureScope.Unknown,
        FailureSignal? signal = null,
        bool blocksLaterBatches = false,
        bool allowsZoneFallback = true,
        bool allowsVmSizeFallback = true,
        LifecycleFailureClass? lifecycleClass = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(ruleOrParameter);
        if (retryAfter is { } delay && delay < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(retryAfter));
        }

        if (retrySameAttempt && kind != FailureKind.Transient)
        {
            throw new ArgumentException(
                "Only transient failures can retry the same attempt.",
                nameof(retrySameAttempt));
        }

        Reason = reason;
        Kind = kind;
        RetryAfter = retryAfter;
        RuleOrParameter = ruleOrParameter;
        RetrySameAttempt = retrySameAttempt;
        Scope = scope;
        Signal = signal;
        BlocksLaterBatches = blocksLaterBatches;
        AllowsZoneFallback = allowsZoneFallback;
        AllowsVmSizeFallback = allowsVmSizeFallback;
        LifecycleClass = lifecycleClass;
    }

    public FailureReason? Reason { get; }

    public FailureKind Kind { get; }

    public TimeSpan? RetryAfter { get; }

    public string RuleOrParameter { get; }

    public bool RetrySameAttempt { get; }

    public FailureScope Scope { get; }

    public FailureSignal? Signal { get; }

    public bool BlocksLaterBatches { get; }

    public bool AllowsZoneFallback { get; }

    public bool AllowsVmSizeFallback { get; }

    // Null for Azure call failures; set for failures of a host after its VM runs.
    public LifecycleFailureClass? LifecycleClass { get; }

    public bool IsTransient => Kind == FailureKind.Transient;

    public bool IsSameAttemptRetryAllowed =>
        RetrySameAttempt
        && (
            Reason == FailureReason.OperationTimeout
            || Signal?.HttpStatus == 429
            || Signal?.HttpStatus is >= 500 and <= 599
            || ContainsSignalCode("SubscriptionRequestsThrottled")
            || ContainsSignalCode("TooManyRequests")
            || ContainsSignalCode("InternalServerError")
            || ContainsSignalCode("ServiceUnavailable")
            || ContainsSignalCode("GatewayTimeout")
            || ContainsSignalCode(FailureClassifier.VmLimitCode));

    private bool ContainsSignalCode(string expected) =>
        Signal?.Code?.Contains(
            expected,
            StringComparison.OrdinalIgnoreCase) == true;
}

public static class FailureClassifier
{
    /// <summary>De weigercode van de host als een create boven het VM-plafond van de run komt.</summary>
    public const string VmLimitCode = "RiseVmLimitReached";

    // Reason codes of the guest scripts whose cause is the image, the profile, the tenant or the pool token.
    public static IReadOnlySet<string> DefaultWaveReasons { get; } = new[]
    {
        "no-rise-image", "modules-missing", "ceiling-missing", "probe-missing", "register-host-missing",
        "installer-missing", "msi-not-found", "msi-ambiguous", "msi-unreadable", "msi-not-in-manifest",
        "msi-hash-mismatch", "msi-signature-invalid", "msi-publisher-mismatch", "msi-logging-policy",
        "cmdline-auditing-enabled", "cmdline-auditing-unknown", "cmdline-auditing-unreadable", "cmdline-auditing-on",
        "profile-missing", "profile-invalid", "profile-not-base64", "profile-too-large", "profile-not-utf8",
        "profile-not-json", "tenant-mismatch", "entra-join-timeout", "token-unusable",
    }.ToFrozenSet(StringComparer.Ordinal);

    // A guest reason is never a capacity problem: no retry of the same attempt and no walk over zones or sizes.
    // A code this list does not know is a host failure, so it is replaced and counts towards a wave stop.
    public static FailureClassification ClassifyHostStep(
        HostStep step,
        string? reasonCode,
        IReadOnlySet<string>? waveReasons = null)
    {
        var signal = new FailureSignal(code: reasonCode);
        var code = signal.Code ?? string.Empty;
        var lifecycleClass = (waveReasons ?? DefaultWaveReasons).Contains(code)
            ? LifecycleFailureClass.Wave
            : LifecycleFailureClass.Host;
        var reason = step switch
        {
            HostStep.LoginExtension => FailureReason.JoinFailed,
            HostStep.FirstStart when code is "entra-join-timeout" or "not-entra-joined"
                or "tenant-mismatch" or "tenant-unreadable" or "attempts-exhausted" => FailureReason.JoinFailed,
            HostStep.FirstStart => FailureReason.FirstStartFailed,
            HostStep.Restart => FailureReason.RestartFailed,
            HostStep.Enforcement => FailureReason.EnforcementNotProven,
            HostStep.Register => FailureReason.AgentNotRegistered,
            HostStep.SessionHost => FailureReason.HealthCheckFailed,
            HostStep.Probe => FailureReason.ProbeFailed,
            _ => throw new ArgumentOutOfRangeException(nameof(step)),
        };

        return new FailureClassification(
            reason,
            FailureKind.PermanentSeat,
            null,
            lifecycleClass == LifecycleFailureClass.Wave
                ? $"{step} failed for a cause every host shares; stop the wave."
                : $"{step} failed on this host; replace it in the same pool. Repeats of one reason stop the wave.",
            retrySameAttempt: false,
            FailureScope.Seat,
            signal,
            blocksLaterBatches: false,
            allowsZoneFallback: false,
            allowsVmSizeFallback: false,
            lifecycleClass);
    }

    public static FailureClassification Classify(
        string? code,
        int? httpStatus = null,
        string? message = null,
        TimeSpan? retryAfter = null,
        GovernorCallKind? callKind = null) =>
        Classify(new FailureSignal(
            code,
            httpStatus,
            message,
            retryAfter,
            callKind));

    public static FailureClassification Classify(FailureSignal failure)
    {
        ArgumentNullException.ThrowIfNull(failure);
        var code = Normalize(failure.Code);
        var message = failure.Message ?? string.Empty;

        // Rise's own VM limit per run: nothing is wrong with the pool, and a confirmed delete makes room.
        if (Contains(code, VmLimitCode))
        {
            return new FailureClassification(
                null,
                FailureKind.Transient,
                failure.RetryAfter ?? TimeSpan.FromSeconds(60),
                "The run is at its VM limit; retry the same attempt after a delete has made room.",
                retrySameAttempt: true,
                FailureScope.Seat,
                failure,
                blocksLaterBatches: false,
                allowsZoneFallback: false,
                allowsVmSizeFallback: false);
        }

        if (Contains(code, "requestdisallowedbypolicy")
            || Contains(code, "policydenied")
            || Contains(code, "denyaction")
            || Contains(code, "disallowedbypolicy"))
        {
            return Permanent(
                FailureReason.PolicyDenied,
                FailureKind.PermanentPool,
                FailureScope.Pool,
                failure,
                "Known Azure Policy denial; do not infer retry from message text.",
                blocksLaterBatches: true,
                allowsZoneFallback: false,
                allowsVmSizeFallback: false);
        }

        if (Contains(code, "authorizationfailed")
            || Contains(code, "forbidden")
                && failure.HttpStatus == 403)
        {
            return Permanent(
                FailureReason.AuthorizationFailed,
                FailureKind.PermanentAuthorization,
                FailureScope.Subscription,
                failure,
                "Known authorization failure; human/operator entitlement action required.",
                blocksLaterBatches: true,
                allowsZoneFallback: false,
                allowsVmSizeFallback: false);
        }

        if (Contains(code, "availabilityzonenotavailable"))
        {
            return Permanent(
                FailureReason.SkuNotAvailable,
                FailureKind.PermanentZone,
                FailureScope.Zone,
                failure,
                "Known SKU-unavailable failure in the selected zone.",
                blocksLaterBatches: true);
        }

        if (Contains(code, "skunotavailableinregion")
            || Contains(code, "vmskunotavailableinregion")
            || Contains(code, "notavailableforsubscription")
            || Contains(code, "regiondoesnotallowprovisioning"))
        {
            return Permanent(
                FailureReason.SkuNotAvailable,
                FailureKind.PermanentVmSize,
                FailureScope.Region,
                failure,
                "Known regional SKU/access refusal; skip all zones in this region.",
                blocksLaterBatches: true,
                allowsZoneFallback: false);
        }

        if (Contains(code, "skunotavailable")
            || Contains(code, "vmskunotavailable")
            || Contains(code, "skurestriction")
            || Contains(code, "vmsizenotavailable")
            || IsSkuMessage(message)
                && (Contains(code, "invalidtemplatedeployment")
                    || string.IsNullOrEmpty(code)))
        {
            var regional = IsRegionalSkuMessage(message);
            var zonal = IsZonalSkuMessage(message);
            return Permanent(
                FailureReason.SkuNotAvailable,
                FailureKind.PermanentVmSize,
                regional
                    ? FailureScope.Region
                    : zonal
                        ? FailureScope.Zone
                        : FailureScope.VmSize,
                failure,
                regional
                    ? "SKU is unavailable in the reported region; skip other zones in that region."
                    : zonal
                        ? "SKU is unavailable in the reported zone; another zone remains eligible."
                        : "Known SKU-unavailable failure; equivalent zone/size fallback remains subject to exact scope.",
                blocksLaterBatches: true,
                allowsZoneFallback: !regional);
        }

        if (Contains(code, "overconstrainedallocationrequest")
            || Contains(code, "overconstrainedzonalallocationrequest")
            || Contains(message, "condition is too restrictive"))
        {
            return Permanent(
                FailureReason.AllocationFailed,
                FailureKind.PermanentVmSize,
                FailureScope.VmSize,
                failure,
                "Overconstrained allocation; change VM size/constraints before another region.",
                blocksLaterBatches: false,
                allowsZoneFallback: false);
        }

        if (Contains(code, "zonalallocationfailed"))
        {
            return Permanent(
                FailureReason.ZonalAllocationFailed,
                FailureKind.PermanentZone,
                FailureScope.Zone,
                failure,
                "Known zonal allocation failure; move to another zone.",
                blocksLaterBatches: true);
        }

        if (Contains(code, "allocationfailed"))
        {
            return Permanent(
                FailureReason.AllocationFailed,
                FailureKind.PermanentPool,
                FailureScope.Pool,
                failure,
                "Known allocation failure; no same-name retry, move to another zone or pool.",
                blocksLaterBatches: true);
        }

        if (Contains(code, "operationnotallowed"))
        {
            if (IsRegionalQuotaMessage(message))
            {
                return Permanent(
                    FailureReason.QuotaExceeded,
                    FailureKind.PermanentPool,
                    FailureScope.Region,
                    failure,
                    "OperationNotAllowed with explicit regional vCPU quota details.",
                    blocksLaterBatches: true,
                    allowsZoneFallback: false);
            }

            if (Contains(message, "sku")
                && Contains(message, "not allowed"))
            {
                return Classify(
                    new FailureSignal(
                        "SkuNotAvailable",
                        failure.HttpStatus,
                        message,
                        failure.RetryAfter,
                        failure.CallKind));
            }

            return Unknown(failure);
        }

        if (IsKnownQuotaCode(code))
        {
            return Permanent(
                FailureReason.QuotaExceeded,
                FailureKind.PermanentPool,
                Contains(message, "total regional cores")
                    ? FailureScope.Region
                    : FailureScope.Pool,
                failure,
                "Known quota error code; skip same pool retry.",
                blocksLaterBatches: true,
                allowsZoneFallback: false);
        }

        if (IsThrottle(code, failure.HttpStatus, message))
        {
            return new FailureClassification(
                null,
                FailureKind.Transient,
                failure.RetryAfter,
                "HTTP 429 / known Azure throttling; retry the same attempt after Retry-After.",
                retrySameAttempt: true,
                FailureScope.Seat,
                failure);
        }

        if (IsTimeout(code, message, failure.HttpStatus))
        {
            return new FailureClassification(
                FailureReason.OperationTimeout,
                FailureKind.Transient,
                failure.RetryAfter,
                "Timeout; observe the deterministic name and retry the same PUT.",
                retrySameAttempt: true,
                FailureScope.Seat,
                failure);
        }

        if (failure.HttpStatus is >= 500 and <= 599
            || Contains(code, "internalservererror")
            || Contains(code, "serviceunavailable")
            || Contains(code, "gatewaytimeout"))
        {
            return new FailureClassification(
                null,
                FailureKind.Transient,
                failure.RetryAfter,
                "HTTP 5xx; retry the same attempt after bounded backoff.",
                retrySameAttempt: true,
                FailureScope.Seat,
                failure);
        }

        if (Enum.TryParse<FailureReason>(
            failure.Code,
            ignoreCase: true,
            out var seatReason)
            && Enum.IsDefined(seatReason))
        {
            var (kind, scope, retry) = seatReason switch
            {
                FailureReason.OperationTimeout => (
                    FailureKind.Transient,
                    FailureScope.Seat,
                    true),
                FailureReason.JoinFailed
                    or FailureReason.AgentNotRegistered
                    or FailureReason.HealthCheckFailed
                    or FailureReason.ProbeFailed
                    or FailureReason.FirstStartFailed
                    or FailureReason.RestartFailed
                    or FailureReason.EnforcementNotProven =>
                    (
                        FailureKind.PermanentSeat,
                        FailureScope.Seat,
                        false),
                FailureReason.AuthorizationFailed =>
                    (
                        FailureKind.PermanentAuthorization,
                        FailureScope.Subscription,
                        false),
                FailureReason.ThrottledGiveUp =>
                    (
                        FailureKind.Transient,
                        FailureScope.Seat,
                        false),
                _ => (
                    FailureKind.Unknown,
                    FailureScope.Unknown,
                    false),
            };
            return new FailureClassification(
                seatReason,
                kind,
                failure.RetryAfter,
                $"Known seat failure reason {seatReason}.",
                retry,
                scope,
                failure,
                blocksLaterBatches: false);
        }

        return Unknown(failure);
    }

    private static FailureClassification Permanent(
        FailureReason reason,
        FailureKind kind,
        FailureScope scope,
        FailureSignal signal,
        string rule,
        bool blocksLaterBatches,
        bool allowsZoneFallback = true,
        bool allowsVmSizeFallback = true) =>
        new(
            reason,
            kind,
            null,
            rule,
            retrySameAttempt: false,
            scope,
            signal,
            blocksLaterBatches,
            allowsZoneFallback,
            allowsVmSizeFallback);

    private static FailureClassification Unknown(FailureSignal signal) =>
        new(
            FailureReason.UnknownFailure,
            FailureKind.Unknown,
            null,
            "Unknown failure: do not retry blindly; notify a human with evidence and remaining time.",
            retrySameAttempt: false,
            FailureScope.Unknown,
            signal);

    private static bool IsKnownQuotaCode(string code) =>
        Contains(code, "quotaexceeded")
        || Contains(code, "resourcequotaexceeded")
        || Contains(code, "deploymentquotaexceeded")
        || Contains(code, "quotalimitexceeded")
        || Contains(code, "coresquota");

    private static bool IsRegionalQuotaMessage(string message) =>
        Contains(message, "total regional cores quota")
        && (
            Contains(message, "exceeding approved")
            || Contains(message, "exceeds approved")
            || Contains(message, "quota exceeded"));

    private static bool IsRegionalSkuMessage(string message) =>
        Contains(message, "currently not available in location")
        && !ContainsExplicitZoneValue(message);

    private static bool IsZonalSkuMessage(string message) =>
        Contains(message, "currently not available in location")
        && ContainsExplicitZoneValue(message);

    private static bool ContainsExplicitZoneValue(string message)
    {
        var lower = message.ToLowerInvariant();
        return lower.Contains("zones '", StringComparison.Ordinal)
            || lower.Contains("zone '", StringComparison.Ordinal)
            || lower.Contains("zones \"", StringComparison.Ordinal)
            || lower.Contains("zone \"", StringComparison.Ordinal);
    }

    private static bool IsThrottle(
        string code,
        int? status,
        string message) =>
        status == 429
        || Contains(code, "subscriptionrequeststhrottled")
        || Contains(code, "toomanyrequests")
        || Contains(code, "throttling")
        || Contains(code, "ratelimit")
        || Contains(code, "retryableerrorduetoanotheroperation");

    private static bool IsTimeout(
        string code,
        string message,
        int? status) =>
        status is 408 or 504
        || Contains(code, "timeout")
        || Contains(code, "timedout")
        || Contains(code, "taskcanceled")
        || Contains(message, "timed out")
        || Contains(message, "timeout occurred")
        || Contains(message, "operation timed out");

    private static bool IsSkuMessage(string message) =>
        Contains(message, "requested size")
            && Contains(message, "not available")
        || Contains(message, "size is not available")
        || Contains(message, "sku is not available")
        || Contains(message, "not available in location")
            && Contains(message, "zones");

    private static string Normalize(string? value) =>
        (value ?? string.Empty).Trim().ToLowerInvariant();

    private static bool Contains(string value, string expected) =>
        value.Contains(expected, StringComparison.OrdinalIgnoreCase);
}
