namespace Rise.Core.Distribution;

/// <summary>
/// The kind of a shared limit. The planner uses the kind to bound the
/// maximum, because the limits of a subscription and a region do not
/// interact with those of another subscription and region.
/// </summary>
public enum BudgetKind
{
    RegionalVCpus,
    FamilyVCpus,
    SubnetAddresses,
    SubnetMaxVms,
    EgressConcurrentVms,
}

/// <summary>
/// One shared limit. Every candidate that uses the limit takes from the
/// same capacity.
/// </summary>
public sealed record CapacityBudget
{
    /// <summary>
    /// The largest capacity that a budget can have. A larger real limit
    /// is the same as no limit for the numbers that RISE plans with.
    /// </summary>
    public const long MaximumCapacity = 1_000_000_000L;

    public CapacityBudget(string id, BudgetKind kind, long capacity)
    {
        Id = Normalization.RequiredText(id, nameof(id));
        if (!Enum.IsDefined(kind))
        {
            throw new ArgumentOutOfRangeException(nameof(kind));
        }

        if (capacity is < 0 or > MaximumCapacity)
        {
            throw new ArgumentOutOfRangeException(nameof(capacity));
        }

        Kind = kind;
        Capacity = capacity;
    }

    public string Id { get; }

    public BudgetKind Kind { get; }

    public long Capacity { get; }
}

/// <summary>What one VM of a candidate takes from a budget.</summary>
public sealed record BudgetUse
{
    public BudgetUse(string budgetId, long weightPerVm = 1)
    {
        BudgetId = Normalization.RequiredText(budgetId, nameof(budgetId));
        if (weightPerVm < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(weightPerVm));
        }

        WeightPerVm = weightPerVm;
    }

    public string BudgetId { get; }

    public long WeightPerVm { get; }
}

/// <summary>
/// One way to place a VM, as the planner sees it: the limits that it
/// uses, its price and the evidence of its cohort.
/// </summary>
public sealed record PlanCandidate
{
    public PlanCandidate(
        string id,
        string subnetId,
        string subscriptionId,
        string region,
        string zone,
        string vmSize,
        string family,
        int vCpus,
        decimal expectedPricePerHour,
        decimal? conservativePricePerHour,
        string currency,
        BufferEvidence evidence,
        bool needsCanary,
        string egressPath,
        bool egressEnvelopeKnown,
        IEnumerable<BudgetUse> uses,
        string? vmSizeName = null,
        string? imageReference = null,
        string diskController = "SCSI")
    {
        ArgumentNullException.ThrowIfNull(evidence);
        ArgumentNullException.ThrowIfNull(uses);
        if (vCpus < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(vCpus));
        }

