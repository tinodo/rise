using System.Globalization;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// Wanneer een geregistreerde sessionhost bruikbaar heet.
/// </summary>
public sealed record AzureAvdReadinessOptions
{
    /// <summary>
    /// Hoe oud de laatste hartslag hoogstens mag zijn; leeg (standaard) is geen
    /// eigen grens. RISE volgt de status die AVD meldt. In een proef keurde een
    /// grens van tien minuten hosts af die AVD nog Available noemde. Wanneer AVD
    /// een stille host als niet beschikbaar meldt, is niet gemeten.
    /// </summary>
    public TimeSpan? MaximumHeartbeatAge { get; init; }

    /// <summary>
    /// Waar als een host met status NeedsAssistance (alleen niet-fatale controles
    /// mislukt) meteen als gereed telt. Standaard moet de host Available zijn zonder
    /// een enkele mislukte controle; de waarneming meldt apart of hij bruikbaar is,
    /// en de hoststappen wachten daar eerst een instelbare tijd mee.
    /// </summary>
    public bool AcceptNeedsAssistance { get; init; }
}

/// <summary>
/// Leest de sessionhosts van de host pool van een examen via ARM en schrijft niets.
/// </summary>
public sealed class AzureAvdGateway : IAvdGateway
{
    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, Uri> sessionHostLists;
    private readonly IReadOnlyDictionary<string, AzureDeploymentScope> scopes;
    private readonly AzureAvdReadinessOptions options;
    private readonly TimeProvider timeProvider;

    /// <summary>
    /// Maakt de leeskoppeling.
    /// </summary>
    /// <param name="client">ARM-client.</param>
    /// <param name="hostPoolResourceIds">Per examen-ID de ARM-ID van zijn host pool.</param>
    /// <param name="scopes">De resourcegroepen van de VM's, per subscription en regio.</param>
    /// <param name="options">Wanneer een host bruikbaar heet.</param>
    /// <param name="timeProvider">Klok.</param>
    public AzureAvdGateway(
        ArmHttpClient client,
        IReadOnlyDictionary<string, string> hostPoolResourceIds,
        IEnumerable<AzureDeploymentScope> scopes,
        AzureAvdReadinessOptions? options = null,
        TimeProvider? timeProvider = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(hostPoolResourceIds);
        sessionHostLists = hostPoolResourceIds.ToDictionary(
            pair => pair.Key,
            pair => AvdHostPool.Parse(pair.Value).SessionHosts(),
            StringComparer.Ordinal);
        this.scopes = scopes
            ?.ToDictionary(
                scope => scope.StableId,
                StringComparer.Ordinal)
            ?? throw new ArgumentNullException(nameof(scopes));
        this.options = options ?? new AzureAvdReadinessOptions();
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public async Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        AvdObservationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.Seats.Count == 0)
        {
            return new PortCallResult<IReadOnlyList<AvdObservation>>(true, []);
        }

        if (!sessionHostLists.TryGetValue(request.ExamId, out var list))
        {
            throw new InvalidOperationException(
                $"No host pool is configured for exam '{request.ExamId}'.");
        }

        var wanted = request.Seats
            .DistinctBy(seat => seat.Resources.VmName, StringComparer.Ordinal)
            .Select(seat => new WantedHost(
                seat.Resources.VmName,
                seat.Resources.ComputerName,
                VirtualMachineId(seat)))
            .ToArray();
        var pages = await client
            .GetPagesAsync(list, cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        var costs = pages
            .Select(_ => new GovernorCallCost(GovernorCallKind.ArmRead, 1))
            .ToArray();
        var failure = pages.LastOrDefault(page => !page.Succeeded);
        if (failure is not null)
        {
            return Failure<IReadOnlyList<AvdObservation>>(failure, costs);
        }

        var observedAt = timeProvider.GetUtcNow();
        var hosts = pages.SelectMany(ParseSessionHosts).ToArray();
        var observations = wanted
            .Select(vm => (vm.VmName, Host: Match(hosts, vm)))
            .Where(match => match.Host is not null)
            .Select(match => Observe(match.VmName, match.Host!, observedAt))
            .OrderBy(observation => observation.VmName, StringComparer.Ordinal)
            .ToArray();
        var last = pages[^1];
        return new PortCallResult<IReadOnlyList<AvdObservation>>(
            true,
            observations,
            remainingArmReadCalls: last.RemainingArmReadCalls,
            remainingArmWriteCalls: last.RemainingArmWriteCalls,
            remainingArmDeleteCalls: last.RemainingArmDeleteCalls,
            remainingResourceCalls: last.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls: last.RemainingArmGlobalWriteCallCount,
            callCosts: costs);
    }

    private string VirtualMachineId(Seat seat)
    {
        var key = $"{seat.Pool.SubscriptionId}|{seat.Pool.Region}";
        var scope = scopes.TryGetValue(key, out var found)
            ? found
            : throw new InvalidOperationException(
                $"No resource-group scope is configured for '{key}'.");
        return $"/subscriptions/{scope.SubscriptionId}/resourceGroups/{scope.ResourceGroupName}/providers/Microsoft.Compute/virtualMachines/{seat.Resources.VmName}";
    }

