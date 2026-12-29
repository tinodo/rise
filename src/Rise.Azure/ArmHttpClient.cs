using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Azure;
using Azure.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

public sealed record ArmHttpEvidence(
    HttpMethod Method,
    string RequestUri,
    DateTimeOffset StartedAtUtc,
    DateTimeOffset CompletedAtUtc,
    TimeSpan Duration,
    int StatusCode,
    string? RequestId,
    string? CorrelationRequestId,
    long? RemainingSubscriptionReads,
    long? RemainingSubscriptionWrites,
    long? RemainingSubscriptionDeletes,
    string? RemainingGlobalWrites,
    string? RemainingResources,
    string? ErrorCode,
    string? ErrorMessage);

public sealed record ArmHttpRequestStarted(
    HttpMethod Method,
    string RequestUri,
    DateTimeOffset StartedAtUtc);

public sealed record ArmHttpResponse
{
    public ArmHttpResponse(
        HttpMethod method,
        Uri requestUri,
        HttpStatusCode statusCode,
        string body,
        IReadOnlyList<KeyValuePair<string, string>> headers,
        TimeSpan? retryAfter,
        long? remainingArmReadCalls,
        long? remainingArmWriteCalls,
        long? remainingArmDeleteCalls,
        string? remainingGlobalWriteCalls,
        string? remainingResourceCalls,
        string? requestId,
        string? correlationRequestId,
        Uri? azureAsyncOperation,
        Uri? location)
    {
        Method = method;
        RequestUri = requestUri;
        StatusCode = statusCode;
        Body = body;
        Headers = headers;
        RetryAfter = retryAfter;
        RemainingArmReadCalls = remainingArmReadCalls;
        RemainingArmWriteCalls = remainingArmWriteCalls;
        RemainingArmDeleteCalls = remainingArmDeleteCalls;
        RemainingGlobalWriteCalls = remainingGlobalWriteCalls;
        RemainingResourceCalls = remainingResourceCalls;
        RequestId = requestId;
        CorrelationRequestId = correlationRequestId;
        AzureAsyncOperation = azureAsyncOperation;
        Location = location;
    }

    public HttpMethod Method { get; }

    public Uri RequestUri { get; }

    public HttpStatusCode StatusCode { get; }

    public int StatusCodeNumber => (int)StatusCode;

    public bool Succeeded => StatusCodeNumber is >= 200 and <= 299;

    public string Body { get; }

    public IReadOnlyList<KeyValuePair<string, string>> Headers { get; }

    public TimeSpan? RetryAfter { get; }

    public long? RemainingArmReadCalls { get; }

    public long? RemainingArmWriteCalls { get; }

    public long? RemainingArmDeleteCalls { get; }

    public string? RemainingGlobalWriteCalls { get; }

    public string? RemainingResourceCalls { get; }

    public long? RemainingArmGlobalWriteCallCount
    {
        get
        {
            if (RemainingGlobalWriteCalls is null)
            {
                return null;
            }

            return long.TryParse(
                RemainingGlobalWriteCalls,
                NumberStyles.Integer,
                CultureInfo.InvariantCulture,
                out var count)
                ? count >= 0
                    ? count
                    : throw new InvalidDataException(
                        "ARM returned a negative global write count.")
                : null;
        }
    }

    public IReadOnlyList<RemainingResourceCall>
        ParsedRemainingResourceCalls
    {
        get
        {
            if (string.IsNullOrWhiteSpace(
                RemainingResourceCalls))
            {
                return [];
            }

            return RemainingResourceCalls
                .Split(
                    ',',
                    StringSplitOptions.TrimEntries
                    | StringSplitOptions.RemoveEmptyEntries)
                .Select(raw =>
                {
                    var separator = raw.LastIndexOf(';');
                    if (separator <= 0
                        || separator == raw.Length - 1
                        || !long.TryParse(
                            raw[(separator + 1)..],
                            NumberStyles.Integer,
                            CultureInfo.InvariantCulture,
                            out var count)
                        || count < 0)
                    {
                        throw new InvalidDataException(
                            $"ARM returned an invalid resource limiter entry '{raw}'.");
                    }

                    return new RemainingResourceCall(
                        raw[..separator].Trim(),
                        count);
                })
                .ToArray();
        }
    }

