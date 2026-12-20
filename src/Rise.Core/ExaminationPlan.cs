namespace Rise.Core;

public enum BufferPlanStatus
{
    TargetMet,
    BelowTarget,
    InsufficientBaseCapacity,
}

public enum FailureDomain
{
    Zone,
    Region,
    Subscription,
    VmFamily,
}

public sealed record PlanDecision(
    string Subject,
    string Choice,
    string RuleOrParameter);

public sealed record PoolDisposition
{
    public PoolDisposition(
        PoolCapacityAnswer pool,
        bool eligible,
        IEnumerable<string> reasonCodes,
        decimal expectedCostPerPlaceUsd)
    {
        Pool = pool ?? throw new ArgumentNullException(nameof(pool));
        Eligible = eligible;
        ReasonCodes = RecordLists.Copy(reasonCodes);
        ExpectedCostPerPlaceUsd = expectedCostPerPlaceUsd;
    }

    public PoolCapacityAnswer Pool { get; }

    public bool Eligible { get; }

    public IReadOnlyList<string> ReasonCodes { get; }

    public decimal ExpectedCostPerPlaceUsd { get; }
}

public sealed record PlannedHostPool(
    int Number,
    int HostCount,
    string RuleOrParameter);

public sealed record PlannedBatch(
    int Sequence,
    int Tranche,
    PoolKey Pool,
    long PlannedPlaces,
    long AttemptVms,
    double ReleaseOffsetSeconds,
    DateTimeOffset? ReleaseAtUtc);

public sealed record SeatGroupAllocation(
    string SeatGroupId,
    long PlannedPlaces,
    long HostCount);

public sealed record PoolPlan
{
    public PoolPlan(
        PoolCapacityAnswer pool,
        long plannedPlaces,
        long requiredVms,
        long extraVms,
        BufferEvidence evidence,
        BetaParameters posterior,
        decimal expectedCostPerPlaceUsd,
        IEnumerable<PlannedHostPool> hostPools,
        IEnumerable<SeatGroupAllocation> seatGroups,
        IEnumerable<PlannedBatch> batches,
        IEnumerable<PlanDecision> decisions)
    {
        ArgumentNullException.ThrowIfNull(pool);
        ArgumentNullException.ThrowIfNull(evidence);
        if (plannedPlaces < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(plannedPlaces));
        }

        if (requiredVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(requiredVms));
        }

        if (extraVms < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(extraVms));
        }

        Pool = pool;
        PlannedPlaces = plannedPlaces;
        RequiredVms = requiredVms;
        ExtraVms = extraVms;
        Evidence = evidence;
        Posterior = posterior;
        ExpectedCostPerPlaceUsd = expectedCostPerPlaceUsd;
        HostPools = RecordLists.Copy(hostPools);
        SeatGroups = RecordLists.Copy(seatGroups);
        Batches = RecordLists.Copy(batches);
        Decisions = RecordLists.Copy(decisions);
    }

    public PoolCapacityAnswer Pool { get; }

    public long PlannedPlaces { get; }

    public long RequiredVms { get; }

    public long ExtraVms { get; }

    public long AttemptVms => checked(RequiredVms + ExtraVms);

    public BufferEvidence Evidence { get; }

    public BetaParameters Posterior { get; }

    public decimal ExpectedCostPerPlaceUsd { get; }

    public IReadOnlyList<PlannedHostPool> HostPools { get; }

    public IReadOnlyList<SeatGroupAllocation> SeatGroups { get; }

    public IReadOnlyList<PlannedBatch> Batches { get; }

    public IReadOnlyList<PlanDecision> Decisions { get; }
}

public sealed record PoolBufferAllocation(
    PoolKey Pool,
    long RequiredVms,
    long ExtraVms);

public sealed record BufferPlan
{
    public BufferPlan(
        BufferPlanStatus status,
        long requiredVms,
        long extraVms,
        double successProbability,
        double targetProbability,
        double distanceToTarget,
        IEnumerable<PoolBufferAllocation> allocations,
        string? causeCode,
        string? cause,
        BufferResult? singlePoolPolicyResult,
        long? calculatedExtraVms = null,
        long? startExtraVms = null,
        long? floorExtraVms = null,
        long? policyExtraVms = null)
    {
        if (!double.IsFinite(successProbability)
            || successProbability is < 0 or > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(successProbability));
        }

        if (!double.IsFinite(targetProbability)
            || targetProbability is <= 0 or >= 1)
        {
            throw new ArgumentOutOfRangeException(nameof(targetProbability));
        }

