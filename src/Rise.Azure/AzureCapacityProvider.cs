using System.Collections.Concurrent;
using System.Globalization;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

public sealed record AzureCapacityProviderOptions
{
    public static readonly TimeSpan MaximumSkuCacheLifetime =
        TimeSpan.FromMinutes(15);

    public static readonly TimeSpan MaximumUsageCacheLifetime =
        TimeSpan.FromSeconds(20);

    public AzureCapacityProviderOptions(
        IReadOnlyDictionary<string, decimal>? fallbackPricesPerVmSize = null,
        IReadOnlyDictionary<string, long>? overstateFreeVCpus = null,
        TimeSpan? priceCacheLifetime = null,
        TimeSpan? answerValidity = null,
        TimeSpan? skuCacheLifetime = null,
        TimeSpan? usageCacheLifetime = null,
        string? equivalenceClass = null)
    {
        if (equivalenceClass is not null
            && string.IsNullOrWhiteSpace(equivalenceClass))
        {
            throw new ArgumentException(
                "An equivalence class must not be empty.",
                nameof(equivalenceClass));
        }

        EquivalenceClass = equivalenceClass?.Trim();
        FallbackPricesPerVmSize =
            CopyPrices(fallbackPricesPerVmSize);
        OverstateFreeVCpus = CopyOverrides(overstateFreeVCpus);
        PriceCacheLifetime = priceCacheLifetime
            ?? TimeSpan.FromMinutes(30);
        AnswerValidity = answerValidity
            ?? TimeSpan.FromMinutes(2);
        SkuCacheLifetime = skuCacheLifetime
            ?? MaximumSkuCacheLifetime;
        UsageCacheLifetime = usageCacheLifetime
            ?? MaximumUsageCacheLifetime;
        if (PriceCacheLifetime <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(
                nameof(priceCacheLifetime));
        }

        if (AnswerValidity <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(
                nameof(answerValidity));
        }

        if (SkuCacheLifetime <= TimeSpan.Zero
            || SkuCacheLifetime > MaximumSkuCacheLifetime)
        {
            throw new ArgumentOutOfRangeException(
                nameof(skuCacheLifetime));
        }

        if (UsageCacheLifetime <= TimeSpan.Zero
            || UsageCacheLifetime > MaximumUsageCacheLifetime)
        {
            throw new ArgumentOutOfRangeException(
                nameof(usageCacheLifetime));
        }
    }

    public IReadOnlyDictionary<string, decimal>
        FallbackPricesPerVmSize
    { get; }

    public IReadOnlyDictionary<string, long> OverstateFreeVCpus { get; }

    public TimeSpan PriceCacheLifetime { get; }

    public TimeSpan AnswerValidity { get; }

    public TimeSpan SkuCacheLifetime { get; }

    public TimeSpan UsageCacheLifetime { get; }

    // The class of every answer. All sizes that meet the requirements of one exam are one class, so
    // that the engine may move to another size. Without it each size is a class of its own.
    public string? EquivalenceClass { get; }

    public static AzureCapacityProviderOptions Default { get; } =
        new();

    private static IReadOnlyDictionary<string, decimal> CopyPrices(
        IReadOnlyDictionary<string, decimal>? values)
    {
        var result = new Dictionary<string, decimal>(
            StringComparer.OrdinalIgnoreCase);
        foreach (var pair in values ?? new Dictionary<string, decimal>())
        {
            if (string.IsNullOrWhiteSpace(pair.Key)
                || pair.Value < 0)
            {
                throw new ArgumentException(
                    "Fallback price keys and values must be valid.");
            }

            result[pair.Key.Trim()] = pair.Value;
        }

        return result;
    }

    private static IReadOnlyDictionary<string, long> CopyOverrides(
        IReadOnlyDictionary<string, long>? values)
    {
        var result = new Dictionary<string, long>(
            StringComparer.OrdinalIgnoreCase);
        foreach (var pair in values ?? new Dictionary<string, long>())
        {
            if (string.IsNullOrWhiteSpace(pair.Key)
                || pair.Value is < 0 or > 200)
            {
                throw new ArgumentException(
                    "Quota overstatement values must be between 0 and 200 vCPUs.");
            }

            result[pair.Key.Trim().ToLowerInvariant()] = pair.Value;
        }

        return result;
    }
}