    public string? RequestId { get; }

    public string? CorrelationRequestId { get; }

    public Uri? AzureAsyncOperation { get; }

    public Uri? Location { get; }

    public Uri? OperationUri => AzureAsyncOperation ?? Location;

    public string? ReadErrorCode()
    {
        if (!TryReadJson(out var root))
        {
            return null;
        }

        if (TryGetProperty(
            root,
            "error",
            out var error)
            && TryGetString(Cause(error), "code", out var code))
        {
            return code;
        }

        return TryGetString(root, "code", out code) ? code : null;
    }

    public string? ReadErrorMessage()
    {
        if (!TryReadJson(out var root))
        {
            return string.IsNullOrWhiteSpace(Body) ? null : Body;
        }

        if (TryGetProperty(
            root,
            "error",
            out var error))
        {
            if (TryGetString(Cause(error), "message", out var cause))
            {
                return cause;
            }

            if (TryGetString(error, "message", out var outer))
            {
                return outer;
            }
        }

        return TryGetString(root, "message", out var message)
            ? message
            : string.IsNullOrWhiteSpace(Body)
                ? null
                : Body;
    }

    public string? ReadOperationStatus()
    {
        if (!TryReadJson(out var root))
        {
            return null;
        }

        if (TryGetString(root, "status", out var status))
        {
            return status;
        }

        return TryGetProperty(
            root,
            "properties",
            out var properties)
            && TryGetString(
                properties,
                "provisioningState",
                out status)
            ? status
            : null;
    }

    public bool OperationCompleted()
    {
        var status = ReadOperationStatus();
        if (status is null)
        {
            return Succeeded
                    && (StatusCode == HttpStatusCode.NoContent
                        || StatusCode == HttpStatusCode.OK
                            && string.IsNullOrWhiteSpace(Body));
        }

        return status.Equals("Succeeded", StringComparison.OrdinalIgnoreCase)
            || status.Equals("Failed", StringComparison.OrdinalIgnoreCase)
            || status.Equals("Canceled", StringComparison.OrdinalIgnoreCase);
    }

    private bool TryReadJson(out JsonElement root)
    {
        try
        {
            using var document = JsonDocument.Parse(Body);
            root = document.RootElement.Clone();
            return true;
        }
        catch (JsonException)
        {
            root = default;
            return false;
        }
    }

    private static bool TryGetProperty(
        JsonElement element,
        string propertyName,
        out JsonElement value)
    {
        value = default;
        return element.ValueKind == JsonValueKind.Object
            && element.TryGetProperty(propertyName, out value);
    }

    private static bool TryGetString(
        JsonElement element,
        string propertyName,
        out string? value)
    {
        if (TryGetProperty(element, propertyName, out var property)
            && property.ValueKind == JsonValueKind.String)
        {
            value = property.GetString();
            return !string.IsNullOrWhiteSpace(value);
        }

        value = null;
        return false;
    }

    // ARM can put the cause (ZonalAllocationFailed, SkuNotAvailable) in error.details[] under a generic code.
    private static JsonElement Cause(JsonElement error)
    {
        for (var depth = 0; depth < 4; depth++)
        {
            if (!TryGetString(error, "code", out var code)
                || !WrapperErrorCodes.Contains(code, StringComparer.OrdinalIgnoreCase)
                || !TryGetProperty(error, "details", out var details)
                || details.ValueKind != JsonValueKind.Array)
            {
                break;
            }

            var inner = details.EnumerateArray()
                .FirstOrDefault(detail => TryGetString(detail, "code", out _));
            if (inner.ValueKind != JsonValueKind.Object)
            {
                break;
            }

            error = inner;
        }

        return error;
    }