        if (expectedPricePerHour < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(expectedPricePerHour));
        }

        if (conservativePricePerHour is < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(conservativePricePerHour));
        }

        if (diskController is not ("SCSI" or "NVMe"))
        {
            throw new ArgumentOutOfRangeException(nameof(diskController));
        }

        Id = Normalization.RequiredText(id, nameof(id));
        SubnetId = Normalization.RequiredText(subnetId, nameof(subnetId));
        SubscriptionId = Normalization.SubscriptionId(
            subscriptionId,
            nameof(subscriptionId));
        Region = Normalization.Region(region, nameof(region));
        Zone = Normalization.RequiredText(zone, nameof(zone));
        VmSize = Normalization.VmSize(vmSize, nameof(vmSize));
        Family = Normalization.RequiredText(family, nameof(family));
        VCpus = vCpus;
        ExpectedPricePerHour = expectedPricePerHour;
        ConservativePricePerHour = conservativePricePerHour;
        Currency = Normalization.RequiredText(currency, nameof(currency));
        Evidence = evidence;
        NeedsCanary = needsCanary;
        EgressPath = Normalization.RequiredText(egressPath, nameof(egressPath));
        EgressEnvelopeKnown = egressEnvelopeKnown;
        Uses = RecordLists.Copy(uses);
        VmSizeName = string.IsNullOrWhiteSpace(vmSizeName)
            ? VmSize
            : vmSizeName.Trim();
        ImageReference = imageReference?.Trim() ?? string.Empty;
        DiskController = diskController;
    }

    public string Id { get; }

    public string SubnetId { get; }

    public string SubscriptionId { get; }

    public string Region { get; }

    /// <summary>A zone number, or "none" for a regional placement.</summary>
    public string Zone { get; }

    /// <summary>The size in lower case: the key to compare sizes.</summary>
    public string VmSize { get; }

    /// <summary>The size as Azure spells it, for people to read.</summary>
    public string VmSizeName { get; }

    public string Family { get; }

    public int VCpus { get; }

    /// <summary>The hourly price at the Linux meter.</summary>
    public decimal ExpectedPricePerHour { get; }

    /// <summary>
    /// The hourly price at the Windows meter, or null when Azure shows
    /// none.
    /// </summary>
    public decimal? ConservativePricePerHour { get; }

    public string Currency { get; }

    public BufferEvidence Evidence { get; }

    public bool NeedsCanary { get; }

    public string EgressPath { get; }

    public bool EgressEnvelopeKnown { get; }

    public IReadOnlyList<BudgetUse> Uses { get; }

    /// <summary>
    /// The image that the VM runs, as the plan names it: a marketplace URN
    /// or the resource ID of a gallery image. Empty when no image is
    /// designated.
    /// </summary>
    public string ImageReference { get; }

    /// <summary>The disk controller that the VM asks for: SCSI or NVMe.</summary>
    public string DiskController { get; }

    internal string CohortKey => FormattableString.Invariant(
        $"{Region}|{VmSize}");

    /// <summary>
    /// The zones of one size in one subnet form a group: they differ in
    /// nothing but the zone.
    /// </summary>
    internal string PlacementKey => FormattableString.Invariant(
        $"{SubnetId}|{VmSize}");

    internal bool SamePlacementAs(PlanCandidate other)
    {
        return SubscriptionId == other.SubscriptionId
            && Region == other.Region
            && Family == other.Family
            && VCpus == other.VCpus
            && ExpectedPricePerHour == other.ExpectedPricePerHour
            && ConservativePricePerHour == other.ConservativePricePerHour
            && string.Equals(Currency, other.Currency, StringComparison.Ordinal)
            && NeedsCanary == other.NeedsCanary
            && EgressPath == other.EgressPath
            && EgressEnvelopeKnown == other.EgressEnvelopeKnown
            && ImageReference == other.ImageReference
            && DiskController == other.DiskController
            && Uses.OrderBy(use => use.BudgetId, StringComparer.Ordinal)
                .SequenceEqual(
                    other.Uses.OrderBy(
                        use => use.BudgetId,
                        StringComparer.Ordinal));
    }
}

public sealed record PlannerSettings
{
    public PlannerSettings(
        double billableHours,
        BufferParameters? buffer = null,
        double maxRegionShare = 0.5,
        double maxSizeShare = 0.4,
        decimal? costCeiling = null,
        long provenScaleVms = 0,
        long? maxVmsPerRegionAndImage = 1_000)
    {
        if (!double.IsFinite(billableHours) || billableHours <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(billableHours));
        }

