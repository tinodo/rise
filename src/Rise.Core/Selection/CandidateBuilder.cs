namespace Rise.Core.Selection;

public enum CandidateExclusionReason
{
    /// <summary>No SKU catalog for the subscription and region.</summary>
    NoCatalog,

    /// <summary>No usages for the subscription and region.</summary>
    NoQuotaSnapshot,

    /// <summary>The intake or the canary failed for the subnet.</summary>
    SubnetFailed,

    /// <summary>
    /// The subnet has no usable addresses left: none after the addresses
    /// in use, the addresses planned for other work and the reserve.
    /// </summary>
    SubnetFull,

    /// <summary>The whole region is closed for the subscription.</summary>
    LocationRestricted,

    /// <summary>Every zone of the size is closed for the subscription.</summary>
    AllZonesRestricted,

    /// <summary>
    /// The size has no zones and the zone policy forbids a regional
    /// request.
    /// </summary>
    RegionalNotAllowed,

    /// <summary>The regional vCPU total has no room for one VM.</summary>
    NoRegionalQuota,

    /// <summary>The family limit has no room for one VM.</summary>
    NoFamilyQuota,

    /// <summary>No hourly price for the size in the region.</summary>
    NoPrice,

    /// <summary>
    /// None of the designated images supports a disk controller that the
    /// size supports.
    /// </summary>
    NoCompatibleImage,

    /// <summary>
    /// None of the designated images has a replica in the region of the
    /// subnet, so no VM can start there.
    /// </summary>
    NoImageInRegion,

    /// <summary>
    /// The intake read that the subnet is not in the state Succeeded in
    /// Azure, or that Azure gives no state.
    /// </summary>
    SubnetNotReady,

    /// <summary>
    /// The intake read that the subnet is delegated to a service. RISE does
    /// not place VMs there.
    /// </summary>
    SubnetDelegated,
}

/// <summary>
/// One way to place a VM: a subnet, a zone and a size. The subscription
/// and the region follow from the subnet. The image and the disk
/// controller follow from the size and the designated images.
/// </summary>
public sealed record Candidate
{
    public const string RegionalZone = "none";

    public Candidate(
        DesignatedSubnet subnet,
        string zone,
        VmSizeInfo size,
        VmPrice price,
        ImageInfo? image = null,
        DiskController controller = DiskController.Scsi)
    {
        Subnet = subnet ?? throw new ArgumentNullException(nameof(subnet));
        Zone = Normalization.RequiredText(zone, nameof(zone));
        Size = size ?? throw new ArgumentNullException(nameof(size));
        Price = price ?? throw new ArgumentNullException(nameof(price));
        Image = image ?? ImageInfo.ScsiOnly;
        Controller = controller;
    }

    public DesignatedSubnet Subnet { get; }

    /// <summary>A zone number, or <see cref="RegionalZone"/>.</summary>
    public string Zone { get; }

    public VmSizeInfo Size { get; }

    public VmPrice Price { get; }

    /// <summary>
    /// The image that the VM runs: the first designated image that has a
    /// disk controller in common with the size.
    /// </summary>
    public ImageInfo Image { get; }

    /// <summary>The disk controller that the VM asks for.</summary>
    public DiskController Controller { get; }

    public string SubscriptionId => Subnet.SubscriptionId;

    public string Region => Subnet.Region;

    public string Id => FormattableString.Invariant(
        $"{Subnet.StableId}|{Zone}|{Size.Name.ToLowerInvariant()}");

    public bool NeedsCanary => Subnet.Proof != SubnetProof.Proven;
}

public sealed record CandidateExclusion(
    string SubnetId,
    string SizeName,
    string Zone,
    CandidateExclusionReason Reason);

/// <summary>
/// What the size selection and the exclusions leave for one
/// subscription and region, for one subnet. It is the table that shows
/// how the selection narrows down.
/// </summary>
public sealed record RegionSummary(
    string SubscriptionId,
    string Region,
    int CatalogSizes,
    int FitSizes,
    int LocationRestricted,
    int NoQuota,
    int NoPrice,
    int RemainingSizes,
    int SizesWithoutZones,
    int SizeZoneCandidates);

public sealed record CandidateSet
{
    public CandidateSet(
        IEnumerable<Candidate> candidates,
        IEnumerable<CandidateExclusion> exclusions,
        IEnumerable<RegionSummary> summaries,
        IEnumerable<DesignatedSubnet> subnets)
    {
        Candidates = RecordLists.Copy(
            candidates.OrderBy(candidate => candidate.Id, StringComparer.Ordinal));
        Exclusions = RecordLists.Copy(exclusions);
        Summaries = RecordLists.Copy(summaries);
        Subnets = RecordLists.Copy(subnets);
    }