    private static readonly string[] WrapperErrorCodes =
        ["ResourceOperationFailure", "ResourceDeploymentFailure", "DeploymentFailed"];
}

public sealed class ArmHttpClient : IDisposable
{
    public const string ManagementEndpoint =
        "https://management.azure.com";

    public static readonly string[] ManagementScopes =
        ["https://management.azure.com/.default"];

    private static readonly TimeSpan DefaultPollInterval =
        TimeSpan.FromSeconds(2);

    private static readonly Regex GuidPattern = new(
        @"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b",
        RegexOptions.Compiled
        | RegexOptions.CultureInvariant);

    private readonly TokenCredential credential;
    private TokenCredential activeCredential;
    private readonly Func<TokenCredential>? refreshCredentialFactory;
    private readonly HttpClient httpClient;
    private readonly TimeProvider timeProvider;
    private readonly Action<ArmHttpEvidence>? evidenceSink;
    private readonly Action<ArmHttpRequestStarted>? requestStartedSink;
    private readonly Func<TimeSpan, CancellationToken, Task> delay;
    private readonly string? allowedSubscriptionId;
    private readonly bool disposeHandler;

    public ArmHttpClient(
        TokenCredential credential,
        HttpMessageHandler? handler = null,
        TimeSpan? timeout = null,
        TimeProvider? timeProvider = null,
        Action<ArmHttpEvidence>? evidenceSink = null,
        Func<TimeSpan, CancellationToken, Task>? delay = null,
        string? allowedSubscriptionId = null,
        Action<ArmHttpRequestStarted>? requestStartedSink = null,
        Func<TokenCredential>? refreshCredentialFactory = null)
    {
        this.credential = credential
            ?? throw new ArgumentNullException(nameof(credential));
        activeCredential = this.credential;
        this.refreshCredentialFactory = refreshCredentialFactory;
        disposeHandler = handler is null;
        httpClient = new HttpClient(
            handler ?? new SocketsHttpHandler
            {
                AllowAutoRedirect = false,
            },
            disposeHandler)
        {
            Timeout = timeout ?? TimeSpan.FromMinutes(2),
        };
        this.timeProvider = timeProvider ?? TimeProvider.System;
        this.evidenceSink = evidenceSink;
        this.delay = delay ?? Task.Delay;
        this.requestStartedSink = requestStartedSink;
        if (allowedSubscriptionId is not null)
        {
            if (!Guid.TryParseExact(
                allowedSubscriptionId.Trim(),
                "D",
                out var parsed))
            {
                throw new ArgumentException(
                    "The allowed subscription ID must be a GUID.",
                    nameof(allowedSubscriptionId));
            }

            this.allowedSubscriptionId = parsed
                .ToString("D")
                .ToLowerInvariant();
        }
    }

