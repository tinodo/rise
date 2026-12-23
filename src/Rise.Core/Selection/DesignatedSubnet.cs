using System.Text.RegularExpressions;

namespace Rise.Core.Selection;

public enum SubnetProof
{
    /// <summary>No valid canary evidence yet.</summary>
    NotProven,

    /// <summary>A valid canary proved the network.</summary>
    Proven,

    /// <summary>The canary or the intake failed.</summary>
    Failed,
}

/// <summary>
/// What the network team states about one shared egress path. The
/// concurrent limit is the number of VMs that RISE may keep active on
/// the path; the two rates belong to the tranche scheduling. A missing
/// limit is not a limit but a gap.
/// </summary>
public sealed record EgressEnvelope
{
    public EgressEnvelope(
        long? maxConcurrentVms = null,
        long? maxNewVmsPerMinute = null,
        long? maxRegistrationsPerMinute = null)
    {
        if (maxConcurrentVms is < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(maxConcurrentVms));
        }

        if (maxNewVmsPerMinute is < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(maxNewVmsPerMinute));
        }

        if (maxRegistrationsPerMinute is < 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxRegistrationsPerMinute));
        }

        MaxConcurrentVms = maxConcurrentVms;
        MaxNewVmsPerMinute = maxNewVmsPerMinute;
        MaxRegistrationsPerMinute = maxRegistrationsPerMinute;
    }

    public long? MaxConcurrentVms { get; }

    public long? MaxNewVmsPerMinute { get; }

    public long? MaxRegistrationsPerMinute { get; }

    /// <summary>
    /// True when the network team stated all three limits. A path with a
    /// missing limit is a gap: the missing limit is not a limit of zero or
    /// of infinity, it is not known.
    /// </summary>
    public bool IsComplete =>
        MaxConcurrentVms is not null
        && MaxNewVmsPerMinute is not null
        && MaxRegistrationsPerMinute is not null;

    /// <summary>
    /// The limits of one egress path that several subnets share: for every
    /// limit the smallest value that one of the subnets states.
    /// </summary>
    public static EgressEnvelope Combine(IEnumerable<EgressEnvelope?> envelopes)
    {
        ArgumentNullException.ThrowIfNull(envelopes);
        var stated = envelopes.OfType<EgressEnvelope>().ToArray();
        return new EgressEnvelope(
            Smallest(stated.Select(item => item.MaxConcurrentVms)),
            Smallest(stated.Select(item => item.MaxNewVmsPerMinute)),
            Smallest(stated.Select(item => item.MaxRegistrationsPerMinute)));
    }

    private static long? Smallest(IEnumerable<long?> values)
    {
        var present = values.OfType<long>().ToArray();
        return present.Length == 0 ? null : present.Min();
    }
}

/// <summary>
/// An existing subnet that a human designates. The subnet decides the
/// subscription and the region of the VMs.
/// </summary>
public sealed record DesignatedSubnet
{
    private static readonly Regex IdPattern = new(
        "^/subscriptions/(?<sub>[^/]+)/resourceGroups/(?<rg>[^/]+)"
            + "/providers/Microsoft\\.Network/virtualNetworks/(?<vnet>[^/]+)"
            + "/subnets/(?<subnet>[^/]+)$",
        RegexOptions.CultureInvariant | RegexOptions.IgnoreCase,
        TimeSpan.FromMilliseconds(250));

    public DesignatedSubnet(
        string resourceId,
        string region,
        string egressPath,
        EgressEnvelope? envelope,
        long? maxVms,
        SubnetProof proof,
        long ipLimit,
        long ipCurrent,
        long ipPlannedUnconfirmed = 0,
        SubnetIntake? intake = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(resourceId);
        var match = IdPattern.Match(resourceId.Trim());
        if (!match.Success)
        {
            throw new ArgumentException(
                "A subnet ID must have the form "
                + "/subscriptions/{id}/resourceGroups/{group}/providers/"
                + "Microsoft.Network/virtualNetworks/{vnet}/subnets/{subnet}.",
                nameof(resourceId));
        }

        if (!Enum.IsDefined(proof))
        {
            throw new ArgumentOutOfRangeException(nameof(proof));
        }

        if (maxVms is < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(maxVms));
        }

