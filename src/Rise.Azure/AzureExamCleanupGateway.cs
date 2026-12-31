using System.Net;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Cleanup;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>Een resourcegroep waarin een examen VM's mag hebben.</summary>
public sealed record ExamCleanupScope(string SubscriptionId, string ResourceGroup);

/// <summary>
/// Leest en verwijdert de resources van een examen. Verwijdert alleen VM's, netwerkkaarten
/// en schijven in de opgegeven resourcegroepen, nooit een resourcegroep. Herhaalt zelf niets.
/// </summary>
public sealed class AzureExamCleanupGateway : IExamCleanupGateway
{
    private static readonly TimeSpan DeleteTimeout = TimeSpan.FromMinutes(10);

    private static readonly ExamResourceKind[] Kinds = Enum.GetValues<ExamResourceKind>();

    private readonly ArmHttpClient client;
    private readonly IReadOnlyList<ExamCleanupScope> scopes;
    private readonly IReadOnlyDictionary<string, AvdHostPool> hostPools;

    public AzureExamCleanupGateway(
        ArmHttpClient client,
        IEnumerable<ExamCleanupScope> scopes,
        IReadOnlyDictionary<string, string> hostPoolResourceIds)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(scopes);
        ArgumentNullException.ThrowIfNull(hostPoolResourceIds);
        this.scopes = scopes
            .DistinctBy(scope => $"{scope.SubscriptionId}/{scope.ResourceGroup}".ToUpperInvariant())
            .ToArray();
        hostPools = hostPoolResourceIds.ToDictionary(
            pair => pair.Key,
            pair => AvdHostPool.Parse(pair.Value),
            StringComparer.Ordinal);
    }

    public async Task<PortCallResult<ExamInventory>> ListAsync(
        string examId,
        CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (!hostPools.TryGetValue(examId, out var hostPool))
        {
            throw new InvalidOperationException("No host pool is configured for this exam.");
        }

        var costs = new List<GovernorCallCost>();
        var resources = new List<ListedExamResource>();
        foreach (var scope in scopes)
        {
            foreach (var kind in Kinds)
            {
                var pages = await PagesAsync(Collection(scope, kind), costs, cancellationToken)
                    .ConfigureAwait(false);
                if (pages.LastOrDefault(page => !page.Succeeded) is { } failure)
                {
                    if (failure.StatusCode == HttpStatusCode.NotFound
                        && string.Equals(
                            failure.ReadErrorCode(),
                            "ResourceGroupNotFound",
                            StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }

                    return Failure<ExamInventory>(failure, costs);
                }

                resources.AddRange(pages.SelectMany(Items).Select(item => Resource(kind, item)));
            }
        }

        var hostPages = await PagesAsync(hostPool.SessionHosts(), costs, cancellationToken)
            .ConfigureAwait(false);
        var hostFailure = hostPages.LastOrDefault(page => !page.Succeeded);
        if (hostFailure is not null && hostFailure.StatusCode != HttpStatusCode.NotFound)
        {
            return Failure<ExamInventory>(hostFailure, costs);
        }

        var sessionHosts = hostFailure is null
            ? hostPages.SelectMany(Items).Select(SessionHost).ToArray()
            : [];
        return new PortCallResult<ExamInventory>(
            true,
            new ExamInventory(resources, sessionHosts, hostFailure is null),
            callCosts: costs);
    }

    public async Task<PortCallResult<bool>> DeleteAsync(
        ListedExamResource resource,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(resource);
        var uri = Deletion(resource);
        var calls = new ArmCalls(client);
        var response = await calls.SendAsync(
                HttpMethod.Delete,
                uri,
                resource.Kind == ExamResourceKind.NetworkInterface
                    ? GovernorCallKind.NetworkWriteOrDelete
                    : GovernorCallKind.ComputeDeleteVm,
                cancellationToken)
            .ConfigureAwait(false);
        calls.AddCost(GovernorCallKind.ArmDelete);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return calls.Success(true);
        }

        if (!response.Succeeded)
        {
            return calls.Failure<bool>();
        }

        if (response.OperationUri is not { } operation)
        {
            return calls.Success(true);
        }

        ArmHttpResponse done;
        try
        {
            done = await client
                .WaitForCompletionAsync(
                    operation,
                    DeleteTimeout,
                    cancellationToken,
                    HttpStatusCode.NotFound,
                    _ => calls.AddCost(GovernorCallKind.ArmRead),
                    uri,
                    response.RetryAfter)
                .ConfigureAwait(false);
        }
        catch (TimeoutException exception)
        {
            return calls.Failure<bool>("DeleteTimeout", exception.Message);
        }

        var status = done.ReadOperationStatus();
        if (done.StatusCode != HttpStatusCode.NotFound
            && (!done.Succeeded
                || string.Equals(status, "Failed", StringComparison.OrdinalIgnoreCase)
                || string.Equals(status, "Canceled", StringComparison.OrdinalIgnoreCase)))
        {
            return calls.Failure<bool>(
                done.ReadErrorCode() ?? "DeleteFailed",
                done.ReadErrorMessage());
        }

        return calls.Success(true);
    }

    private static (string Provider, string Type, string ApiVersion) TypeOf(ExamResourceKind kind) =>
        kind switch
        {
            ExamResourceKind.VirtualMachine =>
                ("Microsoft.Compute", "virtualMachines", ArmApiVersions.Compute),
            ExamResourceKind.NetworkInterface =>
                ("Microsoft.Network", "networkInterfaces", ArmApiVersions.Network),
            ExamResourceKind.OsDisk =>
                ("Microsoft.Compute", "disks", ArmApiVersions.Disks),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };

    private static Uri Collection(ExamCleanupScope scope, ExamResourceKind kind)
    {
        var (provider, type, apiVersion) = TypeOf(kind);
        return new Uri(
            $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroup)}/providers/{provider}/{type}?api-version={apiVersion}");
    }

    // Only a VM, NIC or disk in one of the exam's resource groups can be deleted.
    private Uri Deletion(ListedExamResource resource)
    {
        var (provider, type, apiVersion) = TypeOf(resource.Kind);
        var parts = resource.Id.TrimStart('/').Split('/');
        if (parts.Length != 8
            || !AvdResourceId.Is(parts[0], "subscriptions")
            || !AvdResourceId.Is(parts[2], "resourceGroups")
            || !AvdResourceId.Is(parts[4], "providers")
            || !AvdResourceId.Is(parts[5], provider)
            || !AvdResourceId.Is(parts[6], type)
            || !AvdResourceId.IsName(parts[7])
            || !scopes.Any(scope => AvdResourceId.Is(scope.SubscriptionId, parts[1])
                && AvdResourceId.Is(scope.ResourceGroup, parts[3])))
        {
            throw new ArgumentException(
                "The resource is not a VM, NIC or disk in a resource group of this exam.",
                nameof(resource));
        }

        return new Uri(
            $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(parts[1])}/resourceGroups/{Uri.EscapeDataString(parts[3])}/providers/{provider}/{type}/{Uri.EscapeDataString(parts[7])}?api-version={apiVersion}");
    }

    private async Task<IReadOnlyList<ArmHttpResponse>> PagesAsync(
        Uri uri,
        List<GovernorCallCost> costs,
        CancellationToken cancellationToken)
    {
        var pages = await client
            .GetPagesAsync(uri, cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        costs.AddRange(pages.Select(_ => new GovernorCallCost(GovernorCallKind.ArmRead, 1)));
        return pages;
    }

    private static List<JsonElement> Items(ArmHttpResponse page)
    {
        using var document = JsonDocument.Parse(page.Body);
        var values = Child(document.RootElement, "value");
        if (values.ValueKind != JsonValueKind.Array)
        {
            throw new InvalidDataException("An ARM list response does not contain a value array.");
        }

        return values.EnumerateArray().Select(item => item.Clone()).ToList();
    }

    private static ListedExamResource Resource(ExamResourceKind kind, JsonElement item)
    {
        var id = Text(item, "id")
            ?? throw new InvalidDataException("A listed resource has no ID.");
        var name = Text(item, "name")
            ?? throw new InvalidDataException("A listed resource has no name.");
        var tags = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (Child(item, "tags") is { ValueKind: JsonValueKind.Object } values)
        {
            foreach (var tag in values.EnumerateObject())
            {
                tags[tag.Name] = tag.Value.ToString();
            }
        }

        var properties = Child(item, "properties");
        return kind switch
        {
            ExamResourceKind.VirtualMachine => new ListedExamResource(
                kind,
                id,
                name,
                tags,
                ComputerName: Text(Child(properties, "osProfile"), "computerName"),
                OsDiskId: Text(
                    Child(Child(Child(properties, "storageProfile"), "osDisk"), "managedDisk"),
                    "id")),
            ExamResourceKind.NetworkInterface => new ListedExamResource(
                kind,
                id,
                name,
                tags,
                AttachedToId: Text(Child(properties, "virtualMachine"), "id")),
            _ => new ListedExamResource(kind, id, name, tags, AttachedToId: Text(item, "managedBy")),
        };
    }

    private static ListedSessionHost SessionHost(JsonElement item)
    {
        var id = Text(item, "id")
            ?? throw new InvalidDataException("A session host has no ID.");
        var name = Text(item, "name")
            ?? throw new InvalidDataException("A session host has no name.");
        var properties = Child(item, "properties");
        return new ListedSessionHost(
            id,
            // The name is <host pool>/<computer name>, sometimes with a domain suffix.
            name.Split('/')[^1].Split('.')[0],
            Text(properties, "resourceId"),
            Child(properties, "sessions") is { ValueKind: JsonValueKind.Number } sessions
                ? sessions.GetInt32()
                : 0);
    }

    private static JsonElement Child(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value)
            ? value
            : default;

    private static string? Text(JsonElement element, string name) =>
        Child(element, name) is { ValueKind: JsonValueKind.String } value
            ? value.GetString()
            : null;

    private static PortCallResult<T> Failure<T>(
        ArmHttpResponse response,
        IEnumerable<GovernorCallCost> costs) =>
        new(
            false,
            azureErrorCode: response.ReadErrorCode(),
            azureErrorMessage: response.ReadErrorMessage(),
            httpStatus: response.StatusCodeNumber,
            retryAfter: response.RetryAfter,
            callCosts: costs);
}