public sealed class AzureCapacityProvider : ICapacityProvider
{
    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, AzureDeploymentScope>
        scopes;
    private readonly AzureSkuProfileStore profiles;
    private readonly AzureCapacityProviderOptions options;
    private readonly TimeProvider timeProvider;
    private readonly ConcurrentDictionary<string, PriceObservation>
        priceCache = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, UsageCacheEntry>
        usageCache = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, SkuCacheEntry>
        skuCache = new(StringComparer.Ordinal);

    public AzureCapacityProvider(
        ArmHttpClient client,
        IEnumerable<AzureDeploymentScope> scopes,
        AzureSkuProfileStore profiles,
        AzureCapacityProviderOptions? options = null,
        TimeProvider? timeProvider = null)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        this.scopes = scopes
            ?.ToDictionary(
                scope => scope.StableId,
                StringComparer.Ordinal)
            ?? throw new ArgumentNullException(nameof(scopes));
        this.profiles = profiles
            ?? throw new ArgumentNullException(nameof(profiles));
        this.options = options
            ?? AzureCapacityProviderOptions.Default;
        this.timeProvider = timeProvider ?? TimeProvider.System;
    }

    public bool InvalidateAfterFailure(
        PoolKey pool,
        string? code,
        string? message)
    {
        ArgumentNullException.ThrowIfNull(pool);
        var quota = code?.Equals(
                "QuotaExceeded",
                StringComparison.OrdinalIgnoreCase) == true
            || code?.Equals(
                "OperationNotAllowed",
                StringComparison.OrdinalIgnoreCase) == true
                && message?.Contains(
                    "quota",
                    StringComparison.OrdinalIgnoreCase) == true;
        var sku = code?.Equals(
            "SkuNotAvailable",
            StringComparison.OrdinalIgnoreCase) == true;
        if (!quota && !sku)
        {
            return false;
        }

        var key = RegionKey(
            pool.SubscriptionId,
            pool.Region);
        usageCache.TryRemove(key, out _);
        skuCache.TryRemove(key, out _);
        return true;
    }

    public async Task<PortCallResult<IReadOnlyList<PoolCapacityAnswer>>>
        GetAsync(
            CapacityRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.RequiredAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The required-at time must be in UTC.",
                nameof(request));
        }

        var pools = request.Pools
            .OrderBy(pool => pool.StableId, StringComparer.Ordinal)
            .ToArray();
        var regions = pools
            .Select(pool => (pool.SubscriptionId, pool.Region))
            .Distinct()
            .OrderBy(value => value.SubscriptionId, StringComparer.Ordinal)
            .ThenBy(value => value.Region, StringComparer.Ordinal)
            .ToArray();
        var regionLoads = await Task.WhenAll(
            regions.Select(region =>
                LoadRegionAsync(
                    region,
                    request.RequiredAtUtc,
                    cancellationToken)))
            .ConfigureAwait(false);
        var responses = regionLoads
            .SelectMany(load =>
                load.Usage.Responses.Concat(
                    load.Skus.Responses))
            .ToArray();
        var failure = regionLoads
            .Select(load => load.Usage.Failure
                ?? load.Skus.Failure)
            .FirstOrDefault(item => item is not null);
        var armReadCalls = responses.Length;
        if (failure is not null)
        {
            return Failure<IReadOnlyList<PoolCapacityAnswer>>(
                failure,
                armReadCalls);
        }

        var quotaByPool =
            new Dictionary<string, long>(StringComparer.Ordinal);
        var skuByPool =
            new Dictionary<string, AzureSkuProfile>(
                StringComparer.Ordinal);
        foreach (var load in regionLoads)
        {
            var region = load.Region;
            var skuItems = load.Skus.Value
                .Where(item => item.Locations.Contains(
                    region.Region,
                    StringComparer.OrdinalIgnoreCase))
                .ToArray();
            foreach (var pool in pools.Where(pool =>
                pool.SubscriptionId == region.SubscriptionId
                && pool.Region == region.Region))
            {
                var sku = skuItems.FirstOrDefault(item =>
                    item.Name.Equals(
                        pool.VmSize,
                        StringComparison.OrdinalIgnoreCase)
                    && item.ResourceType.Equals(
                        "virtualMachines",
                        StringComparison.OrdinalIgnoreCase));
                var profile = sku is null
                    ? new AzureSkuProfile(
                        "Unknown",
                        1,
                        false,
                        false,
                        false,
                        [])
                    : ToProfile(sku, pool);
                profiles.Set(pool, profile);
                skuByPool[pool.StableId] = profile;
                quotaByPool[pool.StableId] = FreeVCpus(
                    load.Usage.Value,
                    profile.VmFamily,
                    region.Region);
            }
        }

        var pricePools = pools
            .GroupBy(
                pool => $"{pool.Region}|{pool.VmSize}",
                StringComparer.Ordinal)
            .Select(group => group.First())
            .OrderBy(
                pool => pool.StableId,
                StringComparer.Ordinal)
            .ToArray();
        var priceResults = await Task.WhenAll(
            pricePools.Select(pool =>
                GetPriceAsync(
                    pool,
                    request.RequiredAtUtc,
                    cancellationToken)))
            .ConfigureAwait(false);
        var prices = pricePools
            .Zip(priceResults)
            .ToDictionary(
                pair => $"{pair.First.Region}|{pair.First.VmSize}",
                pair => pair.Second.Observation,
                StringComparer.Ordinal);
        responses = [
            .. responses,
            .. priceResults.SelectMany(
                result => result.Response ?? []),
        ];

        var assessedAt = request.RequiredAtUtc;
        var answers = pools.Select(pool =>
        {
            var profile = skuByPool[pool.StableId];
            var price = prices[$"{pool.Region}|{pool.VmSize}"];
            var scope = Resolve(pool);
            return new PoolCapacityAnswer(
                pool,
                options.EquivalenceClass
                    ?? $"Linux-{profile.VmFamily}-{pool.VmSize}",
                profile.VmFamily,
                quotaByPool[pool.StableId],
                profile.VCpus,
                profile.HasEntitlement,
                profile.Restricted,
                true,
                profile.SupportsGeneration2
                    || profile.HasEntitlement,
                !string.IsNullOrWhiteSpace(scope.SubnetResourceId),
                true,
                price.PricePerHourUsd,
                price.Source,
                price.TimestampUtc,
                assessedAt,
                checked((long)options.AnswerValidity.TotalSeconds),
                bindingLimitation:
                    profile.HasEntitlement
                        ? null
                        : "SkuNotEntitledOrUnavailable");
        }).ToArray();
        var last = responses.LastOrDefault(response =>
            response.RequestUri.Host.Equals(
                "management.azure.com",
                StringComparison.OrdinalIgnoreCase));
        return new PortCallResult<IReadOnlyList<PoolCapacityAnswer>>(
            true,
            answers,
            remainingArmReadCalls: last?.RemainingArmReadCalls,
            remainingArmWriteCalls: last?.RemainingArmWriteCalls,
            remainingArmDeleteCalls: last?.RemainingArmDeleteCalls,
            remainingResourceCalls:
                last?.ParsedRemainingResourceCalls,
            remainingArmGlobalWriteCalls:
                last?.RemainingArmGlobalWriteCallCount,
            callCosts: armReadCalls > 0
                ? [
                    new GovernorCallCost(
                        GovernorCallKind.ArmRead,
                        armReadCalls),
                ]
                : []);
    }

    private async Task<RegionLoad> LoadRegionAsync(
        (string SubscriptionId, string Region) region,
        DateTimeOffset requiredAtUtc,
        CancellationToken cancellationToken)
    {
        var usageTask = LoadUsageAsync(
            region,
            requiredAtUtc,
            cancellationToken);
        var skusTask = LoadSkusAsync(
            region,
            requiredAtUtc,
            cancellationToken);
        await Task.WhenAll(
            usageTask,
            skusTask).ConfigureAwait(false);
        return new RegionLoad(
            region,
            await usageTask.ConfigureAwait(false),
            await skusTask.ConfigureAwait(false));
    }

    private async Task<UsageLoad> LoadUsageAsync(
        (string SubscriptionId, string Region) region,
        DateTimeOffset requiredAtUtc,
        CancellationToken cancellationToken)
    {
        var key = RegionKey(
            region.SubscriptionId,
            region.Region);
        if (usageCache.TryGetValue(key, out var cached)
            && IsFresh(
                requiredAtUtc,
                cached.ObservedAtUtc,
                options.UsageCacheLifetime))
        {
            return new UsageLoad(
                cached.Free,
                [],
                null);
        }

        var pages = await client
            .GetPagesAsync(
                UsagesUri(
                    region.SubscriptionId,
                    region.Region),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        var failure = pages.LastOrDefault(
            response => !response.Succeeded);
        if (failure is not null)
        {
            return new UsageLoad(
                new Dictionary<string, long>(),
                pages,
                failure);
        }

        var free = new Dictionary<string, long>(
            StringComparer.OrdinalIgnoreCase);
        foreach (var usage in pages.SelectMany(ParseUsages))
        {
            free.TryAdd(
                usage.Name,
                Math.Max(0, usage.Limit - usage.Current));
        }

        usageCache[key] = new UsageCacheEntry(
            free,
            timeProvider.GetUtcNow());
        return new UsageLoad(
            free,
            pages,
            null);
    }

    // Azure refuses on the total of the region and on the family of the size, whichever is lower.
    private long FreeVCpus(
        IReadOnlyDictionary<string, long> free,
        string family,
        string region)
    {
        var regional = free.GetValueOrDefault("cores");
        var value = free.TryGetValue(family, out var ofFamily)
            ? Math.Min(regional, ofFamily)
            : regional;
        return options.OverstateFreeVCpus.TryGetValue(region, out var overstatement)
            ? Math.Max(value, overstatement)
            : value;
    }

    private async Task<SkuLoad> LoadSkusAsync(
        (string SubscriptionId, string Region) region,
        DateTimeOffset requiredAtUtc,
        CancellationToken cancellationToken)
    {
        var key = RegionKey(
            region.SubscriptionId,
            region.Region);
        if (skuCache.TryGetValue(key, out var cached)
            && IsFresh(
                requiredAtUtc,
                cached.ObservedAtUtc,
                options.SkuCacheLifetime))
        {
            return new SkuLoad(
                cached.Items,
                [],
                null);
        }

        var pages = await client
            .GetPagesAsync(
                SkusUri(
                    region.SubscriptionId,
                    region.Region),
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        var failure = pages.LastOrDefault(
            response => !response.Succeeded);
        if (failure is not null)
        {
            return new SkuLoad(
                [],
                pages,
                failure);
        }

        var items = pages
            .SelectMany(ParseSkus)
            .ToArray();
        skuCache[key] = new SkuCacheEntry(
            items,
            timeProvider.GetUtcNow());
        return new SkuLoad(
            items,
            pages,
            null);
    }

    private async Task<PriceResult> GetPriceAsync(
        PoolKey pool,
        DateTimeOffset requiredAtUtc,
        CancellationToken cancellationToken)
    {
        var key = $"{pool.Region}|{pool.VmSize}";
        if (priceCache.TryGetValue(key, out var cached)
            && requiredAtUtc - cached.TimestampUtc
                <= options.PriceCacheLifetime
            && requiredAtUtc >= cached.TimestampUtc)
        {
            return new PriceResult(cached, null);
        }

        var pages = await client
            .GetPagesAsync(
                RetailPriceUri(pool.Region, pool.VmSize),
                authenticate: false,
                cancellationToken: cancellationToken)
            .ConfigureAwait(false);
        var failure = pages.LastOrDefault(response => !response.Succeeded);
        if (failure is null)
        {
            var items = pages
                .SelectMany(ParsePrices)
                .Where(item =>
                    item.ArmSkuName.Equals(
                        pool.VmSize,
                        StringComparison.OrdinalIgnoreCase)
                    && item.Region.Equals(
                        pool.Region,
                        StringComparison.OrdinalIgnoreCase)
                    && item.PriceType.Equals(
                        "Consumption",
                        StringComparison.OrdinalIgnoreCase)
                    && IsRegularLinux(item))
                .OrderBy(item => item.RetailPrice)
                .ThenBy(item => item.MeterName, StringComparer.Ordinal)
                .ToArray();
            if (items.Length > 0)
            {
                var observation = new PriceObservation(
                    items[0].RetailPrice,
                    $"Azure Retail Prices API ({requiredAtUtc:O})",
                    requiredAtUtc);
                priceCache[key] = observation;
                return new PriceResult(observation, pages);
            }
        }

        var price = FallbackPrice(pool, requiredAtUtc);
        priceCache[key] = price;
        return new PriceResult(price, pages);
    }

    private PriceObservation FallbackPrice(
        PoolKey pool,
        DateTimeOffset requiredAtUtc)
    {
        if (!options.FallbackPricesPerVmSize.TryGetValue(
            pool.VmSize,
            out var price))
        {
            throw new InvalidOperationException(
                $"No configured fallback price exists for VM size '{pool.VmSize}'.");
        }

        return new PriceObservation(
            price,
            $"configured fixed estimate ({price.ToString(CultureInfo.InvariantCulture)} USD/hour); Retail Prices API unavailable",
            requiredAtUtc);
    }

    private AzureDeploymentScope Resolve(PoolKey pool)
    {
        return scopes.TryGetValue(
            $"{pool.SubscriptionId}|{pool.Region}",
            out var scope)
            ? scope
            : throw new InvalidOperationException(
                $"No deployment scope exists for '{pool.StableId}'.");
    }

    private static PortCallResult<T> Failure<T>(
        ArmHttpResponse response,
        int armReadCalls)
    {
        return new PortCallResult<T>(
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
            callCosts: armReadCalls > 0
                ? [
                    new GovernorCallCost(
                        GovernorCallKind.ArmRead,
                        armReadCalls),
                ]
                : []);
    }

    private static AzureSkuProfile ToProfile(
        SkuItem item,
        PoolKey pool)
    {
        var vCpus = item.Capabilities
            .FirstOrDefault(capability =>
                capability.Name.Equals(
                    "vCPUs",
                    StringComparison.OrdinalIgnoreCase))
            ?.Value;
        var hyperVGenerations = item.Capabilities
            .FirstOrDefault(capability =>
                capability.Name.Equals(
                    "HyperVGenerations",
                    StringComparison.OrdinalIgnoreCase))
            ?.Value;
        var diskControllers = item.Capabilities
            .FirstOrDefault(capability =>
                capability.Name.Equals(
                    "DiskControllerTypes",
                    StringComparison.OrdinalIgnoreCase))
            ?.Value
            ?.Split(
                ',',
                StringSplitOptions.TrimEntries
                    | StringSplitOptions.RemoveEmptyEntries);
        var acceleratedNetworking = item.Capabilities
            .FirstOrDefault(capability =>
                capability.Name.Equals(
                    "AcceleratedNetworkingEnabled",
                    StringComparison.OrdinalIgnoreCase))
            ?.Value;
        var applicableRestrictions = item.Restrictions
            .Where(restriction => RestrictionApplies(
                restriction,
                pool))
            .ToArray();
        var hasEntitlement = !applicableRestrictions.Any(
            restriction =>
                restriction.ReasonCode.Equals(
                    "NotAvailableForSubscription",
                    StringComparison.OrdinalIgnoreCase)
                || string.IsNullOrWhiteSpace(
                    restriction.ReasonCode));
        var zones = item.LocationInfo
            .Where(location => location.Location.Equals(
                pool.Region,
                StringComparison.OrdinalIgnoreCase))
            .SelectMany(location => location.Zones)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(zone => zone, StringComparer.Ordinal)
            .ToArray();
        return new AzureSkuProfile(
            item.Family,
            int.TryParse(
                vCpus,
                NumberStyles.Integer,
                CultureInfo.InvariantCulture,
                out var parsed)
                ? parsed
                : 1,
            hyperVGenerations?.Split(
                ',',
                StringSplitOptions.TrimEntries
                    | StringSplitOptions.RemoveEmptyEntries)
                .Contains("V2", StringComparer.OrdinalIgnoreCase)
                == true,
            hasEntitlement,
            applicableRestrictions.Length > 0,
            zones,
            diskControllers is null
                || diskControllers.Contains(
                    "SCSI",
                    StringComparer.OrdinalIgnoreCase),
            diskControllers?.Contains(
                "NVMe",
                StringComparer.OrdinalIgnoreCase) == true,
            string.Equals(
                acceleratedNetworking,
                "True",
                StringComparison.OrdinalIgnoreCase));
    }

    private static IEnumerable<UsageItem> ParseUsages(
        ArmHttpResponse response)
    {
        using var document = JsonDocument.Parse(response.Body);
        foreach (var item in document.RootElement
            .GetProperty("value")
            .EnumerateArray())
        {
            var name = item
                .GetProperty("name")
                .GetProperty("value")
                .GetString()
                ?? string.Empty;
            yield return new UsageItem(
                name,
                item.GetProperty("currentValue").GetInt64(),
                item.GetProperty("limit").GetInt64());
        }
    }

    private static IEnumerable<SkuItem> ParseSkus(
        ArmHttpResponse response)
    {
        using var document = JsonDocument.Parse(response.Body);
        foreach (var item in document.RootElement
            .GetProperty("value")
            .EnumerateArray())
        {
            yield return new SkuItem(
                ReadString(item, "name"),
                ReadString(item, "resourceType"),
                ReadString(item, "family"),
                ReadStrings(item, "locations"),
                ReadCapabilities(item),
                ReadRestrictions(item),
                ReadLocationInfo(item));
        }
    }

    private static IEnumerable<RetailPriceItem> ParsePrices(
        ArmHttpResponse response)
    {
        using var document = JsonDocument.Parse(response.Body);
        foreach (var item in document.RootElement
            .GetProperty("Items")
            .EnumerateArray())
        {
            // The query filters on priceType, but the items name that field type.
            yield return new RetailPriceItem(
                ReadString(item, "armSkuName"),
                ReadString(item, "armRegionName"),
                ReadString(item, "type"),
                ReadString(item, "productName"),
                ReadString(item, "meterName"),
                item.GetProperty("retailPrice").GetDecimal());
        }
    }

    // The pay-as-you-go rate without a Windows license: Spot and Low Priority meters are cheaper, but
    // an exam VM must not be taken away.
    private static bool IsRegularLinux(RetailPriceItem item) =>
        !item.ProductName.Contains(
            "Windows",
            StringComparison.OrdinalIgnoreCase)
        && !item.MeterName.Contains(
            "Windows",
            StringComparison.OrdinalIgnoreCase)
        && !item.MeterName.Contains(
            " Spot",
            StringComparison.OrdinalIgnoreCase)
        && !item.MeterName.Contains(
            "Low Priority",
            StringComparison.OrdinalIgnoreCase);

    private static IReadOnlyList<Capability> ReadCapabilities(
        JsonElement item)
    {
        if (!item.TryGetProperty("capabilities", out var values))
        {
            return [];
        }

        return values
            .EnumerateArray()
            .Select(value => new Capability(
                ReadString(value, "name"),
                ReadString(value, "value")))
            .ToArray();
    }

    private static IReadOnlyList<SkuRestriction> ReadRestrictions(
        JsonElement item)
    {
        if (!item.TryGetProperty("restrictions", out var values))
        {
            return [];
        }

        return values
            .EnumerateArray()
            .Select(value =>
            {
                var restrictionInfo = value.TryGetProperty(
                    "restrictionInfo",
                    out var info)
                    ? info
                    : default;
                return new SkuRestriction(
                    ReadString(value, "type"),
                    ReadString(value, "reasonCode"),
                    ReadStrings(
                        value,
                        "values")
                        .Concat(ReadStrings(
                            restrictionInfo,
                            "locations"))
                        .Concat(ReadStrings(
                            restrictionInfo,
                            "zones"))
                        .Distinct(StringComparer.OrdinalIgnoreCase)
                        .ToArray());
            })
            .ToArray();
    }

    private static bool RestrictionApplies(
        SkuRestriction restriction,
        PoolKey pool)
    {
        if (restriction.Type.Equals(
            "Location",
            StringComparison.OrdinalIgnoreCase))
        {
            return restriction.Values.Count == 0
                || restriction.Values.Contains(
                    pool.Region,
                    StringComparer.OrdinalIgnoreCase);
        }

        if (restriction.Type.Equals(
            "Zone",
            StringComparison.OrdinalIgnoreCase))
        {
            return restriction.Values.Count == 0
                || restriction.Values.Contains(
                    pool.Zone,
                    StringComparer.OrdinalIgnoreCase);
        }

        return true;
    }

    private static IReadOnlyList<SkuLocationInfo> ReadLocationInfo(
        JsonElement item)
    {
        if (!item.TryGetProperty("locationInfo", out var values))
        {
            return [];
        }

        return values
            .EnumerateArray()
            .Select(value => new SkuLocationInfo(
                ReadString(value, "location"),
                ReadStrings(value, "zones")))
            .ToArray();
    }

    private static string ReadString(
        JsonElement element,
        string property) =>
        element.TryGetProperty(property, out var value)
        && value.ValueKind == JsonValueKind.String
            ? value.GetString() ?? string.Empty
            : string.Empty;

    private static IReadOnlyList<string> ReadStrings(
        JsonElement element,
        string property)
    {
        if (element.ValueKind != JsonValueKind.Object
            || !element.TryGetProperty(property, out var values)
            || values.ValueKind != JsonValueKind.Array)
        {
            return [];
        }

        return values
            .EnumerateArray()
            .Select(value => value.GetString() ?? string.Empty)
            .Where(value => value.Length > 0)
            .ToArray();
    }

    private static Uri UsagesUri(
        string subscriptionId,
        string region) =>
        new(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(subscriptionId)}/providers/Microsoft.Compute/locations/{Uri.EscapeDataString(region)}/usages?api-version={ArmApiVersions.ComputeUsages}"));

    private static Uri SkusUri(
        string subscriptionId,
        string region) =>
        new(
            string.Create(
                CultureInfo.InvariantCulture,
                $"{ArmHttpClient.ManagementEndpoint}/subscriptions/{Uri.EscapeDataString(subscriptionId)}/providers/Microsoft.Compute/skus?api-version={ArmApiVersions.ComputeSkus}&$filter={Uri.EscapeDataString($"location eq '{region}'")}"));

    private static Uri RetailPriceUri(
        string region,
        string vmSize)
    {
        var filter =
            $"serviceName eq 'Virtual Machines' and armRegionName eq '{region}' and armSkuName eq '{AzureVmSizeNames.ToArmName(vmSize)}' and priceType eq 'Consumption'";
        return new Uri(
            string.Create(
                CultureInfo.InvariantCulture,
                $"https://prices.azure.com/api/retail/prices?$filter={Uri.EscapeDataString(filter)}"));
    }

    private static string RegionKey(
        string subscriptionId,
        string region) =>
        $"{subscriptionId}|{region}";

    private static bool IsFresh(
        DateTimeOffset requiredAtUtc,
        DateTimeOffset observedAtUtc,
        TimeSpan lifetime) =>
        requiredAtUtc >= observedAtUtc
        && requiredAtUtc - observedAtUtc <= lifetime;

    private sealed record UsageCacheEntry(
        IReadOnlyDictionary<string, long> Free,
        DateTimeOffset ObservedAtUtc);

    private sealed record SkuCacheEntry(
        IReadOnlyList<SkuItem> Items,
        DateTimeOffset ObservedAtUtc);

    private sealed record UsageLoad(
        IReadOnlyDictionary<string, long> Value,
        IReadOnlyList<ArmHttpResponse> Responses,
        ArmHttpResponse? Failure);

    private sealed record SkuLoad(
        IReadOnlyList<SkuItem> Value,
        IReadOnlyList<ArmHttpResponse> Responses,
        ArmHttpResponse? Failure);

    private sealed record RegionLoad(
        (string SubscriptionId, string Region) Region,
        UsageLoad Usage,
        SkuLoad Skus);

    private sealed record UsageItem(
        string Name,
        long Current,
        long Limit);

    private sealed record Capability(
        string Name,
        string Value);

    private sealed record SkuRestriction(
        string Type,
        string ReasonCode,
        IReadOnlyList<string> Values);

    private sealed record SkuLocationInfo(
        string Location,
        IReadOnlyList<string> Zones);

    private sealed record SkuItem(
        string Name,
        string ResourceType,
        string Family,
        IReadOnlyList<string> Locations,
        IReadOnlyList<Capability> Capabilities,
        IReadOnlyList<SkuRestriction> Restrictions,
        IReadOnlyList<SkuLocationInfo> LocationInfo);

    private sealed record RetailPriceItem(
        string ArmSkuName,
        string Region,
        string PriceType,
        string ProductName,
        string MeterName,
        decimal RetailPrice);

    private sealed record PriceObservation(
        decimal PricePerHourUsd,
        string Source,
        DateTimeOffset TimestampUtc);

    private sealed record PriceResult(
        PriceObservation Observation,
        IReadOnlyList<ArmHttpResponse>? Response);
}
