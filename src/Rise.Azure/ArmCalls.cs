using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// De ARM-aanroepen van één poortaanroep, met hun governorkosten en het resultaat
/// dat daaruit volgt. Herhaalt zelf niets.
/// </summary>
internal sealed class ArmCalls(ArmHttpClient client)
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

    /// <summary>Een extra governorlimiet die dezelfde aanroep ook raakt.</summary>
    public void AddCost(GovernorCallKind kind) =>
        costs.Add(new GovernorCallCost(kind, 1));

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
