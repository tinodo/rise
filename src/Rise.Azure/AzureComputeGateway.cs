using System.Globalization;
using System.Net;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Selection;

namespace Rise.Azure;

public sealed class AzureComputeGateway :
    IComputeGateway,
    IResourceGroupCleanupGateway
{
    private static readonly TimeSpan OperationTimeout =
        TimeSpan.FromMinutes(10);

    private static readonly TimeSpan DeleteOperationTimeout =
        TimeSpan.FromMinutes(10);

    private static readonly TimeSpan ResourceGroupDeleteTimeout =
        TimeSpan.FromMinutes(20);

    private static readonly JsonSerializerOptions JsonOptions =
        new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        };

    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, AzureDeploymentScope> scopes;
    private readonly AzureSkuProfileStore profiles;
    private readonly OpenSshPublicKeyFactory keys;
    private readonly WindowsAdminPasswordFactory passwords;
    private readonly TimeProvider timeProvider;

    public AzureComputeGateway(
        ArmHttpClient client,
        IEnumerable<AzureDeploymentScope> scopes,
        AzureSkuProfileStore profiles,
        OpenSshPublicKeyFactory? keys = null,
        TimeProvider? timeProvider = null,
        WindowsAdminPasswordFactory? passwords = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        this.profiles = profiles
            ?? throw new ArgumentNullException(nameof(profiles));
        this.scopes = scopes
            ?.ToDictionary(
                scope => scope.StableId,
                StringComparer.Ordinal)
            ?? throw new ArgumentNullException(nameof(scopes));
        this.keys = keys ?? new OpenSshPublicKeyFactory();
        this.passwords = passwords
            ?? WindowsAdminPasswordFactory.CreateRandom();
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public async Task<PortCallResult<ComputeOperationResult>> CreateAsync(
        CreateSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var scope = Resolve(request.Seat.Pool);
        var costs = new List<GovernorCallCost>();
        var profile = profiles.Get(request.Seat.Pool);
        if (!profile.HasEntitlement || profile.Restricted)
        {
            throw new InvalidOperationException(
                $"The observed SKU profile for '{request.Seat.Pool.StableId}' is not entitled.");
        }

        if (profile.Zones.Count > 0
            && !profile.Zones.Contains(
                request.Seat.Pool.Zone,
                StringComparer.Ordinal))
        {
            throw new InvalidOperationException(
                $"Zone '{request.Seat.Pool.Zone}' is not present in the observed SKU profile.");
        }

        var nicUri = ResourceUri(
            scope,
            "Microsoft.Network",
            "networkInterfaces",
            request.Seat.Resources.NicName,
            ArmApiVersions.Network);
        var nicResponse = await client
            .SendAsync(
                HttpMethod.Put,
                nicUri,
                JsonSerializer.Serialize(
                    CreateNicBody(request.Seat, scope, profile),
                    JsonOptions),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        AddCosts(
            costs,
            GovernorCallKind.ArmWrite,
            GovernorCallKind.NetworkWriteOrDelete);
        if (!nicResponse.Succeeded)
        {
            return Failure<ComputeOperationResult>(
                nicResponse,
                costs);
        }

        var completedNic = await CompleteWriteAsync(
            nicResponse,
            costs,
            nicUri,
            cancellationToken).ConfigureAwait(false);
        if (!completedNic.Succeeded
            || completedNic.ReadOperationStatus()?.Equals(
                "Failed",
                StringComparison.OrdinalIgnoreCase) == true
            || completedNic.ReadOperationStatus()?.Equals(
                "Canceled",
                StringComparison.OrdinalIgnoreCase) == true)
        {
            return Failure<ComputeOperationResult>(
                completedNic,
                costs);
        }

        var vmUri = ResourceUri(
            scope,
            "Microsoft.Compute",
            "virtualMachines",
            request.Seat.Resources.VmName,
            ArmApiVersions.Compute);
        var vmResponse = await client
            .SendAsync(
                HttpMethod.Put,
                vmUri,
                JsonSerializer.Serialize(
                    scope.ExamVm is { } exam
                        ? CreateWindowsVmBody(
                            request.Seat,
                            scope,
                            exam,
                            profile)
                        : CreateVmBody(
                            request.Seat,
                            scope,
                            profile.SupportsGeneration2),
                    JsonOptions),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        AddCosts(
            costs,
            GovernorCallKind.ArmWrite,
            GovernorCallKind.ComputePutVm);
        if (!vmResponse.Succeeded)
        {
            return Failure<ComputeOperationResult>(
                vmResponse,
                costs);
        }

        var operation = vmResponse.OperationUri is { } operationUri
            ? new OperationReference(operationUri.AbsoluteUri)
            : null;
        if ((int)vmResponse.StatusCode is 201 or 202
            && operation is null)
        {
            throw new InvalidDataException(
                "Azure accepted the VM PUT without a polling reference.");
        }

        return new PortCallResult<ComputeOperationResult>(
            true,
            new ComputeOperationResult(
                operation,
                ParseVmObservation(
                    request.Seat.Resources.VmName,
                    vmResponse.Body)),
            remainingArmReadCalls:
                completedNic.RemainingArmReadCalls
                    ?? vmResponse.RemainingArmReadCalls,
            remainingArmWriteCalls: vmResponse.RemainingArmWriteCalls
                ?? nicResponse.RemainingArmWriteCalls,
            remainingArmDeleteCalls:
                vmResponse.RemainingArmDeleteCalls
                ?? nicResponse.RemainingArmDeleteCalls,
            remainingResourceCalls:
                vmResponse.ParsedRemainingResourceCalls.Count > 0
                    ? vmResponse.ParsedRemainingResourceCalls
                    : completedNic.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                vmResponse.RemainingArmGlobalWriteCallCount
                    ?? completedNic.RemainingArmGlobalWriteCallCount,
            callCosts: costs);
    }

    public async Task<PortCallResult<IReadOnlyList<VmObservation>>>
        ObserveAsync(
            ObserveVmsRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var scope = Resolve(
            request.SubscriptionId,
            request.Region);
        var pages = await client
            .GetPagesAsync(
                ListVirtualMachinesUri(scope),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        var costs = pages
            .SelectMany(_ =>
                new[]
                {
                    new GovernorCallCost(
                        GovernorCallKind.ArmRead,
                        1),
                    new GovernorCallCost(
                        GovernorCallKind.ComputeHighCostGet,
                        1),
                })
            .ToArray();
        var failure = pages.LastOrDefault(
            page => !page.Succeeded);
        if (failure is not null)
        {
            return Failure<IReadOnlyList<VmObservation>>(
                failure,
                costs);
        }

        var wanted = request.VmNames.ToHashSet(StringComparer.Ordinal);
        var observations = pages
            .SelectMany(ParseVmList)
            .Where(observation => wanted.Contains(observation.VmName))
            .OrderBy(
                observation => observation.VmName,
                StringComparer.Ordinal)
            .ToArray();
        var last = pages.Last();
        return new PortCallResult<IReadOnlyList<VmObservation>>(
            true,
            observations,
            remainingArmReadCalls: last.RemainingArmReadCalls,
            remainingArmWriteCalls: last.RemainingArmWriteCalls,
            remainingArmDeleteCalls: last.RemainingArmDeleteCalls,
            remainingResourceCalls:
                last.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                last.RemainingArmGlobalWriteCallCount,
            callCosts: costs);
    }

    public async Task<PortCallResult<VmObservation?>> ObserveOperationAsync(
        ObserveOperationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (!Uri.TryCreate(
            request.Operation.Value,
            UriKind.Absolute,
            out var operationUri))
        {
            throw new InvalidDataException(
                "The operation reference is not an absolute URI.");
        }

        var response = await client
            .PollOperationAsync(operationUri, cancellationToken)
            .ConfigureAwait(false);
        var costs = new[]
        {
            new GovernorCallCost(
                GovernorCallKind.ComputeOperationRead,
                1),
        };
        if (!response.Succeeded)
        {
            return Failure<VmObservation?>(response, costs);
        }

        var status = response.ReadOperationStatus();
        VmObservation? observation = null;
        if (status?.Equals(
            "Failed",
            StringComparison.OrdinalIgnoreCase) == true
            || status?.Equals(
                "Canceled",
                StringComparison.OrdinalIgnoreCase) == true)
        {
            observation = new VmObservation(
                request.Seat.Resources.VmName,
                provisioningState: status,
                error: new FailureSignal(
                    response.ReadErrorCode() ?? status,
                    response.StatusCodeNumber,
                    response.ReadErrorMessage(),
                    retryAfter: response.RetryAfter,
                    callKind:
                        GovernorCallKind.ComputeOperationRead),
                observedAtUtc: timeProvider.GetUtcNow());
        }

        return new PortCallResult<VmObservation?>(
            true,
            observation,
            remainingArmReadCalls: response.RemainingArmReadCalls,
            remainingArmWriteCalls: response.RemainingArmWriteCalls,
            remainingArmDeleteCalls: response.RemainingArmDeleteCalls,
            remainingResourceCalls:
                response.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                response.RemainingArmGlobalWriteCallCount,
            callCosts: costs);
    }

    public async Task<PortCallResult<bool>> DeleteSeatAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var scope = Resolve(request.Resources.Pool ?? request.Seat.Pool);
        var costs = new List<GovernorCallCost>();
        var resources = new[]
        {
            (
                Uri: ResourceUri(
                    scope,
                    "Microsoft.Compute",
                    "virtualMachines",
                    request.Resources.VmName,
                    ArmApiVersions.Compute),
                Cost: GovernorCallKind.ComputeDeleteVm),
            (
                Uri: ResourceUri(
                    scope,
                    "Microsoft.Network",
                    "networkInterfaces",
                    request.Resources.NicName,
                    ArmApiVersions.Network),
                Cost: GovernorCallKind.NetworkWriteOrDelete),
            (
                Uri: ResourceUri(
                    scope,
                    "Microsoft.Compute",
                    "disks",
                    request.Resources.OsDiskName,
                    ArmApiVersions.Disks),
                Cost: GovernorCallKind.ComputeDeleteVm),
        };
        ArmHttpResponse? last = null;
        foreach (var resource in resources)
        {
            last = await client
                .SendAsync(
                    HttpMethod.Delete,
                    resource.Uri,
                    cancellationToken: cancellationToken)
                .ConfigureAwait(false);
            AddCosts(
                costs,
                GovernorCallKind.ArmDelete,
                resource.Cost);
            if (last.StatusCode == HttpStatusCode.NotFound)
            {
                continue;
            }

            if (!last.Succeeded)
            {
                return Failure<bool>(last, costs);
            }

            last = await CompleteDeleteAsync(
                last,
                costs,
                cancellationToken,
                resource.Uri,
                DeleteOperationTimeout).ConfigureAwait(false);
            var status = last.ReadOperationStatus();
            if (last.StatusCode != HttpStatusCode.NotFound
                && (!last.Succeeded
                    || string.Equals(status, "Failed", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(status, "Canceled", StringComparison.OrdinalIgnoreCase)))
            {
                return Failure<bool>(last, costs);
            }
        }

        return new PortCallResult<bool>(
            true,
            true,
            remainingArmReadCalls: last?.RemainingArmReadCalls,
            remainingArmWriteCalls: last?.RemainingArmWriteCalls,
            remainingArmDeleteCalls: last?.RemainingArmDeleteCalls,
            remainingResourceCalls:
                last?.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                last?.RemainingArmGlobalWriteCallCount,
            callCosts: costs);
    }

    public async Task<PortCallResult<ComputeOperationResult>>
        DeleteResourceGroupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var scope = Resolve(request.Pool);
        if (!scope.ResourceGroupName.Equals(
            request.ResourceGroupName,
            StringComparison.Ordinal))
        {
            throw new InvalidOperationException(
                "The requested resource group does not belong to the pool scope.");
        }

        var tracked = await DeleteResourceGroupForCleanupAsync(
            request,
            cancellationToken).ConfigureAwait(false);
        if (tracked.State == ResourceGroupCleanupState.DeletedConfirmed)
        {
            return new PortCallResult<ComputeOperationResult>(
                true,
                new ComputeOperationResult(null, null));
        }

        return new PortCallResult<ComputeOperationResult>(
            false,
            azureErrorCode: tracked.AzureErrorCode
                ?? tracked.State.ToString(),
            azureErrorMessage: tracked.AzureErrorMessage,
            httpStatus: tracked.HttpStatus);
    }

    public async Task<ResourceGroupCleanupResult>
        DeleteResourceGroupForCleanupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var scope = Resolve(request.Pool);
        if (!scope.ResourceGroupName.Equals(
            request.ResourceGroupName,
            StringComparison.Ordinal))
        {
            throw new InvalidOperationException(
                "The requested resource group does not belong to the pool scope.");
        }

        var costs = new List<GovernorCallCost>
        {
            new(GovernorCallKind.ArmDelete, 1),
        };
        var uri = ResourceGroupUri(
            scope.SubscriptionId,
            scope.ResourceGroupName);
        var response = await client
            .SendAsync(
                HttpMethod.Delete,
                uri,
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeletedConfirmed,
                response.StatusCodeNumber);
        }

        if (!response.Succeeded)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeleteNotAccepted,
                response.StatusCodeNumber,
                response.ReadErrorCode(),
                response.ReadErrorMessage());
        }

        if (response.OperationUri is null)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                response.StatusCode == HttpStatusCode.Accepted
                    ? ResourceGroupCleanupState.DeleteAcceptedPending
                    : ResourceGroupCleanupState.DeletedConfirmed,
                response.StatusCodeNumber,
                response.StatusCode == HttpStatusCode.Accepted
                    ? "DeleteAcceptedPending"
                    : null,
                response.StatusCode == HttpStatusCode.Accepted
                    ? "Azure accepteerde DELETE, maar gaf geen bevestigings-URI terug; controleer met az group list."
                    : null,
                true);
        }

        var acceptedStatus = response.StatusCodeNumber;
        try
        {
            var completed = await CompleteDeleteAsync(
                response,
                costs,
                cancellationToken,
                uri,
                ResourceGroupDeleteTimeout,
                completionOnNotFound: HttpStatusCode.NotFound)
                .ConfigureAwait(false);
            if (completed.StatusCode == HttpStatusCode.NotFound
                || completed.Succeeded)
            {
                return new ResourceGroupCleanupResult(
                    request.ResourceGroupName,
                    ResourceGroupCleanupState.DeletedConfirmed,
                    completed.StatusCodeNumber,
                    AcceptedByAzure: true);
            }

            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeleteAcceptedPending,
                acceptedStatus,
                completed.ReadErrorCode(),
                completed.ReadErrorMessage(),
                true);
        }
        catch (TimeoutException exception)
            when (cancellationToken.IsCancellationRequested == false)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeleteAcceptedPending,
                acceptedStatus,
                "DeleteAcceptedPending",
                exception.Message,
                true);
        }
        catch (OperationCanceledException)
            when (cancellationToken.IsCancellationRequested)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeleteAcceptedPending,
                acceptedStatus,
                "DeleteAcceptedPending",
                "De 20-minuten bevestigingsgrens voor cleanup is bereikt; Azure verwijdert nog.",
                true);
        }
    }

    private object CreateNicBody(
        Seat seat,
        AzureDeploymentScope scope,
        AzureSkuProfile size)
    {
        return new
        {
            location = scope.Region,
            tags = TagsFor(scope, seat),
            properties = new
            {
                // v6- en v7-maten eisen versneld netwerken; een maat die
                // het niet kan, wordt ermee geweigerd.
                enableAcceleratedNetworking =
                    size.SupportsAcceleratedNetworking,
                enableIPForwarding = false,
                ipConfigurations = new[]
                {
                    new
                    {
                        name = "rise-ipconfig",
                        properties = new
                        {
                            primary = true,
                            privateIPAddressVersion = "IPv4",
                            privateIPAllocationMethod = "Dynamic",
                            subnet = new
                            {
                                id = ArmResourceId.RequireRelative(
                                    scope.SubnetResourceId,
                                    nameof(scope.SubnetResourceId)),
                            },
                        },
                    },
                },
            },
        };
    }

    // Een regionale plaats heeft geen zone: ARM weigert "none" als zonenaam.
    private static string[]? ZonesFor(PoolKey pool) =>
        pool.Zone == Candidate.RegionalZone ? null : [pool.Zone];

    private object CreateVmBody(
        Seat seat,
        AzureDeploymentScope scope,
        bool generation2)
    {
        var nicId = ResourceId(
            scope,
            "Microsoft.Network",
            "networkInterfaces",
            seat.Resources.NicName);
        var publicKey = keys.For(
            $"{scope.StableId}|{seat.Resources.VmName}");
        var adminUsername = "riseadmin";
        return new
        {
            location = scope.Region,
            zones = ZonesFor(seat.Pool),
            tags = TagsFor(scope, seat),
            properties = new
            {
                hardwareProfile = new
                {
                    vmSize = AzureVmSizeNames.ToArmName(
                        seat.Pool.VmSize),
                },
                networkProfile = new
                {
                    networkInterfaces = new[]
                    {
                        new
                        {
                            id = ArmResourceId.RequireRelative(
                                nicId,
                                nameof(nicId)),
                            properties = new
                            {
                                primary = true,
                                deleteOption = "Delete",
                            },
                        },
                    },
                },
                osProfile = new
                {
                    computerName = seat.Resources.ComputerName,
                    adminUsername,
                    linuxConfiguration = new
                    {
                        disablePasswordAuthentication = true,
                        ssh = new
                        {
                            publicKeys = new[]
                            {
                                new
                                {
                                    path =
                                        $"/home/{adminUsername}/.ssh/authorized_keys",
                                    keyData = publicKey,
                                },
                            },
                        },
                        provisionVMAgent = true,
                    },
                },
                storageProfile = new
                {
                    imageReference = new
                    {
                        publisher = "Canonical",
                        offer = "0001-com-ubuntu-server-jammy",
                        sku = generation2
                            ? "22_04-lts-gen2"
                            : "22_04-lts",
                        version = "latest",
                    },
                    osDisk = new
                    {
                        name = seat.Resources.OsDiskName,
                        osType = "Linux",
                        caching = "ReadWrite",
                        createOption = "FromImage",
                        deleteOption = "Delete",
                        managedDisk = new
                        {
                            storageAccountType = "Standard_LRS",
                        },
                    },
                },
            },
        };
    }

    private object CreateWindowsVmBody(
        Seat seat,
        AzureDeploymentScope scope,
        AzureExamVmProfile exam,
        AzureSkuProfile size)
    {
        if (!size.SupportsGeneration2)
        {
            throw new InvalidOperationException(
                $"VM size '{seat.Pool.VmSize}' has no generation 2 support, which Trusted Launch needs.");
        }

        var nicId = ResourceId(
            scope,
            "Microsoft.Network",
            "networkInterfaces",
            seat.Resources.NicName);
        return new
        {
            location = scope.Region,
            zones = ZonesFor(seat.Pool),
            tags = TagsFor(scope, seat),
            identity = exam.SystemAssignedIdentity
                ? new { type = "SystemAssigned" }
                : null,
            properties = new
            {
                hardwareProfile = new
                {
                    vmSize = AzureVmSizeNames.ToArmName(
                        seat.Pool.VmSize),
                },
                licenseType = "Windows_Client",
                userData = exam.UserDataBase64,
                osProfile = new
                {
                    computerName = seat.Resources.ComputerName,
                    adminUsername = exam.AdminUsername,
                    adminPassword = passwords.For(
                        $"{scope.StableId}|{seat.Resources.VmName}"),
                    windowsConfiguration = new
                    {
                        provisionVMAgent = true,
                        enableAutomaticUpdates = false,
                    },
                },
                storageProfile = new
                {
                    imageReference = exam.Image.ToBody(),
                    diskControllerType = exam.DiskControllerFor(size),
                    osDisk = new
                    {
                        name = seat.Resources.OsDiskName,
                        createOption = "FromImage",
                        deleteOption = "Delete",
                        managedDisk = new
                        {
                            storageAccountType = "Premium_LRS",
                        },
                    },
                },
                networkProfile = new
                {
                    networkInterfaces = new[]
                    {
                        new
                        {
                            id = ArmResourceId.RequireRelative(
                                nicId,
                                nameof(nicId)),
                            properties = new
                            {
                                primary = true,
                                deleteOption = "Delete",
                            },
                        },
                    },
                },
                securityProfile = new
                {
                    securityType = "TrustedLaunch",
                    uefiSettings = new
                    {
                        secureBootEnabled = true,
                        vTpmEnabled = true,
                    },
                },
            },
        };
    }

    private async Task<ArmHttpResponse> CompleteWriteAsync(
        ArmHttpResponse initial,
        ICollection<GovernorCallCost> costs,
        Uri resourceUri,
        CancellationToken cancellationToken)
    {
        if (initial.OperationUri is not { } operation)
        {
            return initial;
        }

        return await client
            .WaitForCompletionAsync(
                operation,
                OperationTimeout,
                cancellationToken,
                responseObserver: response =>
                    AddCosts(
                        costs,
                        GovernorCallKind.ArmRead,
                        GovernorCallKind.NetworkRead),
                resourceUri: resourceUri,
                initialRetryAfter: initial.RetryAfter)
            .ConfigureAwait(false);
    }

    private async Task<ArmHttpResponse> CompleteDeleteAsync(
        ArmHttpResponse initial,
        ICollection<GovernorCallCost> costs,
        CancellationToken cancellationToken,
        Uri resourceUri,
        TimeSpan timeout,
        HttpStatusCode? completionOnNotFound = null)
    {
        if (initial.OperationUri is not { } operation)
        {
            return initial;
        }

        return await client
            .WaitForCompletionAsync(
                operation,
                timeout,
                cancellationToken,
                completionOnNotFound,
                response =>
                    AddCosts(
                        costs,
                        GovernorCallKind.ArmRead),
                resourceUri,
                initial.RetryAfter)
            .ConfigureAwait(false);
    }

    private AzureDeploymentScope Resolve(PoolKey pool) =>
        Resolve(pool.SubscriptionId, pool.Region);

    private AzureDeploymentScope Resolve(
        string subscriptionId,
        string region)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(subscriptionId);
        ArgumentException.ThrowIfNullOrWhiteSpace(region);
        if (!Guid.TryParseExact(
            subscriptionId.Trim(),
            "D",
            out var parsedSubscription))
        {
            throw new ArgumentException(
                "The subscription ID must be a GUID.",
                nameof(subscriptionId));
        }

        var normalizedSubscription = parsedSubscription
            .ToString("D")
            .ToLowerInvariant();
        var normalizedRegion = region.Trim().ToLowerInvariant();
        if (normalizedRegion.Any(character =>
            character is not (>= 'a' and <= 'z' or >= '0' and <= '9' or '-')))
        {
            throw new ArgumentException(
                "The region must be a normalized Azure location.",
                nameof(region));
        }

        return scopes.TryGetValue(
            $"{normalizedSubscription}|{normalizedRegion}",
            out var scope)
            ? scope
            : throw new InvalidOperationException(
                $"No resource-group scope is configured for '{normalizedSubscription}|{normalizedRegion}'.");
    }

    private IEnumerable<VmObservation> ParseVmList(
        ArmHttpResponse response)
    {
        using var document = JsonDocument.Parse(response.Body);
        if (!document.RootElement.TryGetProperty(
            "value",
            out var values))
        {
            throw new InvalidDataException(
                "The VM list response does not contain a value array.");
        }

        foreach (var item in values.EnumerateArray())
        {
            var name = item.GetProperty("name").GetString()
                ?? throw new InvalidDataException(
                    "A VM list item has no name.");
            yield return ParseVmObservation(name, item, timeProvider);
        }
    }

    private VmObservation? ParseVmObservation(
        string name,
        string body)
    {
        if (string.IsNullOrWhiteSpace(body))
        {
            return null;
        }

        try
        {
            using var document = JsonDocument.Parse(body);
            return document.RootElement.ValueKind
                == JsonValueKind.Object
                && document.RootElement.TryGetProperty(
                    "properties",
                    out _)
                ? ParseVmObservation(name, document.RootElement, timeProvider)
                : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static VmObservation ParseVmObservation(
        string name,
        JsonElement item,
        TimeProvider timeProvider)
    {
        if (!item.TryGetProperty("properties", out var properties))
        {
            return new VmObservation(
                name,
                observedAtUtc: timeProvider.GetUtcNow());
        }

        var provisioningState = StringProperty(
            properties,
            "provisioningState");
        string? powerState = null;
        string? failureCode = null;
        string? failureMessage = null;
        if (properties.TryGetProperty(
            "instanceView",
            out var instanceView)
            && instanceView.TryGetProperty("statuses", out var statuses))
        {
            foreach (var status in statuses.EnumerateArray())
            {
                var code = StringProperty(status, "code");
                var message = StringProperty(status, "message");
                if (code?.StartsWith(
                    "PowerState/",
                    StringComparison.OrdinalIgnoreCase) == true)
                {
                    powerState = code["PowerState/".Length..];
                }

                if (code?.Contains(
                    "ProvisioningState/failed/",
                    StringComparison.OrdinalIgnoreCase) == true)
                {
                    failureCode = code[(code.LastIndexOf('/') + 1)..];
                    failureMessage = message;
                }
            }
        }

        return new VmObservation(
            name,
            provisioningState,
            powerState,
            error: provisioningState?.Equals(
                "Failed",
                StringComparison.OrdinalIgnoreCase) == true
                ? new FailureSignal(
                    failureCode ?? FailureSignal.UncodedProvisioningFailure,
                    null,
                    failureMessage,
                    callKind: GovernorCallKind.ComputeHighCostGet)
                : null,
            observedAtUtc: timeProvider.GetUtcNow());
    }

    private static Dictionary<string, string> TagsFor(
        AzureDeploymentScope scope,
        Seat seat)
    {
        var tags = new Dictionary<string, string>(
            scope.CommonTags,
            StringComparer.Ordinal)
        {
            ["rise-exam"] = seat.ExamId,
            ["rise-seat"] = seat.SeatNumber.ToString(
                CultureInfo.InvariantCulture),
            ["rise-attempt"] = seat.Attempt.ToString(
                CultureInfo.InvariantCulture),
        };
        return tags;
    }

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
            remainingResourceCalls:
                response.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                response.RemainingArmGlobalWriteCallCount,
            callCosts: costs);

    private static void AddCosts(
        ICollection<GovernorCallCost> costs,
        params GovernorCallKind[] kinds)
    {
        foreach (var kind in kinds)
        {
            costs.Add(new GovernorCallCost(kind, 1));
        }
    }

    private static string? StringProperty(
        JsonElement element,
        string propertyName) =>
        element.TryGetProperty(propertyName, out var value)
        && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    private static Uri ListVirtualMachinesUri(
        AzureDeploymentScope scope) =>
        new(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/Microsoft.Compute/virtualMachines?api-version={ArmApiVersions.Compute}&statusOnly=true"));

    private static Uri ResourceUri(
        AzureDeploymentScope scope,
        string provider,
        string resourceType,
        string name,
        string apiVersion) =>
        new(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}{ResourceId(scope, provider, resourceType, name)}?api-version={apiVersion}"));

    private static string ResourceId(
        AzureDeploymentScope scope,
        string provider,
        string resourceType,
        string name) =>
        ArmResourceId.RequireRelative(
            string.Create(
            CultureInfo.InvariantCulture,
            $"/subscriptions/{Uri.EscapeDataString(scope.SubscriptionId)}/resourceGroups/{Uri.EscapeDataString(scope.ResourceGroupName)}/providers/{provider}/{resourceType}/{Uri.EscapeDataString(name)}"));

    private static Uri ResourceGroupUri(
        string subscriptionId,
        string resourceGroupName) =>
        new(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(subscriptionId)}/resourceGroups/{Uri.EscapeDataString(resourceGroupName)}?api-version={ArmApiVersions.Resources}"));
}
