using System.Collections.Concurrent;
using Rise.Core;
namespace Rise.Azure;

public static class ArmResourceId
{
    public static string RequireRelative(
        string value,
        string parameterName = "resourceId")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(
            value,
            parameterName);
        var trimmed = value.Trim();
        if (!trimmed.StartsWith(
                "/",
                StringComparison.Ordinal)
            || trimmed.StartsWith(
                "//",
                StringComparison.Ordinal)
            || Uri.TryCreate(
                trimmed,
                UriKind.Absolute,
                out _))
        {
            throw new ArgumentException(
                "ARM resource IDs must be root-relative paths beginning with '/subscriptions/' or '/providers/'.",
                parameterName);
        }

        if (!trimmed.StartsWith(
                "/subscriptions/",
                StringComparison.OrdinalIgnoreCase)
            && !trimmed.StartsWith(
                "/providers/",
                StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException(
                "ARM resource IDs must begin with '/subscriptions/' or '/providers/'.",
                parameterName);
        }

        return trimmed;
    }
}

public static class AzureVmSizeNames
{
    private static readonly IReadOnlyDictionary<string, string> Canonical =
        new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["Standard_B1s"] = "Standard_B1s",
            ["Standard_B1ls"] = "Standard_B1ls",
            ["Standard_B2s"] = "Standard_B2s",
            ["Standard_B2ts_v2"] = "Standard_B2ts_v2",
            ["Standard_B2ats_v2"] = "Standard_B2ats_v2",
        };

    public static string ToArmName(string value)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value);
        return Canonical.TryGetValue(value, out var canonical)
            ? canonical
            : value.Trim();
    }
}

public sealed record AzureDeploymentScope
{
    public AzureDeploymentScope(
        string subscriptionId,
        string region,
        string resourceGroupName,
        string subnetResourceId,
        string examName,
        string deleteAfter,
        string owner)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(subscriptionId);
        if (!Guid.TryParseExact(
            subscriptionId.Trim(),
            "D",
            out var parsedSubscription))
        {
            throw new ArgumentException(
                "The subscription ID must be a GUID.",
                nameof(subscriptionId));
        }

        ArgumentException.ThrowIfNullOrWhiteSpace(region);
        var normalizedRegion = region.Trim().ToLowerInvariant();
        if (normalizedRegion.Any(character =>
            character is not (>= 'a' and <= 'z' or >= '0' and <= '9' or '-')))
        {
            throw new ArgumentException(
                "The region must be a normalized Azure location.",
                nameof(region));
        }

        SubscriptionId = parsedSubscription
            .ToString("D")
            .ToLowerInvariant();
        Region = normalizedRegion;
        ArgumentException.ThrowIfNullOrWhiteSpace(resourceGroupName);
        subnetResourceId = ArmResourceId.RequireRelative(
            subnetResourceId,
            nameof(subnetResourceId));
        ArgumentException.ThrowIfNullOrWhiteSpace(examName);
        ArgumentException.ThrowIfNullOrWhiteSpace(deleteAfter);
        ArgumentException.ThrowIfNullOrWhiteSpace(owner);
        if (owner.Length is < 1 or > 32
            || owner.Any(character =>
                !char.IsAsciiLetterOrDigit(character)
                && character != '-'
                && character != '_'))
        {
            throw new ArgumentException(
                "The owner must contain 1-32 ASCII letters, digits, hyphens, or underscores.",
                nameof(owner));
        }

        ResourceGroupName = resourceGroupName.Trim();
        SubnetResourceId = subnetResourceId;
        ExamName = examName.Trim();
        DeleteAfter = deleteAfter.Trim();
        Owner = owner;
    }

    public string SubscriptionId { get; }

    public string Region { get; }

    public string ResourceGroupName { get; }

    public string SubnetResourceId { get; }

    public string ExamName { get; }

    public string DeleteAfter { get; }

    public string Owner { get; }

    /// <summary>
    /// Het profiel van een examen-VM: Windows 11 uit het image van het plan.
    /// Leeg betekent dat de compute-poort de Linux-testmachine maakt.
    /// </summary>
    public AzureExamVmProfile? ExamVm { get; init; }

    public string StableId => $"{SubscriptionId}|{Region}";

    public IReadOnlyDictionary<string, string> CommonTags =>
        new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["purpose"] = "rise-proof",
            ["rise-proof"] = ExamName,
            ["owner"] = Owner,
            ["delete-after"] = DeleteAfter,
        };
}

public sealed record AzureSkuProfile(
    string VmFamily,
    int VCpus,
    bool SupportsGeneration2,
    bool HasEntitlement,
    bool Restricted,
    IReadOnlyList<string> Zones,
    bool SupportsScsi = true,
    bool SupportsNvme = false,
    bool SupportsAcceleratedNetworking = false);

public sealed class AzureSkuProfileStore
{
    private readonly ConcurrentDictionary<string, AzureSkuProfile> profiles =
        new(StringComparer.Ordinal);

    public void Set(PoolKey pool, AzureSkuProfile profile)
    {
        ArgumentNullException.ThrowIfNull(pool);
        ArgumentNullException.ThrowIfNull(profile);
        profiles.AddOrUpdate(
            pool.StableId,
            profile,
            (_, _) => profile);
    }

    public AzureSkuProfile Get(PoolKey pool)
    {
        ArgumentNullException.ThrowIfNull(pool);
        return profiles.TryGetValue(pool.StableId, out var profile)
            ? profile
            : throw new InvalidOperationException(
                $"No Azure SKU profile has been observed for '{pool.StableId}'.");
    }

    public bool TryGet(PoolKey pool, out AzureSkuProfile? profile)
    {
        ArgumentNullException.ThrowIfNull(pool);
        return profiles.TryGetValue(pool.StableId, out profile);
    }
}
