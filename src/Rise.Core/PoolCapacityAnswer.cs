namespace Rise.Core;

public sealed record PoolKey
{
    public PoolKey(
        string subscriptionId,
        string region,
        string zone,
        string vmSize)
    {
        SubscriptionId = Normalization.SubscriptionId(
            subscriptionId,
            nameof(subscriptionId));
        Region = Normalization.Region(region, nameof(region));
        Zone = Normalization.RequiredText(zone, nameof(zone));
        VmSize = Normalization.VmSize(vmSize, nameof(vmSize));
    }

    public string SubscriptionId { get; }

    public string Region { get; }

    public string Zone { get; }

    public string VmSize { get; }

    public string StableId =>
        $"{SubscriptionId}|{Region}|{Zone}|{VmSize}";

    public override string ToString() => StableId;
}

public sealed record PoolCapacityAnswer
{
    public PoolCapacityAnswer(
        PoolKey key,
        string equivalenceClass,
        string vmFamily,
        long freeQuotaVCpus,
        int vCpusPerVm,
        bool hasEntitlement,
        bool restricted,
        bool policyAllowed,
        bool imageReplicaReady,
        bool subnetProven,
        bool residencyAllowed,
        decimal pricePerHourUsd,
        string priceSource,
        DateTimeOffset priceTimestampUtc,
        DateTimeOffset assessedAtUtc,
        long validitySeconds,
        long? quotaOrAccessRequestDeadlineUtcUnixSeconds = null,
        string? bindingLimitation = null)
    {
        ArgumentNullException.ThrowIfNull(key);
        ArgumentException.ThrowIfNullOrWhiteSpace(equivalenceClass);
        ArgumentException.ThrowIfNullOrWhiteSpace(vmFamily);
        if (freeQuotaVCpus < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(freeQuotaVCpus));
        }

        if (vCpusPerVm <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(vCpusPerVm));
        }

        if (pricePerHourUsd < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(pricePerHourUsd));
        }

        ArgumentException.ThrowIfNullOrWhiteSpace(priceSource);
        if (priceTimestampUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The price timestamp must be in UTC.",
                nameof(priceTimestampUtc));
        }

        if (assessedAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The assessment timestamp must be in UTC.",
                nameof(assessedAtUtc));
        }

        if (validitySeconds <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(validitySeconds));
        }

        if (quotaOrAccessRequestDeadlineUtcUnixSeconds is <= 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(quotaOrAccessRequestDeadlineUtcUnixSeconds));
        }

        Key = key;
        EquivalenceClass = equivalenceClass.Trim();
        VmFamily = vmFamily.Trim();
        FreeQuotaVCpus = freeQuotaVCpus;
        VCpusPerVm = vCpusPerVm;
        HasEntitlement = hasEntitlement;
        Restricted = restricted;
        PolicyAllowed = policyAllowed;
        ImageReplicaReady = imageReplicaReady;
        SubnetProven = subnetProven;
        ResidencyAllowed = residencyAllowed;
        PricePerHourUsd = pricePerHourUsd;
        PriceSource = priceSource.Trim();
        PriceTimestampUtc = priceTimestampUtc;
        AssessedAtUtc = assessedAtUtc;
        ValiditySeconds = validitySeconds;
        QuotaOrAccessRequestDeadlineUtcUnixSeconds =
            quotaOrAccessRequestDeadlineUtcUnixSeconds;
        BindingLimitation = bindingLimitation?.Trim();
    }

    public PoolKey Key { get; }

    public string EquivalenceClass { get; }

    public string VmFamily { get; }

    public long FreeQuotaVCpus { get; }

    public int VCpusPerVm { get; }

    public bool HasEntitlement { get; }

    public bool Restricted { get; }

    public bool PolicyAllowed { get; }

    public bool ImageReplicaReady { get; }

    public bool SubnetProven { get; }

    public bool ResidencyAllowed { get; }

    public decimal PricePerHourUsd { get; }

    public string PriceSource { get; }

    public DateTimeOffset PriceTimestampUtc { get; }

    public DateTimeOffset AssessedAtUtc { get; }

    public long ValiditySeconds { get; }

    public long? QuotaOrAccessRequestDeadlineUtcUnixSeconds { get; }

    public string? BindingLimitation { get; }

    public long MaximumHostsByQuota => FreeQuotaVCpus / VCpusPerVm;

    public bool IsFreshAt(DateTimeOffset utc)
    {
        if (utc.Offset != TimeSpan.Zero || utc < AssessedAtUtc)
        {
            return false;
        }

        return (utc - AssessedAtUtc).TotalSeconds
            <= ValiditySeconds;
    }
}
