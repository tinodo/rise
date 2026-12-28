using System.Net;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// De Entra-login-extensie en de herstart van een examen-VM. Herhaalt zelf niets; de
/// aanroeper claimt elke actie voordat zij wordt verstuurd.
/// </summary>
public sealed class AzureVmLifecycleGateway : IVmLifecycleGateway
{
    private const string ExtensionName = "AADLoginForWindows";
    private const int MaximumMessageLength = 500;

    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, AzureDeploymentScope> scopes;
    private readonly TimeProvider timeProvider;

    /// <summary>
    /// Maakt de koppeling.
    /// </summary>
    /// <param name="client">ARM-client.</param>
    /// <param name="scopes">Per abonnement en regio de resourcegroep van de VM's.</param>
    /// <param name="timeProvider">Klok.</param>
    public AzureVmLifecycleGateway(
        ArmHttpClient client,
        IEnumerable<AzureDeploymentScope> scopes,
        TimeProvider? timeProvider = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(scopes);
        this.scopes = scopes.ToDictionary(scope => scope.StableId, StringComparer.Ordinal);
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public async Task<PortCallResult<LoginExtensionObservation>> AddLoginExtensionAsync(
        LoginExtensionRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var (scope, vm) = Resolve(request.Seat);
        var calls = new ArmCalls(client);
        var read = await ReadExtensionAsync(calls, vm, cancellationToken).ConfigureAwait(false);
        if (read.Succeeded)
        {
            return calls.Success(Observe(read));
        }

        if (read.StatusCode != HttpStatusCode.NotFound)
        {
            return calls.Failure<LoginExtensionObservation>();
        }

        var body = new
        {
            location = scope.Region,
            properties = new
            {
                publisher = "Microsoft.Azure.ActiveDirectory",
                type = ExtensionName,
                typeHandlerVersion = "2.0",
                autoUpgradeMinorVersion = true,
            },
        };
        var put = await calls.SendAsync(
                HttpMethod.Put,
                ExtensionUri(vm),
                GovernorCallKind.ArmWrite,
                cancellationToken,
                body)
            .ConfigureAwait(false);
        calls.AddCost(GovernorCallKind.ComputeUpdateVm);
        return put.Succeeded
            ? calls.Success(Observe(put))
            : calls.Failure<LoginExtensionObservation>();
    }

    public async Task<PortCallResult<LoginExtensionObservation>> ReadLoginExtensionAsync(
        LoginExtensionRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var (_, vm) = Resolve(request.Seat);
        var calls = new ArmCalls(client);
        var read = await ReadExtensionAsync(calls, vm, cancellationToken).ConfigureAwait(false);
        if (read.StatusCode == HttpStatusCode.NotFound)
        {
            return calls.Success(new LoginExtensionObservation(LoginExtensionState.NotFound, timeProvider.GetUtcNow()));
        }

        return read.Succeeded
            ? calls.Success(Observe(read))
            : calls.Failure<LoginExtensionObservation>();
    }

    public async Task<PortCallResult<RestartVmResult>> RestartAsync(
        RestartVmRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentOutOfRangeException.ThrowIfLessThan(request.BootGeneration, 1, nameof(request));
        var (_, vm) = Resolve(request.Seat);
        var calls = new ArmCalls(client);
        var restart = await calls.SendAsync(
                HttpMethod.Post,
                new Uri($"{vm}/restart?api-version={ArmApiVersions.Compute}"),
                GovernorCallKind.ArmWrite,
                cancellationToken)
            .ConfigureAwait(false);
        calls.AddCost(GovernorCallKind.ComputeUpdateVm);
        return restart.Succeeded
            ? calls.Success(new RestartVmResult(restart.OperationUri is { } operation
                ? new OperationReference(operation.AbsoluteUri)
                : null))
            : calls.Failure<RestartVmResult>();
    }

    public async Task<PortCallResult<VmOperationObservation>> ObserveRestartAsync(
        OperationReference operation,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(operation);
        if (!Uri.TryCreate(operation.Value, UriKind.Absolute, out var uri))
        {
            throw new InvalidDataException("The operation reference is not an absolute URI.");
        }

        var calls = new ArmCalls(client);
        var poll = await calls.SendAsync(
                HttpMethod.Get,
                uri,
                GovernorCallKind.ComputeOperationRead,
                cancellationToken)
            .ConfigureAwait(false);
        if (!poll.Succeeded)
        {
            return calls.Failure<VmOperationObservation>();
        }

        // Zonder status is het een Location-bewerking: 202 loopt nog, 200 of 204 is klaar.
        var status = poll.ReadOperationStatus();
        var state = status?.ToUpperInvariant() switch
        {
            "SUCCEEDED" => VmOperationState.Succeeded,
            "FAILED" or "CANCELED" => VmOperationState.Failed,
            null when poll.StatusCode is HttpStatusCode.OK or HttpStatusCode.NoContent => VmOperationState.Succeeded,
            _ => VmOperationState.InProgress,
        };
        var failed = state == VmOperationState.Failed;
        return calls.Success(new VmOperationObservation(
            state,
            timeProvider.GetUtcNow(),
            failed ? poll.ReadErrorCode() ?? status : null,
            failed ? poll.ReadErrorMessage() : null));
    }

    private static Task<ArmHttpResponse> ReadExtensionAsync(
        ArmCalls calls,
        string vm,
        CancellationToken cancellationToken) =>
        calls.SendAsync(
            HttpMethod.Get,
            new Uri($"{ExtensionUri(vm).AbsoluteUri}&$expand=instanceView"),
            GovernorCallKind.ArmRead,
            cancellationToken);

    private static Uri ExtensionUri(string vm) =>
        new($"{vm}/extensions/{ExtensionName}?api-version={ArmApiVersions.Compute}");

    private LoginExtensionObservation Observe(ArmHttpResponse response)
    {
        var state = response.ReadOperationStatus()?.ToUpperInvariant() switch
        {
            "SUCCEEDED" => LoginExtensionState.Succeeded,
            "FAILED" or "CANCELED" => LoginExtensionState.Failed,
            _ => LoginExtensionState.InProgress,
        };
        return new LoginExtensionObservation(
            state,
            timeProvider.GetUtcNow(),
            state == LoginExtensionState.Failed ? ReadStatusMessage(response.Body) : null);
    }

    // De melding van de eerste foutstatus, anders van de laatste status.
    private static string? ReadStatusMessage(string body)
    {
        using var document = JsonDocument.Parse(body);
        if (!document.RootElement.TryGetProperty("properties", out var properties)
            || !properties.TryGetProperty("instanceView", out var view)
            || !view.TryGetProperty("statuses", out var statuses)
            || statuses.ValueKind != JsonValueKind.Array)
        {
            return null;
        }

        string? message = null;
        foreach (var status in statuses.EnumerateArray())
        {
            if (status.TryGetProperty("message", out var text) && text.ValueKind == JsonValueKind.String)
            {
                message = text.GetString();
                if (status.TryGetProperty("level", out var level)
                    && string.Equals(level.GetString(), "Error", StringComparison.OrdinalIgnoreCase))
                {
                    break;
                }
            }
        }

        return message is { Length: > MaximumMessageLength }
            ? message[..MaximumMessageLength]
            : message;
    }

    private (AzureDeploymentScope Scope, string Vm) Resolve(Seat seat)
    {
        ArgumentNullException.ThrowIfNull(seat);
        var pool = seat.Resources.Pool ?? seat.Pool;
        if (!scopes.TryGetValue($"{pool.SubscriptionId}|{pool.Region}", out var scope))
        {
            throw new InvalidOperationException($"No deployment scope exists for '{pool.StableId}'.");
        }

        return (scope,
            $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/Microsoft.Compute/virtualMachines/{Uri.EscapeDataString(seat.Resources.VmName)}");
    }
}