        if (ipLimit < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(ipLimit));
        }

        if (ipCurrent < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(ipCurrent));
        }

        if (ipPlannedUnconfirmed < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(ipPlannedUnconfirmed));
        }

        SubscriptionId = Normalization.SubscriptionId(
            match.Groups["sub"].Value,
            nameof(resourceId));
        ResourceGroup = match.Groups["rg"].Value;
        VirtualNetwork = match.Groups["vnet"].Value;
        Subnet = match.Groups["subnet"].Value;
        Region = Normalization.Region(region, nameof(region));
        StableId = string.Concat(
            "/subscriptions/",
            SubscriptionId,
            "/resourcegroups/",
            ResourceGroup,
            "/providers/microsoft.network/virtualnetworks/",
            VirtualNetwork,
            "/subnets/",
            Subnet).ToLowerInvariant();
        EgressPath = string.IsNullOrWhiteSpace(egressPath)
            ? StableId
            : egressPath.Trim().ToLowerInvariant();
        Envelope = envelope;
        MaxVms = maxVms;
        Proof = proof;
        IpLimit = ipLimit;
        IpCurrent = ipCurrent;
        IpPlannedUnconfirmed = ipPlannedUnconfirmed;
        Intake = intake;
    }

    public string SubscriptionId { get; }

    public string ResourceGroup { get; }

    public string VirtualNetwork { get; }

    public string Subnet { get; }

    /// <summary>The region of the virtual network.</summary>
    public string Region { get; }

    /// <summary>The lowercase subnet ID that identifies the subnet.</summary>
    public string StableId { get; }

    /// <summary>
    /// The shared egress path. Subnets with the same path share the
    /// same limits. A subnet without a stated path is its own path.
    /// </summary>
    public string EgressPath { get; }

    public EgressEnvelope? Envelope { get; }

    public long? MaxVms { get; }

    public SubnetProof Proof { get; }

    /// <summary>The usable addresses (VNet usages: limit).</summary>
    public long IpLimit { get; }

    /// <summary>The addresses in use (VNet usages: current value).</summary>
    public long IpCurrent { get; }

    /// <summary>
    /// Addresses that RISE planned for other work and has not yet seen
    /// in the usages.
    /// </summary>
    public long IpPlannedUnconfirmed { get; }

    /// <summary>
    /// What the collector read about the subnet and its virtual network
    /// besides the addresses, or null when the catalog has none.
    /// </summary>
    public SubnetIntake? Intake { get; }

    /// <summary>
    /// The addresses that Azure shows as free: the limit minus what is in
    /// use.
    /// </summary>
    public long FreeIpAddresses => Math.Max(0, IpLimit - IpCurrent);

    /// <summary>
    /// The addresses that RISE keeps free: at least
    /// <paramref name="reserveMinimum"/> addresses and
    /// <paramref name="reservePercent"/> of the limit.
    /// </summary>
    public long IpReserve(
        long reserveMinimum,
        double reservePercent)
    {
        if (reserveMinimum < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(reserveMinimum));
        }

        if (!double.IsFinite(reservePercent)
            || reservePercent < 0
            || reservePercent > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(reservePercent));
        }

        return Math.Max(
            reserveMinimum,
            (long)Math.Ceiling(IpLimit * reservePercent));
    }

    /// <summary>
    /// The addresses RISE may use: the limit minus what is in use, minus
    /// what is planned but unconfirmed, minus the reserve (see
    /// <see cref="IpReserve"/>).
    /// </summary>
    public long UsableIpAddresses(
        long reserveMinimum,
        double reservePercent)
    {
        return Math.Max(
            0,
            IpLimit
                - IpCurrent
                - IpPlannedUnconfirmed
                - IpReserve(reserveMinimum, reservePercent));
    }
}
