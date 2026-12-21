namespace Rise.Core.Selection;

public enum CpuArchitecture
{
    Unknown,
    X64,
    Arm64,
}

public enum SkuRestrictionKind
{
    /// <summary>The whole region is closed for this subscription.</summary>
    Location,

    /// <summary>Only the listed zones are closed.</summary>
    Zone,
}

public sealed record SkuRestriction
{
    public SkuRestriction(
        SkuRestrictionKind kind,
        IEnumerable<string>? zones,
        string reasonCode)
    {
        if (!Enum.IsDefined(kind))
        {
            throw new ArgumentOutOfRangeException(nameof(kind));
        }

        Kind = kind;
        Zones = RecordLists.Copy(
            (zones ?? [])
                .Select(zone => Normalization.RequiredText(zone, nameof(zones)))
                .Distinct(StringComparer.Ordinal)
                .OrderBy(zone => zone, StringComparer.Ordinal));
        ReasonCode = reasonCode?.Trim() ?? string.Empty;
    }

    public SkuRestrictionKind Kind { get; }

    public IReadOnlyList<string> Zones { get; }

    public string ReasonCode { get; }
}

/// <summary>
/// One VM size as the Resource SKUs API reports it for one subscription
/// in one region.
/// </summary>
public sealed record VmSizeInfo
{
    public VmSizeInfo(
        string name,
        string family,
        int vCpus,
        int vCpusAvailable,
        decimal memoryGiB,
        decimal gpuCount,
        IEnumerable<string>? hyperVGenerations,
        CpuArchitecture architecture,
        bool trustedLaunchDisabled,
        bool confidentialComputing,
        bool supportsScsi,
        bool supportsNvme,
        bool premiumIo,
        DateOnly? retirementDate,
        IEnumerable<string>? zones,
        IEnumerable<SkuRestriction>? restrictions)
    {
        Name = Normalization.RequiredText(name, nameof(name));
        Family = family?.Trim() ?? string.Empty;
        if (vCpus < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(vCpus));
        }

        if (vCpusAvailable < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(vCpusAvailable));
        }

        if (memoryGiB < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(memoryGiB));
        }

        if (gpuCount < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(gpuCount));
        }

        VCpus = vCpus;
        VCpusAvailable = vCpusAvailable;
        MemoryGiB = memoryGiB;
        GpuCount = gpuCount;
        HyperVGenerations = RecordLists.Copy(
            (hyperVGenerations ?? [])
                .Select(generation => generation.Trim().ToUpperInvariant())
                .Where(generation => generation.Length > 0)
                .Distinct(StringComparer.Ordinal)
                .OrderBy(generation => generation, StringComparer.Ordinal));
        Architecture = architecture;
        TrustedLaunchDisabled = trustedLaunchDisabled;
        ConfidentialComputing = confidentialComputing;
        SupportsScsi = supportsScsi;
        SupportsNvme = supportsNvme;
        PremiumIo = premiumIo;
        RetirementDate = retirementDate;
        Zones = RecordLists.Copy(
            (zones ?? [])
                .Select(zone => Normalization.RequiredText(zone, nameof(zones)))
                .Distinct(StringComparer.Ordinal)
                .OrderBy(zone => zone, StringComparer.Ordinal));
        Restrictions = RecordLists.Copy(restrictions);
    }

    public string Name { get; }

    /// <summary>
    /// The SKU family. It equals the usage name in the Compute usages API.
    /// </summary>
    public string Family { get; }

    /// <summary>The vCPUs of the base size. Quota counts these.</summary>
    public int VCpus { get; }

    /// <summary>The active vCPUs. A constrained size has fewer.</summary>
    public int VCpusAvailable { get; }

    public decimal MemoryGiB { get; }

    /// <summary>
    /// The GPU count as the catalog reports it. It can be a whole number
    /// for a fraction of a GPU.
    /// </summary>
    public decimal GpuCount { get; }

    public IReadOnlyList<string> HyperVGenerations { get; }

    public CpuArchitecture Architecture { get; }

    public bool TrustedLaunchDisabled { get; }

    public bool ConfidentialComputing { get; }

    public bool SupportsScsi { get; }

    public bool SupportsNvme { get; }

    public bool PremiumIo { get; }

    public DateOnly? RetirementDate { get; }

    /// <summary>
    /// The zones the catalog lists for the size. Zones that the
    /// subscription may not use are still in this list.
    /// </summary>
    public IReadOnlyList<string> Zones { get; }

    public IReadOnlyList<SkuRestriction> Restrictions { get; }

    public bool SupportsGeneration2 =>
        HyperVGenerations.Contains("V2", StringComparer.Ordinal);

    public bool IsLocationRestricted =>
        Restrictions.Any(restriction =>
            restriction.Kind == SkuRestrictionKind.Location);

    public IReadOnlyList<string> RestrictedZones =>
        RecordLists.Copy(
            Restrictions
                .Where(restriction =>
                    restriction.Kind == SkuRestrictionKind.Zone)
                .SelectMany(restriction => restriction.Zones)
                .Distinct(StringComparer.Ordinal)
                .OrderBy(zone => zone, StringComparer.Ordinal));

    /// <summary>
    /// The listed zones minus the zones that are restricted for this
    /// subscription.
    /// </summary>
    public IReadOnlyList<string> AvailableZones
    {
        get
        {
            var restricted = RestrictedZones;
            return RecordLists.Copy(
                Zones.Where(zone =>
                    !restricted.Contains(zone, StringComparer.Ordinal)));
        }
    }
}

public sealed record RegionSkuCatalog
{
    public RegionSkuCatalog(
        string subscriptionId,
        string region,
        IEnumerable<VmSizeInfo> sizes,
        DateTimeOffset retrievedAtUtc,
        int skippedItems = 0)
    {
        ArgumentNullException.ThrowIfNull(sizes);
        if (retrievedAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The retrieval time must be in UTC.",
                nameof(retrievedAtUtc));
        }

        if (skippedItems < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(skippedItems));
        }

        SubscriptionId = Normalization.SubscriptionId(
            subscriptionId,
            nameof(subscriptionId));
        Region = Normalization.Region(region, nameof(region));
        var ordered = sizes
            .OrderBy(size => size.Name, StringComparer.OrdinalIgnoreCase)
            .ToArray();
        var duplicate = ordered
            .GroupBy(size => size.Name, StringComparer.OrdinalIgnoreCase)
            .FirstOrDefault(group => group.Count() > 1);
        if (duplicate is not null)
        {
            throw new ArgumentException(
                $"The size '{duplicate.Key}' occurs more than once.",
                nameof(sizes));
        }

        Sizes = Array.AsReadOnly(ordered);
        RetrievedAtUtc = retrievedAtUtc;
        SkippedItems = skippedItems;
    }

    public string SubscriptionId { get; }

    public string Region { get; }

    public IReadOnlyList<VmSizeInfo> Sizes { get; }

    public DateTimeOffset RetrievedAtUtc { get; }

    /// <summary>
    /// The VM items that the parser could not use, for example because
    /// they have no vCPU count.
    /// </summary>
    public int SkippedItems { get; }
}