        Status = status;
        RequiredVms = requiredVms;
        ExtraVms = extraVms;
        SuccessProbability = successProbability;
        TargetProbability = targetProbability;
        DistanceToTarget = distanceToTarget;
        Allocations = RecordLists.Copy(allocations);
        CauseCode = causeCode;
        Cause = cause;
        SinglePoolPolicyResult = singlePoolPolicyResult;
        CalculatedExtraVms = calculatedExtraVms
            ?? singlePoolPolicyResult?.CalculatedExtraVms;
        StartExtraVms = startExtraVms
            ?? singlePoolPolicyResult?.StartExtraVms;
        FloorExtraVms = floorExtraVms
            ?? singlePoolPolicyResult?.FloorExtraVms;
        PolicyExtraVms = policyExtraVms
            ?? singlePoolPolicyResult?.ExtraVms;
    }

    public BufferPlanStatus Status { get; }

    public bool MeetsTarget => DistanceToTarget >= 0;

    public long RequiredVms { get; }

    public long ExtraVms { get; }

    public double SuccessProbability { get; }

    public double TargetProbability { get; }

    public double DistanceToTarget { get; }

    public IReadOnlyList<PoolBufferAllocation> Allocations { get; }

    public string? CauseCode { get; }

    public string? Cause { get; }

    public BufferResult? SinglePoolPolicyResult { get; }

    public long? CalculatedExtraVms { get; }

    public long? StartExtraVms { get; }

    public long? FloorExtraVms { get; }

    public long? PolicyExtraVms { get; }
}

public sealed record ThroughputBucketResult(
    string Limit,
    string Scope,
    long Calls,
    double EffectiveBurst,
    double EffectiveRatePerSecond,
    double SpreadSeconds);

public sealed record SpreadPlan
{
    public SpreadPlan(
        double spreadSeconds,
        string bindingLimit,
        IEnumerable<ThroughputBucketResult> buckets)
    {
        if (!double.IsFinite(spreadSeconds) || spreadSeconds < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(spreadSeconds));
        }

        SpreadSeconds = spreadSeconds;
        BindingLimit = bindingLimit;
        Buckets = RecordLists.Copy(buckets);
    }

    public double SpreadSeconds { get; }

    public string BindingLimit { get; }

    public IReadOnlyList<ThroughputBucketResult> Buckets { get; }
}

public sealed record StartPlan
{
    public StartPlan(
        DateTimeOffset deadlineUtc,
        DateTimeOffset? startUtc,
        long preBufferSeconds,
        long? l99Seconds,
        long headroomSeconds,
        double spreadSeconds,
        string? indeterminateReasonCode,
        string modelLabel,
        bool isLate = false,
        string? riskCode = null,
        double? availableLeadSeconds = null)
    {
        DeadlineUtc = deadlineUtc;
        StartUtc = startUtc;
        PreBufferSeconds = preBufferSeconds;
        L99Seconds = l99Seconds;
        HeadroomSeconds = headroomSeconds;
        SpreadSeconds = spreadSeconds;
        IndeterminateReasonCode = indeterminateReasonCode;
        ModelLabel = modelLabel;
        IsLate = isLate;
        RiskCode = riskCode;
        AvailableLeadSeconds = availableLeadSeconds;
    }

    public bool IsDetermined => StartUtc is not null;

    public DateTimeOffset DeadlineUtc { get; }

    public DateTimeOffset? StartUtc { get; }

    public long PreBufferSeconds { get; }

    public long? L99Seconds { get; }

    public long HeadroomSeconds { get; }

    public double SpreadSeconds { get; }

    public string? IndeterminateReasonCode { get; }

    public string ModelLabel { get; }

    public bool IsLate { get; }

    public string? RiskCode { get; }

    public double? AvailableLeadSeconds { get; }
}

public sealed record PoolCostEstimate(
    PoolKey Pool,
    decimal? BaseVmHours,
    decimal? BufferVmHours,
    decimal? TotalVmHours,
    decimal? VmCostUsd);

public sealed record CostEstimate
{
    public CostEstimate(
        decimal? vmHoursBeforeDeadline,
        decimal? vmHoursDuringExam,
        decimal? vmHoursAfterDeadline,
        decimal? baseVmCostUsd,
        decimal? bufferVmCostUsd,
        decimal imageReplicaStorageUsd,
        decimal probeCostUsd,
        decimal engineCostUsd,
        decimal? totalUsd,
        bool isComplete,
        string estimateBasis,
        IEnumerable<PoolCostEstimate> pools)
    {
        VmHoursBeforeDeadline = vmHoursBeforeDeadline;
        VmHoursDuringExam = vmHoursDuringExam;
        VmHoursAfterDeadline = vmHoursAfterDeadline;
        BaseVmCostUsd = baseVmCostUsd;
        BufferVmCostUsd = bufferVmCostUsd;
        ImageReplicaStorageUsd = imageReplicaStorageUsd;
        ProbeCostUsd = probeCostUsd;
        EngineCostUsd = engineCostUsd;
        TotalUsd = totalUsd;
        IsComplete = isComplete;
        EstimateBasis = estimateBasis;
        Pools = RecordLists.Copy(pools);
    }

    public decimal? VmHoursBeforeDeadline { get; }

    public decimal? VmHoursDuringExam { get; }

    public decimal? VmHoursAfterDeadline { get; }

    public decimal? BaseVmCostUsd { get; }

    public decimal? BufferVmCostUsd { get; }

    public decimal ImageReplicaStorageUsd { get; }

    public decimal ProbeCostUsd { get; }

    public decimal EngineCostUsd { get; }

    public decimal? TotalUsd { get; }