    public IReadOnlyList<Candidate> Candidates { get; }

    public IReadOnlyList<CandidateExclusion> Exclusions { get; }

    public IReadOnlyList<RegionSummary> Summaries { get; }

    public IReadOnlyList<DesignatedSubnet> Subnets { get; }
}

/// <summary>
/// Step 3: candidates from the fitting sizes, the designated subnets,
/// the restrictions, the quota and the prices. No region is excluded
/// because a list says so. Only the data of Azure and the state of the
/// subnet exclude a candidate.
/// </summary>
public static class CandidateBuilder
{
    public static CandidateSet Build(
        WorkloadRequirements requirements,
        IEnumerable<DesignatedSubnet> subnets,
        IEnumerable<RegionSkuCatalog> catalogs,
        IEnumerable<QuotaSnapshot> quotas,
        IEnumerable<PriceBook> prices,
        SizeClassification? classification = null,
        long subnetReserveMinimumIps = 0,
        double subnetReservePercent = 0,
        IEnumerable<ImageInfo>? images = null)
    {
        ArgumentNullException.ThrowIfNull(requirements);
        ArgumentNullException.ThrowIfNull(subnets);
        ArgumentNullException.ThrowIfNull(catalogs);
        ArgumentNullException.ThrowIfNull(quotas);
        ArgumentNullException.ThrowIfNull(prices);
        var data = classification ?? SizeClassification.Default;

        // Without a designated image the requirements decide: SCSI unless
        // they say that an image supports NVMe.
        var imageList = (images ?? []).ToArray();
        if (imageList.Length == 0)
        {
            imageList =
            [
                new ImageInfo(
                    string.Empty,
                    requirements.ImageSupportsScsi,
                    requirements.ImageSupportsNvme),
            ];
        }

        var subnetList = subnets
            .OrderBy(subnet => subnet.StableId, StringComparer.Ordinal)
            .ToArray();
        var duplicateSubnet = subnetList
            .GroupBy(subnet => subnet.StableId, StringComparer.Ordinal)
            .FirstOrDefault(group => group.Count() > 1);
        if (duplicateSubnet is not null)
        {
            throw new ArgumentException(
                $"The subnet '{duplicateSubnet.Key}' occurs more than once.",
                nameof(subnets));
        }

        var catalogByKey = Index(
            catalogs,
            catalog => Key(catalog.SubscriptionId, catalog.Region),
            "catalog");
        var quotaByKey = Index(
            quotas,
            quota => Key(quota.SubscriptionId, quota.Region),
            "quota snapshot");
        var priceByRegion = Index(
            prices,
            book => book.Region,
            "price book");

        var candidates = new List<Candidate>();
        var exclusions = new List<CandidateExclusion>();
        var summaries = new List<RegionSummary>();
        var summarized = new HashSet<string>(StringComparer.Ordinal);
        var selections = new Dictionary<string, SizeSelection>(
            StringComparer.Ordinal);
        foreach (var subnet in subnetList)
        {
            var key = Key(subnet.SubscriptionId, subnet.Region);
            if (!catalogByKey.TryGetValue(key, out var catalog))
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.NoCatalog));
                continue;
            }

            if (!quotaByKey.TryGetValue(key, out var quota))
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.NoQuotaSnapshot));
                continue;
            }

            if (subnet.Proof == SubnetProof.Failed)
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.SubnetFailed));
                continue;
            }

            if (subnet.Intake is { IsSucceeded: false })
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.SubnetNotReady));
                continue;
            }

            if (subnet.Intake is { IsDelegated: true })
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.SubnetDelegated));
                continue;
            }

            if (subnet.UsableIpAddresses(
                subnetReserveMinimumIps,
                subnetReservePercent) <= 0)
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.SubnetFull));
                continue;
            }

            var regionImages = imageList
                .Where(image => image.IsAvailableIn(subnet.Region))
                .ToArray();
            if (regionImages.Length == 0)
            {
                exclusions.Add(new CandidateExclusion(
                    subnet.StableId,
                    "*",
                    "*",
                    CandidateExclusionReason.NoImageInRegion));
                continue;
            }

            if (!selections.TryGetValue(key, out var selection))
            {
                // The images that have a replica here decide which sizes fit
                // here: another region can hold another image.
                selection = SizeSelector.Select(
                    requirements.WithImageSupport(
                        regionImages.Any(image => image.SupportsScsi),
                        regionImages.Any(image => image.SupportsNvme)),
                    catalog.Sizes,
                    data);
                selections[key] = selection;
            }

            priceByRegion.TryGetValue(subnet.Region, out var priceBook);
            var counts = new SummaryCounts();
            foreach (var size in selection.Fitting)
            {
                AddCandidates(
                    requirements,
                    subnet,
                    size,
                    quota,
                    priceBook,
                    regionImages,
                    candidates,
                    exclusions,
                    counts);
            }

            if (summarized.Add(key))
            {
                summaries.Add(new RegionSummary(
                    subnet.SubscriptionId,
                    subnet.Region,
                    catalog.Sizes.Count,
                    selection.Fitting.Count,
                    counts.LocationRestricted,
                    counts.NoQuota,
                    counts.NoPrice,
                    counts.Remaining,
                    counts.WithoutZones,
                    counts.SizeZoneCandidates));
            }
        }

        return new CandidateSet(candidates, exclusions, summaries, subnetList);
    }

    private static void AddCandidates(
        WorkloadRequirements requirements,
        DesignatedSubnet subnet,
        VmSizeInfo size,
        QuotaSnapshot quota,
        PriceBook? priceBook,
        IReadOnlyList<ImageInfo> images,
        List<Candidate> candidates,
        List<CandidateExclusion> exclusions,
        SummaryCounts counts)
    {
        ImageInfo? image = null;
        var controller = DiskController.Scsi;
        foreach (var option in images)
        {
            if (option.ControllerFor(size) is { } found)
            {
                image = option;
                controller = found;
                break;
            }
        }

        if (image is null)
        {
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.NoCompatibleImage);
            return;
        }

        if (size.IsLocationRestricted)
        {
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.LocationRestricted);
            counts.LocationRestricted++;
            return;
        }

        if (quota.FreeRegionalVCpus < size.VCpus)
        {
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.NoRegionalQuota);
            counts.NoQuota++;
            return;
        }

        if (quota.FreeFamilyVCpus(size.Family) < size.VCpus)
        {
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.NoFamilyQuota);
            counts.NoQuota++;
            return;
        }

        counts.Remaining++;
        var zones = size.AvailableZones;
        if (size.Zones.Count == 0)
        {
            counts.WithoutZones++;
        }

        var placements = new List<string>();
        if (zones.Count > 0)
        {
            placements.AddRange(zones);
        }
        else if (size.Zones.Count > 0)
        {
            // Design v3.0 section 4: a size with no allowed zone left is not
            // counted. Whether it works as a regional request is tested
            // apart, and that test does not exist yet.
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.AllZonesRestricted);
            return;
        }
        else if (requirements.ZonePolicy == ZonePolicy.ZonalOnly)
        {
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.RegionalNotAllowed);
            return;
        }
        else
        {
            placements.Add(Candidate.RegionalZone);
        }

        counts.SizeZoneCandidates += placements.Count;
        var price = priceBook?.Find(size.Name);
        if (price is null)
        {
            counts.NoPrice++;
            Exclude(
                exclusions,
                subnet,
                size,
                CandidateExclusionReason.NoPrice);
            return;
        }

        foreach (var zone in placements)
        {
            candidates.Add(new Candidate(subnet, zone, size, price, image, controller));
        }
    }

    private static void Exclude(
        List<CandidateExclusion> exclusions,
        DesignatedSubnet subnet,
        VmSizeInfo size,
        CandidateExclusionReason reason)
    {
        exclusions.Add(new CandidateExclusion(
            subnet.StableId,
            size.Name,
            "*",
            reason));
    }

    private static Dictionary<string, T> Index<T>(
        IEnumerable<T> items,
        Func<T, string> key,
        string what)
    {
        var result = new Dictionary<string, T>(StringComparer.Ordinal);
        foreach (var item in items)
        {
            if (!result.TryAdd(key(item), item))
            {
                throw new ArgumentException(
                    $"The {what} for '{key(item)}' occurs more than once.");
            }
        }

        return result;
    }

    private static string Key(string subscriptionId, string region)
    {
        return FormattableString.Invariant($"{subscriptionId}|{region}");
    }

    private sealed class SummaryCounts
    {
        public int LocationRestricted { get; set; }

        public int NoQuota { get; set; }

        public int NoPrice { get; set; }

        public int Remaining { get; set; }

        public int WithoutZones { get; set; }

        public int SizeZoneCandidates { get; set; }
    }
}