        ValidateShare(maxRegionShare, nameof(maxRegionShare));
        ValidateShare(maxSizeShare, nameof(maxSizeShare));
        if (costCeiling is < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(costCeiling));
        }

        if (provenScaleVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(provenScaleVms));
        }

        if (maxVmsPerRegionAndImage is < 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxVmsPerRegionAndImage));
        }

        BillableHours = billableHours;
        Buffer = buffer ?? BufferParameters.Default;
        MaxRegionShare = maxRegionShare;
        MaxSizeShare = maxSizeShare;
        CostCeiling = costCeiling;
        ProvenScaleVms = provenScaleVms;
        MaxVmsPerRegionAndImage = maxVmsPerRegionAndImage;
    }

    /// <summary>
    /// The planning limit of the design for the VMs of one image version
    /// in one region. It is a planning figure and not a measured limit of
    /// Azure, so a plan above it is not refused: it gets a finding that
    /// says that more tranches or more image versions are needed. Null
    /// means no finding.
    /// </summary>
    public long? MaxVmsPerRegionAndImage { get; }

    /// <summary>The hours that every VM is billed for.</summary>
    public double BillableHours { get; }

    public BufferParameters Buffer { get; }

    /// <summary>
    /// The share of the VMs that one region may hold. The ceiling is
    /// soft: the planner lapses it, and says so, when the VMs do not
    /// fit otherwise.
    /// </summary>
    public double MaxRegionShare { get; }

    /// <summary>
    /// The share of the VMs that one size may hold. Soft, like the
    /// region share.
    /// </summary>
    public double MaxSizeShare { get; }

    /// <summary>The ceiling for the expected cost, or null for none.</summary>
    public decimal? CostCeiling { get; }

    /// <summary>
    /// The number of VMs that a proof has shown. A larger plan gets the
    /// finding "not proven at scale". Zero means that nothing is proven.
    /// </summary>
    public long ProvenScaleVms { get; }

    private static void ValidateShare(double share, string name)
    {
        if (!double.IsFinite(share) || share <= 0 || share > 1)
        {
            throw new ArgumentOutOfRangeException(name);
        }
    }
}

public enum PlanFindingKind
{
    /// <summary>A used subnet has no passed canary.</summary>
    SubnetNotProven,

    /// <summary>The egress path of a used subnet has no envelope.</summary>
    EgressEnvelopeMissing,

    /// <summary>A fact that the caller reported as missing.</summary>
    MissingPrerequisite,

    /// <summary>The soft ceiling per region did not hold.</summary>
    RegionShareLapsed,

    /// <summary>The soft ceiling per size did not hold.</summary>
    SizeShareLapsed,

    /// <summary>The cheap order did not fit and the filling order did.</summary>
    PackingOrderFallback,

    /// <summary>The plan is larger than any proof.</summary>
    NotProvenAtScale,

    /// <summary>The maximum under the limits is too low for the target.</summary>
    BelowTargetByCapacity,

    /// <summary>The cost ceiling holds the plan below the target.</summary>
    BelowTargetByCost,

    /// <summary>
    /// The cost ceiling allows fewer VMs than the buffer policy wants; the
    /// plan still meets the target. Value is the number of VMs of the plan,
    /// OtherValue the number that the policy wanted.
    /// </summary>
    CostCeilingLimitsExtraVms,

    /// <summary>
    /// The VMs that are required alone cost more than the ceiling. Value is
    /// the cost and OtherValue the ceiling, both in hundredths.
    /// </summary>
    CostCeilingExceeded,

    /// <summary>
    /// Subnets without proof or without a complete envelope are left out,
    /// because the qualified subnets are enough. Value is the number of
    /// subnets left out.
    /// </summary>
    UnqualifiedCandidatesLeftOut,

    /// <summary>
    /// Some chosen combinations of region and size have no observations:
    /// the probability uses the prior there. Value is the number of those
    /// combinations, OtherValue the number of chosen combinations.
    /// </summary>
    NoObservations,

    /// <summary>
    /// A region holds more VMs of one image version than the planning
    /// limit of the design. Subject is the region, Value the VMs and
    /// OtherValue the limit.
    /// </summary>
    ImageLimitPerRegion,

    /// <summary>
    /// The plan uses zones of more than one subscription in one region.
    /// Zone numbers can map to different physical zones per subscription,
    /// so the zone scenario assumes the worst case.
    /// </summary>
    ZoneMappingUnknown,

    /// <summary>The buffer policy gives fewer extra VMs than the target needs.</summary>
    BelowTargetByBufferPolicy,

    /// <summary>A used candidate has no conservative price.</summary>
    ConservativePriceMissing,

    /// <summary>
    /// The filling rule places fewer VMs than required and the upper
    /// bound does not rule out that more fit.
    /// </summary>
    MaximumUndetermined,

