using System.Globalization;
using System.Net;
using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

public sealed record RunCommandDiagnostic(
    string VmName,
    int Attempt,
    DateTimeOffset ObservedAtUtc,
    string ProvisioningState,
    string ExecutionState,
    int? ExitCode,
    string Output,
    string Error,
    bool Succeeded,
    string Reason);

public sealed class RunCommandProbe : IProbeGateway
{
    private const int MaximumOutputBytes = 4_096;
    private const string ProbeVersion = "v1";
    private static readonly JsonSerializerOptions JsonOptions =
        new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        };

    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, AzureDeploymentScope>
        scopes;
    private readonly bool enabled;
    private readonly TimeProvider timeProvider;
    private readonly Action<string>? outputSink;
    private readonly Action<RunCommandDiagnostic>? diagnosticSink;
    private readonly ConcurrentDictionary<string, RunCommandDiagnostic>
        diagnostics = new(StringComparer.Ordinal);

    public RunCommandProbe(
        ArmHttpClient client,
        IEnumerable<AzureDeploymentScope> scopes,
        bool enabled,
        TimeProvider? timeProvider = null,
        Action<string>? outputSink = null,
        Action<RunCommandDiagnostic>? diagnosticSink = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        this.scopes = scopes
            ?.ToDictionary(
                scope => scope.StableId,
                StringComparer.Ordinal)
            ?? throw new ArgumentNullException(nameof(scopes));
        this.enabled = enabled;
        this.timeProvider = timeProvider ?? TimeProvider.System;
        this.outputSink = outputSink;
        this.diagnosticSink = diagnosticSink;
    }

    public async Task<PortCallResult<IReadOnlyList<ProbeObservation>>>
        ObserveAsync(
            ProbeObservationRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var observed = new List<ProbeObservation>();
        var costs = new List<GovernorCallCost>();
        if (!enabled)
        {
            observed.AddRange(request.Seats
                .OrderBy(seat => seat.SeatNumber)
                .Select(seat => new ProbeObservation(
                    seat.Resources.VmName,
                    true,
                    timeProvider.GetUtcNow())));
            return new PortCallResult<
                IReadOnlyList<ProbeObservation>>(
                true,
                observed);
        }

        ArmHttpResponse? last = null;
        foreach (var seat in request.Seats
            .OrderBy(seat => seat.SeatNumber))
        {
            if (seat.State == SeatState.Creating
                && seat.OperationPhase
                    is SeatOperationPhase.BeforeCreate
                        or SeatOperationPhase.None)
            {
                observed.Add(new ProbeObservation(
                    seat.Resources.VmName,
                    false,
                    timeProvider.GetUtcNow()));
                continue;
            }

            var uri = RunCommandUri(seat);
            var readUri = RunCommandGetUri(seat);
            last = await client
                .SendAsync(
                    HttpMethod.Get,
                    readUri,
                    cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            AddReadCosts(costs);
            if (last.StatusCode == HttpStatusCode.NotFound)
            {
                PublishDiagnostic(
                    seat,
                    new RunCommandDiagnostic(
                        seat.Resources.VmName,
                        seat.Resources.Attempt,
                        timeProvider.GetUtcNow(),
                        "NotFound",
                        "NotStarted",
                        null,
                        string.Empty,
                        string.Empty,
                        false,
                        "probe nog niet gestart"));
                last = await client
                    .SendAsync(
                        HttpMethod.Put,
                        uri,
                        JsonSerializer.Serialize(
                            CreateBody(
                                Resolve(seat.Pool).Region),
                            JsonOptions),
                        cancellationToken: cancellationToken)
                    .ConfigureAwait(false);
                AddWriteCosts(costs);
                if (last.StatusCode == HttpStatusCode.NotFound)
                {
                    PublishDiagnostic(
                        seat,
                        new RunCommandDiagnostic(
                            seat.Resources.VmName,
                            seat.Resources.Attempt,
                            timeProvider.GetUtcNow(),
                            "NotFound",
                            "PutNotFound",
                            null,
                            string.Empty,
                            last.ReadErrorMessage()
                                ?? string.Empty,
                            false,
                            "VM is nog niet beschikbaar voor Run Command"));
                    observed.Add(new ProbeObservation(
                        seat.Resources.VmName,
                        false,
                        timeProvider.GetUtcNow()));
                    continue;
                }

                if (!last.Succeeded)
                {
                    return Failure(last, costs);
                }

                observed.Add(new ProbeObservation(
                    seat.Resources.VmName,
                    false,
                    timeProvider.GetUtcNow()));
                PublishDiagnostic(
                    seat,
                    new RunCommandDiagnostic(
                        seat.Resources.VmName,
                        seat.Resources.Attempt,
                        timeProvider.GetUtcNow(),
                        "Accepted",
                        "Started",
                        null,
                        string.Empty,
                        string.Empty,
                        false,
                        "probe gestart; wacht op uitkomst"));
                continue;
            }

            if (!last.Succeeded)
            {
                return Failure(last, costs);
            }

            var outcome = ReadOutcome(last.Body);
            var diagnostic = new RunCommandDiagnostic(
                seat.Resources.VmName,
                seat.Resources.Attempt,
                timeProvider.GetUtcNow(),
                outcome.ProvisioningState,
                outcome.ExecutionState,
                outcome.ExitCode,
                outcome.Output,
                outcome.Error,
                outcome.Succeeded,
                outcome.Succeeded
                    ? "geldig probebewijs"
                    : outcome.Completed
                        ? "probe voltooid zonder geldig markerbewijs"
                        : "wacht op probe-uitkomst");
            PublishDiagnostic(
                seat,
                diagnostic);
            outputSink?.Invoke(
                $"{seat.Resources.VmName}:{outcome.Output}");
            if (!outcome.Completed || !outcome.Succeeded)
            {
                observed.Add(new ProbeObservation(
                    seat.Resources.VmName,
                    false,
                    timeProvider.GetUtcNow()));
                continue;
            }

            observed.Add(new ProbeObservation(
                seat.Resources.VmName,
                true,
                timeProvider.GetUtcNow()));
        }

        return new PortCallResult<IReadOnlyList<ProbeObservation>>(
            true,
            observed
                .OrderBy(
                    observation => observation.VmName,
                    StringComparer.Ordinal)
                .ToArray(),
            remainingArmReadCalls: last?.RemainingArmReadCalls,
            remainingArmWriteCalls: last?.RemainingArmWriteCalls,
            remainingArmDeleteCalls: last?.RemainingArmDeleteCalls,
            remainingResourceCalls:
                last?.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                last?.RemainingArmGlobalWriteCallCount,
            callCosts: costs);
    }

    public RunCommandDiagnostic? GetDiagnostic(string vmName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(vmName);
        return diagnostics.GetValueOrDefault(vmName.Trim());
    }

    private Uri RunCommandUri(Seat seat)
    {
        var scope = Resolve(seat.Pool);
        var name =
            $"rise-probe-{ProbeVersion}-{seat.Resources.Attempt}";
        return new Uri(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/Microsoft.Compute/virtualMachines/{Uri.EscapeDataString(seat.Resources.VmName)}/runCommands/{Uri.EscapeDataString(name)}?api-version={ArmApiVersions.Compute}"));
    }

    private Uri RunCommandGetUri(Seat seat)
    {
        var uri = RunCommandUri(seat);
        return new Uri(
            $"{uri.AbsoluteUri}&$expand=instanceView");
    }

    private AzureDeploymentScope Resolve(PoolKey pool) =>
        scopes.TryGetValue(
            $"{pool.SubscriptionId}|{pool.Region}",
            out var scope)
            ? scope
            : throw new InvalidOperationException(
                $"No deployment scope exists for '{pool.StableId}'.");

    private static object CreateBody(string region) =>
        new
        {
            location = region,
            properties = new
            {
                asyncExecution = true,
                source = new
                {
                    script = "echo rise-probe-ok",
                },
                timeoutInSeconds = 30,
                treatFailureAsDeploymentFailure = true,
            },
        };

    private static ProbeOutcome ReadOutcome(string body)
    {
        using var document = JsonDocument.Parse(body);
        if (!document.RootElement.TryGetProperty(
            "properties",
            out var properties)
            || !properties.TryGetProperty(
                "instanceView",
                out var instanceView))
        {
            return new ProbeOutcome(
                false,
                false,
                string.Empty,
                ReadString(
                    properties,
                    "provisioningState"),
                string.Empty,
                null,
                string.Empty);
        }

        var provisioningState = ReadString(
            properties,
            "provisioningState");
        var executionState = ReadString(
            instanceView,
            "executionState");
        var rawOutput = ReadOutput(instanceView);
        var error = ReadOutputOrError(instanceView);
        var output = rawOutput;
        var bytes = Encoding.UTF8.GetBytes(output);
        if (bytes.Length > MaximumOutputBytes)
        {
            output = Encoding.UTF8.GetString(
                bytes.AsSpan(0, MaximumOutputBytes));
        }

        var completed = executionState.Equals(
            "Succeeded",
            StringComparison.OrdinalIgnoreCase)
            || executionState.Equals(
                "Failed",
                StringComparison.OrdinalIgnoreCase)
            || executionState.Equals(
                "Canceled",
                StringComparison.OrdinalIgnoreCase);
        var exitCode = instanceView.TryGetProperty(
            "exitCode",
            out var exitCodeValue)
            && exitCodeValue.ValueKind == JsonValueKind.Number
            ? exitCodeValue.GetInt32()
            : (int?)null;
        var succeeded = executionState.Equals(
            "Succeeded",
            StringComparison.OrdinalIgnoreCase)
            && exitCode == 0
            && rawOutput.Contains(
                "rise-probe-ok",
                StringComparison.Ordinal);
        return new ProbeOutcome(
            completed,
            succeeded,
            output,
            provisioningState,
            executionState,
            exitCode,
            error);
    }

    private static string ReadOutput(JsonElement instanceView)
    {
        if (!instanceView.TryGetProperty(
            "output",
            out var output))
        {
            return string.Empty;
        }

        if (output.ValueKind == JsonValueKind.String)
        {
            return output.GetString() ?? string.Empty;
        }

        if (output.ValueKind != JsonValueKind.Array)
        {
            return string.Empty;
        }

        return string.Concat(
            output.EnumerateArray()
                .Select(item =>
                    item.ValueKind == JsonValueKind.String
                        ? item.GetString()
                        : item.TryGetProperty(
                            "message",
                            out var message)
                            && message.ValueKind
                                == JsonValueKind.String
                            ? message.GetString()
                            : null)
                .Where(value => value is not null));
    }

    private static string ReadOutputOrError(
        JsonElement instanceView)
    {
        if (!instanceView.TryGetProperty(
            "error",
            out var error))
        {
            return string.Empty;
        }

        if (error.ValueKind == JsonValueKind.String)
        {
            return error.GetString() ?? string.Empty;
        }

        if (error.ValueKind == JsonValueKind.Array)
        {
            return string.Concat(
                error.EnumerateArray()
                    .Select(item =>
                        item.ValueKind
                            == JsonValueKind.String
                            ? item.GetString()
                            : item.ToString()));
        }

        return error.GetRawText();
    }

    private static string ReadString(
        JsonElement element,
        string name) =>
        element.TryGetProperty(name, out var value)
        && value.ValueKind == JsonValueKind.String
            ? value.GetString() ?? string.Empty
            : string.Empty;

    private static PortCallResult<
        IReadOnlyList<ProbeObservation>> Failure(
            ArmHttpResponse response,
            IEnumerable<GovernorCallCost> costs) =>
        new(
            false,
            azureErrorCode: response.ReadErrorCode(),
            azureErrorMessage: response.ReadErrorMessage(),
            httpStatus: response.StatusCodeNumber,
            retryAfter: response.RetryAfter,
            remainingArmReadCalls: response.RemainingArmReadCalls,
            remainingArmWriteCalls: response.RemainingArmWriteCalls,
            remainingArmDeleteCalls: response.RemainingArmDeleteCalls,
            remainingResourceCalls:
                response.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                response.RemainingArmGlobalWriteCallCount,
            callCosts: costs);

    private static void AddReadCosts(
        ICollection<GovernorCallCost> costs)
    {
        costs.Add(new GovernorCallCost(
            GovernorCallKind.ArmRead,
            1));
    }

    private static void AddWriteCosts(
        ICollection<GovernorCallCost> costs)
    {
        costs.Add(new GovernorCallCost(
            GovernorCallKind.ArmWrite,
            1));
        costs.Add(new GovernorCallCost(
            GovernorCallKind.ComputeUpdateVm,
            1));
    }

    private void PublishDiagnostic(
        Seat seat,
        RunCommandDiagnostic diagnostic)
    {
        diagnostics[
            seat.Resources.VmName] = diagnostic;
        diagnosticSink?.Invoke(diagnostic);
    }

    private sealed record ProbeOutcome(
        bool Completed,
        bool Succeeded,
        string Output,
        string ProvisioningState,
        string ExecutionState,
        int? ExitCode,
        string Error);
}

public sealed class DisabledAvdGateway : IAvdGateway
{
    public Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        AvdObservationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        return Task.FromResult<
            PortCallResult<IReadOnlyList<AvdObservation>>>(
            new PortCallResult<
                IReadOnlyList<AvdObservation>>(
                true,
                []));
    }
}