    public async Task<ArmHttpResponse> SendAsync(
        HttpMethod method,
        Uri uri,
        string? jsonBody = null,
        bool authenticate = true,
        int maxAutomaticRetries = 0,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(uri);
        if (!uri.IsAbsoluteUri)
        {
            throw new ArgumentException(
                "The request URI must be absolute.",
                nameof(uri));
        }

        ValidateRequestUri(uri, authenticate);

        if (maxAutomaticRetries < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxAutomaticRetries));
        }

        ArmHttpResponse response = null!;
        var retries = 0;
        var authenticationRetried = false;
        while (true)
        {
            using var request = new HttpRequestMessage(method, uri);
            var startedAt = timeProvider.GetUtcNow();
            requestStartedSink?.Invoke(
                new ArmHttpRequestStarted(
                    method,
                    uri.AbsoluteUri,
                    startedAt));
            if (jsonBody is not null)
            {
                request.Content = new StringContent(
                    jsonBody,
                    Encoding.UTF8,
                    "application/json");
            }

            if (authenticate)
            {
                var token = await activeCredential
                    .GetTokenAsync(
                        new TokenRequestContext(ManagementScopes),
                        cancellationToken)
                    .ConfigureAwait(false);
                LastTokenExpiresOn = token.ExpiresOn;
                request.Headers.Authorization =
                    new AuthenticationHeaderValue(
                        "Bearer",
                        token.Token);
            }

            response = await SendOnceAsync(
                request,
                startedAt,
                cancellationToken)
                .ConfigureAwait(false);
            if (authenticate
                && IsAuthenticationTokenFailure(response))
            {
                if (authenticationRetried
                    || refreshCredentialFactory is null)
                {
                    throw new ArmAuthenticationException(
                        response.ReadErrorCode()
                            ?? "AuthenticationFailed",
                        response.ReadErrorMessage()
                            ?? "Azure verwierp het access token.",
                        CredentialSource,
                        refreshCredentialFactory is not null);
                }

                activeCredential = refreshCredentialFactory();
                LastTokenExpiresOn = null;
                authenticationRetried = true;
                continue;
            }

            if (retries >= maxAutomaticRetries
                || !IsIdempotent(method)
                || response.RetryAfter is null
                || !IsRetriable(response.StatusCode))
            {
                return response;
            }

            retries++;
            await delay(
                response.RetryAfter.Value,
                cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task<IReadOnlyList<ArmHttpResponse>> GetPagesAsync(
        Uri uri,
        bool authenticate = true,
        CancellationToken cancellationToken = default)
    {
        var responses = new List<ArmHttpResponse>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var next = uri;
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!seen.Add(next.AbsoluteUri))
            {
                throw new InvalidDataException(
                    "The ARM pagination response contains a repeated nextLink.");
            }

            var response = await SendAsync(
                HttpMethod.Get,
                next,
                authenticate: authenticate,
                cancellationToken: cancellationToken).ConfigureAwait(false);
            responses.Add(response);
            if (!response.Succeeded)
            {
                return responses;
            }

            var nextLink = ReadNextLink(response.Body);
            if (nextLink is null)
            {
                return responses;
            }

            if (!Uri.TryCreate(
                nextLink,
                UriKind.Absolute,
                out next))
            {
                throw new InvalidDataException(
                    "ARM pagination returned an invalid absolute nextLink.");
            }

            if (responses.Count >= 1_000)
            {
                throw new InvalidDataException(
                    "ARM pagination exceeded the maximum page count.");
            }
        }
    }

    public async Task<ArmHttpResponse> PollOperationAsync(
        Uri operationUri,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(operationUri);
        return await SendAsync(
            HttpMethod.Get,
            operationUri,
            cancellationToken: cancellationToken).ConfigureAwait(false);
    }

    public async Task<ArmHttpResponse> WaitForCompletionAsync(
        Uri operationUri,
        TimeSpan timeout,
        CancellationToken cancellationToken,
        HttpStatusCode? completionOnNotFound = null,
        Action<ArmHttpResponse>? responseObserver = null,
        Uri? resourceUri = null,
        TimeSpan? initialRetryAfter = null)
    {
        ArgumentNullException.ThrowIfNull(operationUri);
        if (timeout <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(timeout));
        }

        var started = timeProvider.GetUtcNow();
        if (initialRetryAfter is { } initialDelay)
        {
            await delay(
                Min(initialDelay, timeout),
                cancellationToken).ConfigureAwait(false);
        }

        while (true)
        {
            var response = await PollOperationAsync(
                operationUri,
                cancellationToken).ConfigureAwait(false);
            responseObserver?.Invoke(response);
            if (completionOnNotFound == response.StatusCode)
            {
                return response;
            }

            if (!response.Succeeded
                || response.OperationCompleted())
            {
                return response;
            }

            var elapsed = timeProvider.GetUtcNow() - started;
            if (elapsed >= timeout)
            {
                return await ReadResourceFallbackAsync(
                    resourceUri,
                    timeout,
                    completionOnNotFound,
                    responseObserver,
                    cancellationToken).ConfigureAwait(false);
            }

            await delay(
                Min(
                    response.RetryAfter ?? DefaultPollInterval,
                    timeout - elapsed),
                cancellationToken).ConfigureAwait(false);
        }
    }

    public void Dispose()
    {
        httpClient.Dispose();
    }

    public DateTimeOffset? LastTokenExpiresOn
    { get; private set; }

    public bool TokenExpiryIsKnown =>
        LastTokenExpiresOn is not null
        && (activeCredential
            is not IArmCredentialMetadata metadata
            || metadata.ExpiryIsKnown);

    public string CredentialSource =>
        activeCredential is IArmCredentialMetadata metadata
            ? metadata.Source
            : "DefaultAzureCredential";

    public bool CredentialCanRefresh =>
        refreshCredentialFactory is not null;

    public DateTimeOffset? KnownTokenExpiresOn =>
        TokenExpiryIsKnown
            ? LastTokenExpiresOn
            : null;

    private async Task<ArmHttpResponse> ReadResourceFallbackAsync(
        Uri? resourceUri,
        TimeSpan timeout,
        HttpStatusCode? completionOnNotFound,
        Action<ArmHttpResponse>? responseObserver,
        CancellationToken cancellationToken)
    {
        if (resourceUri is not null)
        {
            var resource = await SendAsync(
                HttpMethod.Get,
                resourceUri,
                cancellationToken: cancellationToken).ConfigureAwait(false);
            responseObserver?.Invoke(resource);
            if (completionOnNotFound == resource.StatusCode
                || resource.Succeeded
                    && resource.OperationCompleted())
            {
                return resource;
            }
        }

        throw new TimeoutException(
            resourceUri is null
                ? $"The operation did not complete within {timeout}."
                : $"The operation did not complete within {timeout}; resource fallback is still incomplete.");
    }

    private void ValidateRequestUri(
        Uri uri,
        bool authenticate)
    {
        if (!authenticate)
        {
            return;
        }

        if (!uri.Scheme.Equals(
            Uri.UriSchemeHttps,
            StringComparison.OrdinalIgnoreCase)
            || !uri.Host.Equals(
                "management.azure.com",
                StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException(
                "Authenticated ARM requests are restricted to https://management.azure.com.");
        }

        if (allowedSubscriptionId is null)
        {
            return;
        }

        var segments = uri.AbsolutePath.Split(
            '/',
            StringSplitOptions.RemoveEmptyEntries);
        var subscriptionIndex = Array.FindIndex(
            segments,
            segment => segment.Equals(
                "subscriptions",
                StringComparison.OrdinalIgnoreCase));
        if (subscriptionIndex < 0
            || subscriptionIndex + 1 >= segments.Length
            || !segments[subscriptionIndex + 1].Equals(
                allowedSubscriptionId,
                StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException(
                "The authenticated ARM request is outside the configured subscription.");
        }
    }

    private async Task<ArmHttpResponse> SendOnceAsync(
        HttpRequestMessage request,
        DateTimeOffset startedAt,
        CancellationToken cancellationToken)
    {
        HttpResponseMessage response;
        try
        {
            response = await httpClient
                .SendAsync(request, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException)
            when (!cancellationToken.IsCancellationRequested)
        {
            var timeout = new ArmHttpResponse(
                request.Method,
                request.RequestUri!,
                HttpStatusCode.RequestTimeout,
                """{"error":{"code":"RequestTimeout","message":"The ARM HTTP request timed out."}}""",
                [],
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null);
            evidenceSink?.Invoke(new ArmHttpEvidence(
                timeout.Method,
                timeout.RequestUri.AbsoluteUri,
                startedAt,
                timeProvider.GetUtcNow(),
                timeProvider.GetUtcNow() - startedAt,
                timeout.StatusCodeNumber,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                "RequestTimeout",
                "The ARM HTTP request timed out."));
            return timeout;
        }
        catch (OperationCanceledException)
            when (cancellationToken.IsCancellationRequested)
        {
            var completedAt = timeProvider.GetUtcNow();
            evidenceSink?.Invoke(new ArmHttpEvidence(
                request.Method,
                request.RequestUri!.AbsoluteUri,
                startedAt,
                completedAt,
                completedAt - startedAt,
                0,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null));
            throw;
        }

        using (response)
        {
            var body = response.Content is null
                ? string.Empty
                : await response.Content
                    .ReadAsStringAsync(cancellationToken)
                    .ConfigureAwait(false);
            var headers = response.Headers
                .SelectMany(
                    header => header.Value.Select(value =>
                        new KeyValuePair<string, string>(
                            header.Key,
                            value)))
                .Concat(response.Content?.Headers
                    .SelectMany(
                        header => header.Value.Select(value =>
                            new KeyValuePair<string, string>(
                                header.Key,
                                value)))
                    ?? [])
                .ToArray();
            var remainingReads = ReadLongHeader(
                response,
                "x-ms-ratelimit-remaining-subscription-reads");
            var remainingWrites = ReadLongHeader(
                response,
                "x-ms-ratelimit-remaining-subscription-writes");
            var remainingDeletes = ReadLongHeader(
                response,
                "x-ms-ratelimit-remaining-subscription-deletes");
            var remainingGlobalWrites = ReadRawHeader(
                response,
                "x-ms-ratelimit-remaining-subscription-global-writes");
            var remainingResources = ReadRawHeader(
                response,
                "x-ms-ratelimit-remaining-resource");
            var correlation = ReadRawHeader(
                response,
                "x-ms-correlation-request-id");
            var requestId = ReadRawHeader(
                response,
                "x-ms-request-id");
            var retryAfter = ReadRetryAfter(
                response.Headers.RetryAfter,
                timeProvider.GetUtcNow());
            var azureAsyncOperation = ReadUriHeader(
                response,
                "Azure-AsyncOperation");
            var location = response.Headers.Location;
            var completed = timeProvider.GetUtcNow();
            if (completed < startedAt)
            {
                throw new InvalidOperationException(
                    "The injected time provider moved backwards.");
            }

            var result = new ArmHttpResponse(
                request.Method,
                request.RequestUri!,
                response.StatusCode,
                body,
                headers,
                retryAfter,
                remainingReads,
                remainingWrites,
                remainingDeletes,
                remainingGlobalWrites,
                remainingResources,
                requestId,
                correlation,
                azureAsyncOperation,
                location);
            evidenceSink?.Invoke(new ArmHttpEvidence(
                result.Method,
                result.RequestUri.AbsoluteUri,
                startedAt,
                completed,
                completed - startedAt,
                result.StatusCodeNumber,
                result.RequestId,
                result.CorrelationRequestId,
                result.RemainingArmReadCalls,
                result.RemainingArmWriteCalls,
                result.RemainingArmDeleteCalls,
                result.RemainingGlobalWriteCalls,
                result.RemainingResourceCalls,
                result.StatusCodeNumber >= 400
                    ? result.ReadErrorCode()
                    : null,
                result.StatusCodeNumber >= 400
                    ? SanitizeErrorMessage(
                        result.ReadErrorMessage())
                    : null));
            return result;
        }
    }

    private static string? SanitizeErrorMessage(
        string? message)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            return null;
        }

        var collapsed = string.Join(
            " ",
            message.Split(
                (char[]?)null,
                StringSplitOptions.RemoveEmptyEntries));
        var resourceIdStart = 0;
        while (resourceIdStart < collapsed.Length)
        {
            var absolute = collapsed.IndexOf(
                ArmHttpClient.ManagementEndpoint
                    + "/subscriptions/",
                resourceIdStart,
                StringComparison.OrdinalIgnoreCase);
            var relative = collapsed.IndexOf(
                "/subscriptions/",
                resourceIdStart,
                StringComparison.OrdinalIgnoreCase);
            var start = absolute >= 0
                ? absolute
                : relative;
            if (start < 0)
            {
                break;
            }

            var end = start;
            while (end < collapsed.Length
                && !char.IsWhiteSpace(
                    collapsed[end])
                && collapsed[end] is not '\'' and not '"'
                    and not ')' and not ']' and not '}')
            {
                end++;
            }

            collapsed = string.Concat(
                collapsed.AsSpan(0, start),
                "<resource-id>",
                collapsed.AsSpan(end));
            resourceIdStart = start + 13;
        }

        collapsed = GuidPattern.Replace(
            collapsed,
            "<id>");
        const int maximumLength = 300;
        return collapsed.Length <= maximumLength
            ? collapsed
            : collapsed[..maximumLength];
    }

    private static bool IsIdempotent(HttpMethod method) =>
        method == HttpMethod.Get
        || method == HttpMethod.Put
        || method == HttpMethod.Delete
        || method == HttpMethod.Head;

    private static bool IsRetriable(HttpStatusCode statusCode) =>
        statusCode == HttpStatusCode.TooManyRequests
        || (int)statusCode >= 500;

    private static bool IsAuthenticationTokenFailure(
        ArmHttpResponse response)
    {
        if (response.StatusCode != HttpStatusCode.Unauthorized)
        {
            return false;
        }

        var code = response.ReadErrorCode();
        return code?.Equals(
                "ExpiredAuthenticationToken",
                StringComparison.OrdinalIgnoreCase) == true
            || code?.Equals(
                "InvalidAuthenticationToken",
                StringComparison.OrdinalIgnoreCase) == true
            || code?.Equals(
                "InvalidAuthenticationTokenTenant",
                StringComparison.OrdinalIgnoreCase) == true;
    }

    private static TimeSpan Min(TimeSpan left, TimeSpan right) =>
        left <= right ? left : right;

    private static long? ReadLongHeader(
        HttpResponseMessage response,
        string name)
    {
        var value = ReadRawHeader(response, name);
        return long.TryParse(
            value,
            NumberStyles.Integer,
            CultureInfo.InvariantCulture,
            out var parsed)
            ? parsed >= 0
                ? parsed
                : throw new InvalidDataException(
                    $"ARM returned a negative '{name}' value.")
            : null;
    }

    private static string? ReadRawHeader(
        HttpResponseMessage response,
        string name) =>
        response.Headers.TryGetValues(name, out var values)
            ? string.Join(",", values)
            : null;

    private static Uri? ReadUriHeader(
        HttpResponseMessage response,
        string name)
    {
        var raw = ReadRawHeader(response, name);
        return raw is null
            ? null
            : Uri.TryCreate(raw, UriKind.Absolute, out var uri)
                ? uri
                : throw new InvalidDataException(
                    $"ARM returned an invalid '{name}' URI.");
    }

    private static TimeSpan? ReadRetryAfter(
        RetryConditionHeaderValue? header,
        DateTimeOffset nowUtc)
    {
        if (header is null)
        {
            return null;
        }

        if (header.Delta is { } delta)
        {
            return delta < TimeSpan.Zero
                ? throw new InvalidDataException(
                    "Retry-After cannot be negative.")
                : delta;
        }

        if (header.Date is not { } date)
        {
            return null;
        }

        var remaining = date - nowUtc;
        return remaining <= TimeSpan.Zero
            ? TimeSpan.Zero
            : remaining;
    }

    private static string? ReadNextLink(string body)
    {
        if (string.IsNullOrWhiteSpace(body))
        {
            return null;
        }

        try
        {
            using var document = JsonDocument.Parse(body);
            return (document.RootElement.TryGetProperty(
                    "nextLink",
                    out var nextLink)
                || document.RootElement.TryGetProperty(
                    "NextPageLink",
                    out nextLink))
                && nextLink.ValueKind == JsonValueKind.String
                ? nextLink.GetString()
                : null;
        }
        catch (JsonException exception)
        {
            throw new InvalidDataException(
                "ARM returned invalid JSON for a paginated response.",
                exception);
        }
    }
}
