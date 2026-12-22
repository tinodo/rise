using Rise.Core.Selection;

namespace Rise.Core.Distribution;

public sealed record BudgetSettings
{
    public BudgetSettings(
        long subnetReserveMinimumIps = 10,
        double subnetReservePercent = 0.05)
    {
        if (subnetReserveMinimumIps < 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(subnetReserveMinimumIps));
        }

        if (!double.IsFinite(subnetReservePercent)
            || subnetReservePercent < 0
            || subnetReservePercent > 1)
        {
            throw new ArgumentOutOfRangeException(
                nameof(subnetReservePercent));
        }

        SubnetReserveMinimumIps = subnetReserveMinimumIps;
        SubnetReservePercent = subnetReservePercent;
    }

    /// <summary>
    /// The least number of addresses that RISE leaves free in a subnet.
    /// </summary>
    public long SubnetReserveMinimumIps { get; }

    /// <summary>
    /// The share of the subnet that RISE leaves free, at least the
    /// minimum number of addresses.
    /// </summary>
    public double SubnetReservePercent { get; }

    public static BudgetSettings Default { get; } = new();
}

/// <summary>
/// The first attempts and failures per region and size. A missing entry
/// means that nothing is known and the prior applies.
/// </summary>
public sealed record EvidenceBook
{
    private readonly Dictionary<string, BufferEvidence> _entries;

    public EvidenceBook(
        IEnumerable<(string Region, string VmSize, BufferEvidence Evidence)>? entries = null)
    {
        _entries = new Dictionary<string, BufferEvidence>(
            StringComparer.Ordinal);
        foreach (var (region, vmSize, evidence) in entries ?? [])
        {
            ArgumentNullException.ThrowIfNull(evidence);
            if (!_entries.TryAdd(Key(region, vmSize), evidence))
            {
                throw new ArgumentException(
                    $"The evidence for '{region}' and '{vmSize}' occurs more than once.",
                    nameof(entries));
            }
        }
    }

    public static EvidenceBook Empty { get; } = new();

    public BufferEvidence Find(string region, string vmSize)
    {
        return _entries.TryGetValue(Key(region, vmSize), out var evidence)
            ? evidence
            : BufferEvidence.None;
    }

    private static string Key(string region, string vmSize)
    {
        return FormattableString.Invariant(
            $"{Normalization.Region(region, nameof(region))}|{Normalization.VmSize(vmSize, nameof(vmSize))}");
    }
}

/// <summary>
/// Turns the candidates of step 3 and the limits of step 4 into the
/// request of the planner of step 6: one budget per shared limit.
/// </summary>
public static class PlanInputBuilder
{
    public static (IReadOnlyList<PlanCandidate> Candidates,
        IReadOnlyList<CapacityBudget> Budgets) Build(
        CandidateSet set,
        IEnumerable<QuotaSnapshot> quotas,
        EvidenceBook? evidence = null,
        BudgetSettings? settings = null)
    {
        ArgumentNullException.ThrowIfNull(set);
        ArgumentNullException.ThrowIfNull(quotas);
        var book = evidence ?? EvidenceBook.Empty;
        var limits = settings ?? BudgetSettings.Default;
        var quotaByKey = new Dictionary<string, QuotaSnapshot>(
            StringComparer.Ordinal);
        foreach (var quota in quotas)
        {
            if (!quotaByKey.TryAdd(
                Key(quota.SubscriptionId, quota.Region),
                quota))
            {
                throw new ArgumentException(
                    $"The quota snapshot for '{quota.SubscriptionId}' and '{quota.Region}' occurs more than once.",
                    nameof(quotas));
            }
        }

        var budgets = new SortedDictionary<string, CapacityBudget>(
            StringComparer.Ordinal);
        var candidates = new List<PlanCandidate>();

        // One egress path has one envelope, whichever subnet states it.
        // Every subnet on the path takes from the same budget.
        var pathEnvelopes = set.Subnets
            .GroupBy(subnet => subnet.EgressPath, StringComparer.Ordinal)
            .ToDictionary(
                group => group.Key,
                group => EgressEnvelope.Combine(
                    group.Select(subnet => subnet.Envelope)),
                StringComparer.Ordinal);
        foreach (var candidate in set.Candidates)
        {
            var key = Key(candidate.SubscriptionId, candidate.Region);
            if (!quotaByKey.TryGetValue(key, out var quota))
            {
                throw new ArgumentException(
                    $"No quota snapshot for '{candidate.SubscriptionId}' and '{candidate.Region}'.",
                    nameof(quotas));
            }

            var size = candidate.Size;
            var subnet = candidate.Subnet;
            var uses = new List<BudgetUse>();
            uses.Add(Use(
                budgets,
                FormattableString.Invariant(
                    $"quota-region|{candidate.SubscriptionId}|{candidate.Region}"),
                BudgetKind.RegionalVCpus,
                quota.FreeRegionalVCpus,
                size.VCpus));
            uses.Add(Use(
                budgets,
                FormattableString.Invariant(
                    $"quota-family|{candidate.SubscriptionId}|{candidate.Region}|{size.Family.ToLowerInvariant()}"),
                BudgetKind.FamilyVCpus,
                quota.FreeFamilyVCpus(size.Family),
                size.VCpus));
            uses.Add(Use(
                budgets,
                $"subnet-ips|{subnet.StableId}",
                BudgetKind.SubnetAddresses,
                subnet.UsableIpAddresses(
                    limits.SubnetReserveMinimumIps,
                    limits.SubnetReservePercent),
                1));
            if (subnet.MaxVms is { } maxVms)
            {
                uses.Add(Use(
                    budgets,
                    $"subnet-max|{subnet.StableId}",
                    BudgetKind.SubnetMaxVms,
                    maxVms,
                    1));
            }

            var envelope = pathEnvelopes[subnet.EgressPath];
            var envelopeKnown = envelope.IsComplete;
            if (envelope.MaxConcurrentVms is { } concurrent)
            {
                uses.Add(Use(
                    budgets,
                    $"egress|{subnet.EgressPath}",
                    BudgetKind.EgressConcurrentVms,
                    concurrent,
                    1));
            }

            candidates.Add(new PlanCandidate(
                candidate.Id,
                subnet.StableId,
                candidate.SubscriptionId,
                candidate.Region,
                candidate.Zone,
                size.Name,
                size.Family,
                size.VCpus,
                candidate.Price.ExpectedPerHour,
                candidate.Price.ConservativePerHour,
                candidate.Price.Currency,
                book.Find(candidate.Region, size.Name),
                candidate.NeedsCanary,
                subnet.EgressPath,
                envelopeKnown,
                uses,
                size.Name,
                candidate.Image.Reference,
                candidate.Controller == DiskController.Nvme ? "NVMe" : "SCSI"));
        }

        return (candidates, budgets.Values.ToArray());
    }

    private static BudgetUse Use(
        SortedDictionary<string, CapacityBudget> budgets,
        string id,
        BudgetKind kind,
        long capacity,
        long weight)
    {
        capacity = Math.Min(capacity, CapacityBudget.MaximumCapacity);
        if (budgets.TryGetValue(id, out var existing))
        {
            if (existing.Capacity != capacity)
            {
                budgets[id] = new CapacityBudget(
                    id,
                    kind,
                    Math.Min(existing.Capacity, capacity));
            }
        }
        else
        {
            budgets[id] = new CapacityBudget(id, kind, capacity);
        }

        return new BudgetUse(id, weight);
    }

    private static string Key(string subscriptionId, string region)
    {
        return FormattableString.Invariant($"{subscriptionId}|{region}");
    }
}