    private static IEnumerable<SessionHost> ParseSessionHosts(ArmHttpResponse response)
    {
        using var document = JsonDocument.Parse(response.Body);
        if (!document.RootElement.TryGetProperty("value", out var values))
        {
            throw new InvalidDataException(
                "The session host list response does not contain a value array.");
        }

        foreach (var item in values.EnumerateArray())
        {
            var id = Text(item, "id")
                ?? throw new InvalidDataException("A session host has no ID.");
            var name = Text(item, "name")
                ?? throw new InvalidDataException("A session host has no name.");
            // The name is <host pool>/<computer name>, sometimes with a domain suffix.
            var computerName = name.Split('/')[^1].Split('.')[0];
            var properties = item.TryGetProperty("properties", out var value)
                ? value
                : default;
            yield return new SessionHost(
                id,
                computerName,
                Text(properties, "resourceId"),
                Text(properties, "status") ?? string.Empty,
                FailedChecks(properties),
                Boolean(properties, "allowNewSession"),
                Time(properties, "lastHeartBeat"),
                Number(properties, "sessions"));
        }
    }

    private static SessionHost? Match(
        IReadOnlyCollection<SessionHost> hosts,
        WantedHost wanted)
    {
        // A host that names a VM is judged by that VM only; the computer name
        // counts when the agent has not reported a VM yet.
        return hosts
            .Where(host => host.VirtualMachineId is null
                ? Is(host.ComputerName, wanted.ComputerName)
                : Is(host.VirtualMachineId, wanted.VirtualMachineId))
            .OrderByDescending(host => host.VirtualMachineId is not null)
            .ThenByDescending(host => host.LastHeartbeat)
            .FirstOrDefault();
    }

    private AvdObservation Observe(
        string vmName,
        SessionHost host,
        DateTimeOffset observedAt)
    {
        var healthy = options.AcceptNeedsAssistance
            ? Is(host.Status, "Available") || Is(host.Status, "NeedsAssistance")
            : Is(host.Status, "Available") && host.FailedChecks is null;
        var alive = options.MaximumHeartbeatAge is not { } limit
            || (host.LastHeartbeat is { } beat && observedAt - beat <= limit);
        return new AvdObservation(
            vmName,
            healthy && alive,
            host.AllowNewSession is not null,
            observedAt,
            host.Id,
            !host.AllowNewSession,
            host.LastHeartbeat,
            (Is(host.Status, "Available") || Is(host.Status, "NeedsAssistance")) && alive,
            host.Status,
            host.FailedChecks,
            host.Sessions);
    }

    // The names of the failed checks, or null when none failed.
    private static string? FailedChecks(JsonElement properties)
    {
        if (properties.ValueKind != JsonValueKind.Object
            || !properties.TryGetProperty("sessionHostHealthCheckResults", out var checks)
            || checks.ValueKind != JsonValueKind.Array)
        {
            return null;
        }

        var failed = checks.EnumerateArray()
            .Where(check => Is(Text(check, "healthCheckResult"), "HealthCheckFailed"))
            .Select(check => Text(check, "healthCheckName") ?? "UnnamedCheck")
            .Distinct(StringComparer.Ordinal)
            .Order(StringComparer.Ordinal)
            .ToArray();
        return failed.Length == 0 ? null : string.Join(",", failed);
    }

    private static string? Text(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object
        && element.TryGetProperty(name, out var value)
        && value.ValueKind == JsonValueKind.String
        && value.GetString() is { Length: > 0 } text
            ? text
            : null;

    private static bool? Boolean(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object
        && element.TryGetProperty(name, out var value)
        && value.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? value.GetBoolean()
            : null;

    private static int? Number(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object
        && element.TryGetProperty(name, out var value)
        && value.ValueKind == JsonValueKind.Number
        && value.TryGetInt32(out var number)
            ? number
            : null;

    private static DateTimeOffset? Time(JsonElement element, string name) =>
        DateTimeOffset.TryParse(
            Text(element, name),
            CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
            out var time)
            ? time
            : null;

    private static bool Is(string? left, string right) =>
        string.Equals(left, right, StringComparison.OrdinalIgnoreCase);

    private static PortCallResult<T> Failure<T>(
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
            remainingResourceCalls: response.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls: response.RemainingArmGlobalWriteCallCount,
            callCosts: costs);

    private sealed record WantedHost(
        string VmName,
        string ComputerName,
        string VirtualMachineId);

    private sealed record SessionHost(
        string Id,
        string ComputerName,
        string? VirtualMachineId,
        string Status,
        string? FailedChecks,
        bool? AllowNewSession,
        DateTimeOffset? LastHeartbeat,
        int? Sessions);
}
