using System.Globalization;
using System.Net;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// Voert de AVD-schrijfacties via ARM uit op de host pool van een examen. Herhaalt
/// zelf niets: elke actie is opnieuw veilig uit te voeren door de aanroeper.
/// </summary>
public sealed class AzureAvdCommandGateway : IAvdCommandGateway
{
    // Azure accepts one hour up to 27 days; the extra minutes absorb clock skew.
    private static readonly TimeSpan MinimumTokenValidity = TimeSpan.FromMinutes(65);
    private static readonly TimeSpan MaximumTokenValidity = TimeSpan.FromDays(27);

    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, AvdHostPool> hostPools;
    private readonly TimeProvider timeProvider;

    /// <summary>
    /// Maakt de schrijfkoppeling.
    /// </summary>
    /// <param name="client">ARM-client.</param>
    /// <param name="hostPoolResourceIds">Per examen-ID de ARM-ID van zijn host pool.</param>
    /// <param name="timeProvider">Klok.</param>
    public AzureAvdCommandGateway(
        ArmHttpClient client,
        IReadOnlyDictionary<string, string> hostPoolResourceIds,
        TimeProvider? timeProvider = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(hostPoolResourceIds);
        hostPools = hostPoolResourceIds.ToDictionary(
            pair => pair.Key,
            pair => AvdHostPool.Parse(pair.Value),
            StringComparer.Ordinal);
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public async Task<PortCallResult<AvdDrainState>> SetDrainAsync(
        AvdDrainRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var host = Pool(request.ExamId).SessionHost(request.SessionHostObjectId);
        var allowNewSession = !request.DrainModeEnabled;
        var calls = new ArmCalls(client);
        var patch = await calls.SendAsync(
                HttpMethod.Patch,
                host,
                GovernorCallKind.ArmWrite,
                cancellationToken,
                new { properties = new { allowNewSession } })
            .ConfigureAwait(false);
        if (!patch.Succeeded)
        {
            return calls.Failure<AvdDrainState>();
        }

        var read = await calls.SendAsync(
                HttpMethod.Get,
                host,
                GovernorCallKind.ArmRead,
                cancellationToken)
            .ConfigureAwait(false);
        if (!read.Succeeded)
        {
            return calls.Failure<AvdDrainState>();
        }

        if ((bool?)Parse(read)?["properties"]?["allowNewSession"] != allowNewSession)
        {
            return calls.Failure<AvdDrainState>(
                "DrainNotConfirmed",
                "The session host does not report the requested drain mode.");
        }

        return calls.Success(new AvdDrainState(
            request.SessionHostObjectId,
            request.DrainModeEnabled,
            timeProvider.GetUtcNow()));
    }

    public async Task<PortCallResult<bool>> RemoveSessionHostAsync(
        AvdSessionHostRemovalRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var host = Pool(request.ExamId).SessionHost(request.SessionHostObjectId);
        var calls = new ArmCalls(client);
        var delete = await calls.SendAsync(
                HttpMethod.Delete,
                request.Force ? new Uri($"{host.AbsoluteUri}&force=true") : host,
                GovernorCallKind.ArmDelete,
                cancellationToken)
            .ConfigureAwait(false);
        if (!delete.Succeeded && delete.StatusCode != HttpStatusCode.NotFound)
        {
            return calls.Failure<bool>();
        }

        // Only a 404 on this exact ID proves the host is gone.
        var read = await calls.SendAsync(
                HttpMethod.Get,
                host,
                GovernorCallKind.ArmRead,
                cancellationToken)
            .ConfigureAwait(false);
        if (read.StatusCode == HttpStatusCode.NotFound)
        {
            return calls.Success(true);
        }

        return read.Succeeded
            ? calls.Failure<bool>(
                "SessionHostStillPresent",
                "The session host still exists after the delete request.")
            : calls.Failure<bool>();
    }

    public async Task<PortCallResult<AvdRegistrationToken>> IssueRegistrationTokenAsync(
        AvdRegistrationTokenRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.Validity <= TimeSpan.Zero
            || request.Validity > MaximumTokenValidity)
        {
            throw new ArgumentOutOfRangeException(
                nameof(request),
                "A registration token is valid for at most 27 days.");
        }

        var pool = Pool(request.ExamId);
        var validity = request.Validity < MinimumTokenValidity
            ? MinimumTokenValidity
            : request.Validity;
        var expiresAt = timeProvider.GetUtcNow() + validity;
        var calls = new ArmCalls(client);
        var patch = await calls.SendAsync(
                HttpMethod.Patch,
                pool.HostPool(),
                GovernorCallKind.ArmWrite,
                cancellationToken,
                new
                {
                    properties = new
                    {
                        registrationInfo = new
                        {
                            expirationTime = expiresAt.UtcDateTime.ToString(
                                "yyyy-MM-ddTHH:mm:ss.fffZ",
                                CultureInfo.InvariantCulture),
                            registrationTokenOperation = "Update",
                        },
                    },
                })
            .ConfigureAwait(false);
        if (!patch.Succeeded)
        {
            return calls.Failure<AvdRegistrationToken>();
        }

        var retrieve = await calls.SendAsync(
                HttpMethod.Post,
                pool.RetrieveRegistrationToken(),
                GovernorCallKind.ArmWrite,
                cancellationToken)
            .ConfigureAwait(false);

        // The update may already answer with the token.
        var token = (retrieve.Succeeded ? Token(Parse(retrieve), expiresAt) : null)
            ?? Token(Parse(patch)?["properties"]?["registrationInfo"], expiresAt);
        if (token is not null)
        {
            return calls.Success(token);
        }

        return retrieve.Succeeded
            ? calls.Failure<AvdRegistrationToken>(
                "RegistrationTokenMissing",
                "Azure returned no registration token.")
            : calls.Failure<AvdRegistrationToken>();
    }

