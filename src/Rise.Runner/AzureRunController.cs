using System.Globalization;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Rise.Azure;
using Rise.Core;

namespace Rise.Runner;

public sealed class AzureRunController
{
    private static readonly JsonSerializerOptions JsonOptions =
        new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        };

    private readonly ArmHttpClient client;
    private readonly RunConfiguration config;
    private readonly AzureSkuProfileStore profiles;
    private readonly Func<TimeSpan, CancellationToken, Task> delay;
    private readonly Action<string>? phaseSink;
    private readonly List<AzureDeploymentScope> scopes = [];
    private readonly List<Uri> policyAssignments = [];

    public AzureRunController(
        ArmHttpClient client,
        RunConfiguration config,
        AzureSkuProfileStore profiles,
        Func<TimeSpan, CancellationToken, Task>? delay = null,
        TimeProvider? timeProvider = null,
        Action<string>? phaseSink = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        this.config = config
            ?? throw new ArgumentNullException(nameof(config));
        this.profiles = profiles
            ?? throw new ArgumentNullException(nameof(profiles));
        this.delay = delay ?? Task.Delay;
        this.phaseSink = phaseSink;
        _ = timeProvider;
    }

    public IReadOnlyList<AzureDeploymentScope> Scopes => scopes;

    public async Task ProvisionAsync(
        CancellationToken cancellationToken)
    {
        foreach (var pool in config.Pools
            .OrderBy(pool => pool.Region, StringComparer.Ordinal))
        {
            if (scopes.Any(scope =>
                scope.Region.Equals(
                    pool.Region,
                    StringComparison.OrdinalIgnoreCase)))
            {
                continue;
            }

            var region = pool.Region.Trim().ToLowerInvariant();
            var suffix = StableSuffix(
                $"{config.ExamName}|{config.SubscriptionId}|{region}");
            var resourceGroupName =
                $"{config.ResourceGroupPrefix}{suffix}";
            if (resourceGroupName.Length > 90)
            {
                throw new RunnerSafetyException(
                    "ResourceGroupName",
                    "De gegenereerde resource group-naam is te lang.");
            }

            var vnetName = $"rise-vnet-{suffix}";
            var subnetResourceId = ArmResourceId.RequireRelative(
                $"/subscriptions/{config.SubscriptionId}/resourceGroups/{resourceGroupName}/providers/Microsoft.Network/virtualNetworks/{vnetName}/subnets/rise-subnet");
            var scope = new AzureDeploymentScope(
                config.SubscriptionId,
                region,
                resourceGroupName,
                subnetResourceId,
                config.ExamName,
                config.DeleteAfter,
                config.Owner);
            scopes.Add(scope);
            await CreateResourceGroupAsync(
                region,
                resourceGroupName,
                cancellationToken).ConfigureAwait(false);
            await CreateNetworkAsync(
                scope,
                vnetName,
                cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task ActivatePolicyFaultAsync(
        RunnerFault fault,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(fault);
        if (fault.Kind != RunnerFaultKind.PolicyDeny)
        {
            return;
        }

        var scope = scopes.Single(item =>
            item.Region.Equals(
                fault.Region,
                StringComparison.OrdinalIgnoreCase));
        var assignmentUri = new Uri(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/Microsoft.Authorization/policyAssignments/rise-policy-deny?api-version={ArmApiVersions.PolicyAssignments}"));
        var allowedRegions = config.Pools
            .Select(pool => pool.Region)
            .Where(region => !region.Equals(
                fault.Region,
                StringComparison.OrdinalIgnoreCase))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(region => region, StringComparer.Ordinal)
            .ToArray();
        if (allowedRegions.Length == 0)
        {
            allowedRegions =
            [
                fault.Region.Equals(
                    "swedencentral",
                    StringComparison.OrdinalIgnoreCase)
                    ? "westeurope"
                    : "swedencentral",
            ];
        }

        var body = new
        {
            properties = new
            {
                displayName =
                    $"RISE proof policy deny {fault.Region}",
                policyDefinitionId = ArmResourceId.RequireRelative(
                    "/providers/Microsoft.Authorization/policyDefinitions/e56962a6-4747-49cd-b67b-bf8b01975c4c",
                    "policyDefinitionId"),
                parameters = new
                {
                    listOfAllowedLocations = new
                    {
                        value = allowedRegions,
                    },
                },
                enforcementMode = "Default",
            },
        };
        policyAssignments.Add(assignmentUri);
        var assignment = await client
            .SendAsync(
                HttpMethod.Put,
                assignmentUri,
                JsonSerializer.Serialize(body, JsonOptions),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        await RequireSuccessAsync(
            assignment,
            "policy-toewijzing",
            assignmentUri,
            cancellationToken).ConfigureAwait(false);

        for (var attempt = 1; attempt <= 20; attempt++)
        {
            var probeName = $"rise-policy-check-{attempt:D2}";
            var probeUri = VirtualNetworkUri(
                scope,
                probeName);
            var probe = await client
                .SendAsync(
                    HttpMethod.Put,
                    probeUri,
                    JsonSerializer.Serialize(
                        new
                        {
                            location = scope.Region,
                            properties = new
                            {
                                addressSpace = new
                                {
                                    addressPrefixes =
                                        new[] { "10.99.0.0/16" },
                                },
                            },
                        },
                        JsonOptions),
                    cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            if (!probe.Succeeded
                && probe.ReadErrorCode()?.Equals(
                    "RequestDisallowedByPolicy",
                    StringComparison.Ordinal) == true)
            {
                return;
            }

            await RequireSuccessAsync(
                probe,
                "policy-activatieproef",
                probeUri,
                cancellationToken).ConfigureAwait(false);
            var delete = await client
                .SendAsync(
                    HttpMethod.Delete,
                    probeUri,
                    cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            await RequireDeleteAsync(
                delete,
                probeUri,
                cancellationToken).ConfigureAwait(false);
            await delay(
                TimeSpan.FromSeconds(5),
                cancellationToken).ConfigureAwait(false);
        }

        throw new RunnerSafetyException(
            "PolicyFaultActivation",
            "De policy-weigering werd niet binnen 20 proeven actief.");
    }

    public async Task RemovePolicyAssignmentsAsync(
        CancellationToken cancellationToken)
    {
        foreach (var assignment in policyAssignments
            .OrderBy(uri => uri.AbsoluteUri, StringComparer.Ordinal)
            .ToArray())
        {
            var result = await client
                .SendAsync(
                    HttpMethod.Delete,
                    assignment,
                    cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            if (result.StatusCode != HttpStatusCode.NotFound)
            {
                await RequireDeleteAsync(
                    result,
                    assignment,
                    cancellationToken).ConfigureAwait(false);
            }
        }
    }

    private async Task CreateResourceGroupAsync(
        string region,
        string name,
        CancellationToken cancellationToken)
    {
        var uri = new Uri(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(config.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(name)}?api-version={ArmApiVersions.Resources}"));
        var body = new
        {
            location = region,
            tags = ResourceTags(),
        };
        var response = await client
            .SendAsync(
                HttpMethod.Put,
                uri,
                JsonSerializer.Serialize(body, JsonOptions),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        await RequireSuccessAsync(
            response,
            "resource group",
            uri,
            cancellationToken).ConfigureAwait(false);
        phaseSink?.Invoke(
            $"Resource group gemaakt: {region}/{name}.");
    }

    private async Task CreateNetworkAsync(
        AzureDeploymentScope scope,
        string vnetName,
        CancellationToken cancellationToken)
    {
        var uri = VirtualNetworkUri(scope, vnetName);
        var body = new
        {
            location = scope.Region,
            tags = ResourceTags(),
            properties = new
            {
                addressSpace = new
                {
                    addressPrefixes = new[] { "10.0.0.0/16" },
                },
                subnets = new[]
                {
                    new
                    {
                        name = "rise-subnet",
                        properties = new
                        {
                            addressPrefix = "10.0.0.0/24",
                        },
                    },
                },
            },
        };
        var response = await client
            .SendAsync(
                HttpMethod.Put,
                uri,
                JsonSerializer.Serialize(body, JsonOptions),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        await RequireSuccessAsync(
            response,
            "virtual network",
            uri,
            cancellationToken).ConfigureAwait(false);
        phaseSink?.Invoke(
            $"VNet gemaakt: {scope.Region}/{vnetName}.");
    }

    private Dictionary<string, string> ResourceTags() =>
        RunnerSafetyPolicy
            .RequiredTags(config)
            .ToDictionary(
                pair => pair.Key,
                pair => pair.Value,
                StringComparer.Ordinal);

    private async Task RequireSuccessAsync(
        ArmHttpResponse response,
        string operation,
        Uri resourceUri,
        CancellationToken cancellationToken)
    {
        if (!response.Succeeded)
        {
            throw new InvalidOperationException(
                $"Azure {operation} mislukte ({response.StatusCodeNumber}, {response.ReadErrorCode()}): {response.ReadErrorMessage()}");
        }

        if (response.OperationUri is { } operationUri)
        {
            phaseSink?.Invoke(
                $"{operation} {resourceUri.AbsolutePath}: bewerking afwachten.");
            var completed = await client
                .WaitForCompletionAsync(
                    operationUri,
                    TimeSpan.FromMinutes(10),
                    cancellationToken,
                    resourceUri: resourceUri,
                    initialRetryAfter: response.RetryAfter)
                .ConfigureAwait(false);
            if (!completed.Succeeded
                || completed.ReadOperationStatus()?.Equals(
                    "Failed",
                    StringComparison.OrdinalIgnoreCase) == true
                || completed.ReadOperationStatus()?.Equals(
                    "Canceled",
                    StringComparison.OrdinalIgnoreCase) == true)
            {
                throw new InvalidOperationException(
                    $"Azure {operation} eindigde niet succesvol ({completed.StatusCodeNumber}, {completed.ReadErrorCode()}).");
            }
        }
    }

    private async Task RequireDeleteAsync(
        ArmHttpResponse response,
        Uri resourceUri,
        CancellationToken cancellationToken)
    {
        if (!response.Succeeded
            && response.StatusCode != HttpStatusCode.NotFound)
        {
            throw new InvalidOperationException(
                $"Azure-delete mislukte ({response.StatusCodeNumber}, {response.ReadErrorCode()}): {response.ReadErrorMessage()}");
        }

        if (response.OperationUri is { } operationUri)
        {
            var completed = await client
                .WaitForCompletionAsync(
                    operationUri,
                    TimeSpan.FromMinutes(10),
                    cancellationToken,
                    HttpStatusCode.NotFound,
                    resourceUri: resourceUri,
                    initialRetryAfter: response.RetryAfter)
                .ConfigureAwait(false);
            if (!completed.Succeeded
                && completed.StatusCode != HttpStatusCode.NotFound)
            {
                throw new InvalidOperationException(
                    $"Azure-delete eindigde niet succesvol ({completed.StatusCodeNumber}, {completed.ReadErrorCode()}).");
            }
        }
    }

    private static Uri VirtualNetworkUri(
        AzureDeploymentScope scope,
        string vnetName) =>
        new(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/Microsoft.Network/virtualNetworks/{Uri.EscapeDataString(vnetName)}?api-version={ArmApiVersions.Network}"));

    private static string StableSuffix(string value)
    {
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(value));
        return Convert.ToHexString(hash.AsSpan(0, 8))
            .ToLowerInvariant();
    }
}