    public bool IsComplete { get; }

    public string EstimateBasis { get; }

    public IReadOnlyList<PoolCostEstimate> Pools { get; }
}

public sealed record FailureDomainCoverage
{
    public FailureDomainCoverage(
        FailureDomain domain,
        string largestAssignedDomain,
        double largestAssignedShare,
        double assignedCoveragePercent,
        bool assignedMeetsTarget,
        string assessment,
        string largestEntitlementDomain,
        double largestEntitlementShare,
        double entitlementCoveragePercent,
        bool entitlementMeetsTarget)
    {
        Domain = domain;
        LargestDomain = largestAssignedDomain;
        LargestShare = largestAssignedShare;
        CoveragePercent = assignedCoveragePercent;
        MeetsTarget = assignedMeetsTarget;
        Assessment = assessment;
        LargestEntitlementDomain = largestEntitlementDomain;
        LargestEntitlementShare = largestEntitlementShare;
        EntitlementCoveragePercent = entitlementCoveragePercent;
        EntitlementMeetsTarget = entitlementMeetsTarget;
    }

    public FailureDomain Domain { get; }

    public string LargestDomain { get; }

    public double LargestShare { get; }

    public double CoveragePercent { get; }

    public bool MeetsTarget { get; }

    public string Assessment { get; }

    public string LargestEntitlementDomain { get; }

    public double LargestEntitlementShare { get; }

    public double EntitlementCoveragePercent { get; }

    public bool EntitlementMeetsTarget { get; }
}

public sealed record UncoveredRisk(
    string Code,
    string CommonFailureDomain,
    string Explanation);

public sealed record PlanLimitViolation(
    string Code,
    long Actual,
    long Maximum,
    string Scope);

public sealed record ExaminationPlan
{
    public ExaminationPlan(
        string examId,
        ExamSpecification specification,
        PlannerParameters parameters,
        long requiredVms,
        long unassignedPlaces,
        IEnumerable<PoolPlan> pools,
        IEnumerable<PoolDisposition> poolDispositions,
        IEnumerable<PlannedBatch> batches,
        BufferPlan buffer,
        SpreadPlan spread,
        StartPlan start,
        CostEstimate cost,
        IEnumerable<FailureDomainCoverage> failureDomains,
        IEnumerable<UncoveredRisk> uncovered,
        IEnumerable<PlanLimitViolation> limitViolations,
        IEnumerable<PlanDecision> decisions)
    {
        ExamId = examId ?? throw new ArgumentNullException(nameof(examId));
        Specification = specification
            ?? throw new ArgumentNullException(nameof(specification));
        Parameters = parameters
            ?? throw new ArgumentNullException(nameof(parameters));
        RequiredVms = requiredVms;
        UnassignedPlaces = unassignedPlaces;
        Pools = RecordLists.Copy(pools);
        PoolDispositions = RecordLists.Copy(poolDispositions);
        Batches = RecordLists.Copy(batches);
        Buffer = buffer ?? throw new ArgumentNullException(nameof(buffer));
        Spread = spread ?? throw new ArgumentNullException(nameof(spread));
        Start = start ?? throw new ArgumentNullException(nameof(start));
        Cost = cost ?? throw new ArgumentNullException(nameof(cost));
        FailureDomains = RecordLists.Copy(failureDomains);
        Uncovered = RecordLists.Copy(uncovered);
        LimitViolations = RecordLists.Copy(limitViolations);
        Decisions = RecordLists.Copy(decisions);
    }

    public string ExamId { get; }

    public ExamSpecification Specification { get; }

    public PlannerParameters Parameters { get; }

    public long RequiredVms { get; }

    public long UnassignedPlaces { get; }

    public bool IsFeasible =>
        UnassignedPlaces == 0
        && Buffer.MeetsTarget
        && HasNoHardBlockers;

    public bool IsReleased =>
        HasNoHardBlockers
        && (Buffer.MeetsTarget
            || Parameters.BelowTargetAction == BelowTargetAction.Warn);

    public bool HasBelowTargetWarning =>
        !Buffer.MeetsTarget
        && Parameters.BelowTargetAction == BelowTargetAction.Warn
        && HasNoHardBlockers;

    public bool HasNoHardBlockers =>
        Parameters.PlanningTimeUtc is not null
        && UnassignedPlaces == 0
        && Start.IsDetermined
        && !Start.IsLate
        && Start.RiskCode is null
        && LimitViolations.Count == 0;

    public IReadOnlyList<PoolPlan> Pools { get; }

    public IReadOnlyList<PoolDisposition> PoolDispositions { get; }

    public IReadOnlyList<PlannedBatch> Batches { get; }

    public BufferPlan Buffer { get; }

    public SpreadPlan Spread { get; }

    public StartPlan Start { get; }

    public CostEstimate Cost { get; }

    public IReadOnlyList<FailureDomainCoverage> FailureDomains { get; }

    public IReadOnlyList<UncoveredRisk> Uncovered { get; }

    public IReadOnlyList<PlanLimitViolation> LimitViolations { get; }

    public IReadOnlyList<PlanDecision> Decisions { get; }
}