/// <summary>
/// RISE verwijdert zelf geen Entra-apparaten; een persoon doet dat.
/// </summary>
public sealed class DisabledIdentityGateway : IIdentityGateway
{
    private readonly TimeProvider timeProvider;

    public DisabledIdentityGateway(
        TimeProvider? timeProvider = null)
    {
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public bool RemovesDevices => false;

    public Task<PortCallResult<bool>> DeleteAsync(
        DeleteIdentityRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        return Task.FromResult(
            new PortCallResult<bool>(
                false,
                azureErrorCode: "EntraDeviceRemovalNotAvailable",
                azureErrorMessage:
                    "RISE verwijdert geen Entra-apparaten; een persoon doet dat."));
    }

    public Task<PortCallResult<IReadOnlyList<IdentityObservation>>>
        ObserveAsync(
            ObserveIdentityRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var now = timeProvider.GetUtcNow();
        return Task.FromResult<
            PortCallResult<IReadOnlyList<IdentityObservation>>>(
            new(
                true,
                request.Resources
                    .OrderBy(resources =>
                        resources.Attempt)
                    .ThenBy(
                        resources => resources.VmName,
                        StringComparer.Ordinal)
                    .Select(resources =>
                        new IdentityObservation(
                            resources.VmName,
                            false,
                            now))
                    .ToArray()));
    }
}