    /// <summary>The upper bound is below the required number of VMs.</summary>
    MaximumBelowRequired,
}

public sealed record PlanFinding(
    PlanFindingKind Kind,
    string Subject = "",
    long Value = 0,
    long OtherValue = 0);

public sealed record PlanRequest
{
    public PlanRequest(
        long requiredVms,
        IEnumerable<PlanCandidate> candidates,
        IEnumerable<CapacityBudget> budgets,
        PlannerSettings settings,
        IEnumerable<PlanFinding>? additionalGaps = null)
    {
        ArgumentNullException.ThrowIfNull(candidates);
        ArgumentNullException.ThrowIfNull(budgets);
        ArgumentNullException.ThrowIfNull(settings);
        if (requiredVms < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(requiredVms));
        }

        var budgetList = RecordLists.Copy(
            budgets.OrderBy(budget => budget.Id, StringComparer.Ordinal));
        var budgetKinds = new Dictionary<string, BudgetKind>(
            StringComparer.Ordinal);
        foreach (var budget in budgetList)
        {
            if (!budgetKinds.TryAdd(budget.Id, budget.Kind))
            {
                throw new ArgumentException(
                    $"The budget '{budget.Id}' occurs more than once.",
                    nameof(budgets));
            }
        }

        var candidateList = RecordLists.Copy(
            candidates.OrderBy(candidate => candidate.Id, StringComparer.Ordinal));
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var evidenceByCohort = new Dictionary<string, BufferEvidence>(
            StringComparer.Ordinal);
        var firstOfPlacement = new Dictionary<string, PlanCandidate>(
            StringComparer.Ordinal);
        foreach (var candidate in candidateList)
        {
            if (!ids.Add(candidate.Id))
            {
                throw new ArgumentException(
                    $"The candidate '{candidate.Id}' occurs more than once.",
                    nameof(candidates));
            }

            if (!firstOfPlacement.TryAdd(candidate.PlacementKey, candidate)
                && !firstOfPlacement[candidate.PlacementKey]
                    .SamePlacementAs(candidate))
            {
                throw new ArgumentException(
                    $"The candidates '{firstOfPlacement[candidate.PlacementKey].Id}' and '{candidate.Id}' share a subnet and a size but differ in more than the zone.",
                    nameof(candidates));
            }

            var kinds = new HashSet<BudgetKind>();
            foreach (var use in candidate.Uses)
            {
                if (!budgetKinds.TryGetValue(use.BudgetId, out var kind))
                {
                    throw new ArgumentException(
                        $"The candidate '{candidate.Id}' uses the unknown budget '{use.BudgetId}'.",
                        nameof(candidates));
                }

                if (!kinds.Add(kind))
                {
                    throw new ArgumentException(
                        $"The candidate '{candidate.Id}' uses more than one budget of the kind {kind}.",
                        nameof(candidates));
                }
            }

            if (evidenceByCohort.TryGetValue(candidate.CohortKey, out var known))
            {
                if (known != candidate.Evidence)
                {
                    throw new ArgumentException(
                        $"The candidates of cohort '{candidate.CohortKey}' have different evidence.",
                        nameof(candidates));
                }
            }
            else
            {
                evidenceByCohort[candidate.CohortKey] = candidate.Evidence;
            }
        }

        RequiredVms = requiredVms;
        Candidates = candidateList;
        Budgets = budgetList;
        Settings = settings;
        AdditionalGaps = RecordLists.Copy(additionalGaps ?? []);
    }

    public long RequiredVms { get; }

    public IReadOnlyList<PlanCandidate> Candidates { get; }

    public IReadOnlyList<CapacityBudget> Budgets { get; }

    public PlannerSettings Settings { get; }

    /// <summary>
    /// Gaps that the planner cannot see itself, for example a missing
    /// image or a missing role. Each gap makes the outcome "not
    /// qualified".
    /// </summary>
    public IReadOnlyList<PlanFinding> AdditionalGaps { get; }
}