    public async Task<PortCallResult<bool>> RevokeRegistrationTokenAsync(
        string examId,
        CancellationToken cancellationToken)
    {
        var calls = new ArmCalls(client);
        var patch = await calls.SendAsync(
                HttpMethod.Patch,
                Pool(examId).HostPool(),
                GovernorCallKind.ArmWrite,
                cancellationToken,
                new { properties = new { registrationInfo = new { registrationTokenOperation = "Delete" } } })
            .ConfigureAwait(false);
        return patch.Succeeded
            ? calls.Success(true)
            : calls.Failure<bool>();
    }

    private AvdHostPool Pool(string examId) =>
        hostPools.TryGetValue(examId, out var pool)
            ? pool
            : throw new InvalidOperationException(
                $"No host pool is configured for exam '{examId}'.");

    private static AvdRegistrationToken? Token(JsonNode? info, DateTimeOffset requestedExpiry)
    {
        var value = (string?)info?["token"];
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }

        var expiresAt = DateTimeOffset.TryParse(
            (string?)info!["expirationTime"],
            CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
            out var reported)
            ? reported
            : requestedExpiry;
        return new AvdRegistrationToken(value, expiresAt);
    }

    private static JsonNode? Parse(ArmHttpResponse response) =>
        string.IsNullOrWhiteSpace(response.Body)
            ? null
            : JsonNode.Parse(response.Body);

    private sealed class ArmCalls(ArmHttpClient client)
    {
        private readonly List<ArmHttpResponse> responses = [];
        private readonly List<GovernorCallCost> costs = [];

        public async Task<ArmHttpResponse> SendAsync(
            HttpMethod method,
            Uri uri,
            GovernorCallKind kind,
            CancellationToken cancellationToken,
            object? body = null)
        {
            var response = await client
                .SendAsync(
                    method,
                    uri,
                    body is null ? null : JsonSerializer.Serialize(body),
                    cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            responses.Add(response);
            costs.Add(new GovernorCallCost(kind, 1));
            return response;
        }

        public PortCallResult<T> Success<T>(T value) =>
            new(
                true,
                value,
                remainingArmReadCalls: Latest(response => response.RemainingArmReadCalls),
                remainingArmWriteCalls: Latest(response => response.RemainingArmWriteCalls),
                remainingArmDeleteCalls: Latest(response => response.RemainingArmDeleteCalls),
                remainingResourceCalls: responses[^1].ParsedRemainingResourceCalls,
                remainingArmGlobalWriteCalls: Latest(response => response.RemainingArmGlobalWriteCallCount),
                callCosts: costs);

        /// <summary>Mislukking met de status van het laatste antwoord.</summary>
        public PortCallResult<T> Failure<T>(
            string? errorCode = null,
            string? errorMessage = null)
        {
            var last = responses[^1];
            return new PortCallResult<T>(
                false,
                azureErrorCode: errorCode ?? last.ReadErrorCode(),
                azureErrorMessage: errorMessage ?? last.ReadErrorMessage(),
                httpStatus: last.StatusCodeNumber,
                retryAfter: last.RetryAfter,
                remainingArmReadCalls: Latest(response => response.RemainingArmReadCalls),
                remainingArmWriteCalls: Latest(response => response.RemainingArmWriteCalls),
                remainingArmDeleteCalls: Latest(response => response.RemainingArmDeleteCalls),
                remainingResourceCalls: last.ParsedRemainingResourceCalls,
                remainingArmGlobalWriteCalls: Latest(response => response.RemainingArmGlobalWriteCallCount),
                callCosts: costs);
        }

        private long? Latest(Func<ArmHttpResponse, long?> remaining) =>
            responses.Select(remaining).LastOrDefault(value => value is not null);
    }
}
