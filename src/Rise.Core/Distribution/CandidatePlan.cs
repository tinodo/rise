namespace Rise.Core.Distribution;

public enum PlanOutcome
{
    /// <summary>The plan meets the target within all limits.</summary>
    FeasibleWithTarget,

    /// <summary>
    /// The plan fits, but under the target probability or over the
    /// cost ceiling. A human decides.
    /// </summary>
    FeasibleBelowTarget,

    /// <summary>
    /// A required fact is missing, for example canary evidence or the
    /// envelope of an egress path. No tranche starts.
    /// </summary>
    NotQualified,

    /// <summary>
    /// The maximum under the quota, the subnets and the other limits is
    /// below the required number of VMs.
    /// </summary>
    Infeasible,
}

public enum ScenarioLevel
{
    Zone,
    SizeInRegion,
    Region,
}

public sealed record CandidateAllocation(PlanCandidate Candidate, long Vms);

/// <summary>
/// What is left when the worst shared failure domain of one level falls
/// out completely. Zone numbers can map to different physical zones per
/// subscription. A zone domain is therefore one zone of one subscription
/// when a region holds the VMs of one subscription. When a region holds
/// the VMs of several subscriptions, the zone domain is the worst case:
/// the largest zone of every subscription falls out together.
/// </summary>
public sealed record ScenarioResult(
    ScenarioLevel Level,
    string Domain,
    long LostVms,
    long RemainingVms,
    long DomainsBreachingTheRequirement,
    long HeadroomOutsideDomain,
    bool SurvivesWithoutHeadroom,
    bool RecoverableWithinQuota);

public sealed record CandidatePlan
{
    public CandidatePlan(
        PlanOutcome outcome,
        long requiredVms,
        long totalVms,
        double probability,
        double targetProbability,
        IEnumerable<CandidateAllocation> allocations,
        decimal expectedCost,
        decimal? conservativeCost,
        string currency,
        long maximumByFilling,
        long maximumUpperBound,
        IEnumerable<ScenarioResult> scenarios,
        IEnumerable<PlanFinding> findings)
    {
        Outcome = outcome;
        RequiredVms = requiredVms;
        TotalVms = totalVms;
        Probability = probability;
        TargetProbability = targetProbability;
        Allocations = RecordLists.Copy(allocations);
        ExpectedCost = expectedCost;
        ConservativeCost = conservativeCost;
        Currency = currency;
        MaximumByFilling = maximumByFilling;
        MaximumUpperBound = maximumUpperBound;
        Scenarios = RecordLists.Copy(scenarios);
        Findings = RecordLists.Copy(findings);
    }

    public PlanOutcome Outcome { get; }

    public long RequiredVms { get; }

    /// <summary>The VMs the plan creates, including the extra VMs.</summary>
    public long TotalVms { get; }

    /// <summary>The VMs on top of the required VMs. Never negative.</summary>
    public long ExtraVms => Math.Max(0, TotalVms - RequiredVms);

    /// <summary>
    /// The VMs that are missing when the required VMs do not fit.
    /// </summary>
    public long ShortfallVms => Math.Max(0, RequiredVms - TotalVms);

    /// <summary>
    /// True when the plan meets the target, has no gaps and is not larger
    /// than what a proof has shown. Any other plan starts only after a
    /// human has recorded a choice.
    /// </summary>
    public bool CanStartWithoutDecision =>
        Outcome == PlanOutcome.FeasibleWithTarget
        && !Findings.Any(finding =>
            finding.Kind == PlanFindingKind.NotProvenAtScale);

    /// <summary>
    /// The probability that enough VMs are ready when single VMs fail
    /// independently per region and size (the beta-binomial model).
    /// </summary>
    public double Probability { get; }

    public double TargetProbability { get; }

    /// <summary>
    /// The VMs in the order in which they are requested: the cheapest
    /// first. The VMs of one size in one subnet follow each other, by zone.
    /// </summary>
    public IReadOnlyList<CandidateAllocation> Allocations { get; }

    /// <summary>The cost at the expected (Linux) price.</summary>
    public decimal ExpectedCost { get; }

    /// <summary>
    /// The cost at the conservative (Windows) price, or null when a
    /// conservative price is missing for a used candidate.
    /// </summary>
    public decimal? ConservativeCost { get; }

    public string Currency { get; }

    /// <summary>
    /// The VMs that the filling rule can place: a lower bound of the
    /// true maximum.
    /// </summary>
    public long MaximumByFilling { get; }

    /// <summary>An upper bound of the true maximum.</summary>
    public long MaximumUpperBound { get; }

    public IReadOnlyList<ScenarioResult> Scenarios { get; }

    public IReadOnlyList<PlanFinding> Findings { get; }
}
