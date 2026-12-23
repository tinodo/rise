using Rise.Core.Selection;

namespace Rise.Core.Tests.Selection;

/// <summary>Synthetic data for the selection and distribution tests.</summary>
internal static class SelectionTestData
{
    public const string SubscriptionA = "00000000-0000-0000-0000-000000000101";

    public const string SubscriptionB = "00000000-0000-0000-0000-000000000102";

    public const string DsFamily = "standardDSv5Family";

    public const string DasFamily = "standardDASv5Family";

    public static DateTimeOffset Retrieved { get; } =
        new(2026, 12, 21, 12, 0, 0, TimeSpan.Zero);

    public static VmSizeInfo Size(
        string name = "Standard_D4s_v5",
        string family = DsFamily,
        int vCpus = 4,
        int? vCpusAvailable = null,
        decimal memoryGiB = 16,
        decimal gpuCount = 0,
        string[]? generations = null,
        CpuArchitecture architecture = CpuArchitecture.X64,
        bool trustedLaunchDisabled = false,
        bool confidential = false,
        bool scsi = true,
        bool nvme = false,
        bool premiumIo = true,
        DateOnly? retirement = null,
        string[]? zones = null,
        SkuRestriction[]? restrictions = null)
    {
        return new VmSizeInfo(
            name,
            family,
            vCpus,
            vCpusAvailable ?? vCpus,
            memoryGiB,
            gpuCount,
            generations ?? ["V1", "V2"],
            architecture,
            trustedLaunchDisabled,
            confidential,
            scsi,
            nvme,
            premiumIo,
            retirement,
            zones ?? ["1", "2", "3"],
            restrictions);
    }

    public static string SubnetId(string subscriptionId, string name)
    {
        return $"/subscriptions/{subscriptionId}/resourceGroups/rg-network"
            + $"/providers/Microsoft.Network/virtualNetworks/vnet-{name}"
            + "/subnets/avd";
    }

    /// <summary>
    /// A designated subnet. A null <paramref name="concurrentVms"/> means
    /// that the network team gave no envelope for the egress path.
    /// </summary>
    public static DesignatedSubnet Subnet(
        string name,
        string region,
        string subscriptionId = SubscriptionA,
        string? egressPath = null,
        long? concurrentVms = 500,
        long? maxVms = null,
        SubnetProof proof = SubnetProof.Proven,
        long ipLimit = 251,
        long ipCurrent = 0,
        long ipPlanned = 0,
        SubnetIntake? intake = null)
    {
        return new DesignatedSubnet(
            SubnetId(subscriptionId, name),
            region,
            egressPath ?? string.Empty,
            concurrentVms is { } limit ? new EgressEnvelope(limit, 60, 120) : null,
            maxVms,
            proof,
            ipLimit,
            ipCurrent,
            ipPlanned,
            intake);
    }

    public static QuotaSnapshot Quota(
        string region,
        long regionalLimit = 1_000,
        long regionalCurrent = 0,
        string subscriptionId = SubscriptionA,
        (string Family, long Limit, long Current)[]? families = null)
    {
        var rows = new Dictionary<string, UsageRow>(
            StringComparer.OrdinalIgnoreCase)
        {
            [QuotaSnapshot.RegionalTotalName] =
                new(regionalLimit, regionalCurrent),
        };
        foreach (var (family, limit, current) in families ?? [])
        {
            rows[family] = new UsageRow(limit, current);
        }

        return new QuotaSnapshot(subscriptionId, region, rows, Retrieved);
    }

    public static PriceBook Prices(
        string region,
        params (string Size, decimal Price)[] entries)
    {
        var prices = entries.ToDictionary(
            entry => entry.Size,
            entry => new VmPrice(entry.Price, entry.Price * 1.5m, "USD"),
            StringComparer.OrdinalIgnoreCase);
        return new PriceBook(region, prices, 0, Retrieved);
    }

    public static RegionSkuCatalog Catalog(
        string region,
        string subscriptionId,
        params VmSizeInfo[] sizes)
    {
        return new RegionSkuCatalog(
            subscriptionId,
            region,
            sizes,
            Retrieved);
    }

    public static SkuRestriction ZoneRestriction(params string[] zones)
    {
        return new SkuRestriction(
            SkuRestrictionKind.Zone,
            zones,
            "NotAvailableForSubscription");
    }

    public static SkuRestriction LocationRestriction()
    {
        return new SkuRestriction(
            SkuRestrictionKind.Location,
            [],
            "NotAvailableForSubscription");
    }
}
