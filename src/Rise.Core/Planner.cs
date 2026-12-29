namespace Rise.Core;

public static class Planner
{
    public static ExaminationPlan CreatePlan(
        ExamSpecification specification,
        IEnumerable<PoolCapacityAnswer> pools,
        IEnumerable<CohortStatistics>? statistics = null,
        PlannerParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(specification);
        ArgumentNullException.ThrowIfNull(pools);
        parameters ??= PlannerParameters.Default;
        var poolSnapshot = pools.ToArray();
        var statisticsSnapshot = statistics?.ToArray();
        var scheduledBatchPlaces = BatchPlaces(
            specification.RequiredPlaces,
            parameters.BatchSizeFraction);
        var cohortBatchSize = scheduledBatchPlaces;
        ExaminationPlan? plan = null;
        for (var iteration = 0; iteration < 8; iteration++)
        {
            plan = CreatePlanCore(
                specification,
                poolSnapshot,
                statisticsSnapshot,
                parameters,
                scheduledBatchPlaces,
                cohortBatchSize);
            var actualBatchSize = plan.Batches
                .GroupBy(batch => batch.Tranche)
                .Select(group => group.Sum(batch => batch.PlannedPlaces))
                .DefaultIfEmpty(0)
                .Max();
            if (actualBatchSize <= 0)
            {
                return plan;
            }

            var usedClass = BatchSizeClassRules.FromBatchSize(
                cohortBatchSize,
                parameters.BatchSizeClassLimits);
            var actualClass = BatchSizeClassRules.FromBatchSize(
                actualBatchSize,
                parameters.BatchSizeClassLimits);
            if (usedClass.StableId == actualClass.StableId)
            {
                return plan;
            }

            cohortBatchSize = actualBatchSize;
        }

        throw new InvalidOperationException(
            "The cohort batch-size classes did not converge.");
    }

    private static ExaminationPlan CreatePlanCore(
        ExamSpecification specification,
        IEnumerable<PoolCapacityAnswer> pools,
        IEnumerable<CohortStatistics>? statistics,
        PlannerParameters parameters,
        long batchPlaces,
        long cohortBatchSize)
    {
        ArgumentNullException.ThrowIfNull(specification);
        ArgumentNullException.ThrowIfNull(pools);
        var bufferParameters = parameters.Buffer ?? specification.Buffer;
        var poolList = pools
            .OrderBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .ToArray();

        if (poolList.Select(pool => pool.Key.StableId)
            .Distinct(StringComparer.Ordinal)
            .Count() != poolList.Length)
        {
            throw new ArgumentException(
                "Pool identifiers must be unique.",
                nameof(pools));
        }

        var cohortEvidence = IndexCohortStatistics(statistics);
        var candidates = poolList
            .Select(pool =>
            {
                var cohortKey = CohortKey.For(
                    pool,
                    cohortBatchSize,
                    parameters.CohortGranularity,
                    parameters.BatchSizeClassLimits);
                var evidence = ResolveEvidence(
                    cohortKey,
                    cohortEvidence);
                return BuildCandidate(
                    specification,
                    pool,
                    cohortKey,
                    evidence,
                    cohortEvidence,
                    parameters,
                    bufferParameters);
            })
            .ToArray();
        var matchedCohortKeys = candidates
            .Select(candidate => candidate.CohortKey.EvidenceLookupId)
            .ToHashSet(StringComparer.Ordinal);
        var unmatchedCohortKeys = cohortEvidence.Keys
            .Where(key => !matchedCohortKeys.Contains(key))
            .OrderBy(key => key, StringComparer.Ordinal)
            .ToArray();
        var eligible = candidates
            .Where(candidate => candidate.Eligible)
            .OrderBy(candidate => candidate.ExpectedCostPerPlaceUsd)
            .ThenBy(candidate => candidate.Pool.Key.StableId, StringComparer.Ordinal)
            .ToList();

        var allocationCandidates = AllocateAlternatives(
            specification,
            eligible,
            parameters);
        var preBufferSeconds =
            parameters.PreBufferSeconds ?? specification.PreBufferSeconds;
        var evaluated = allocationCandidates
            .Select(allocation => EvaluateAllocation(
                allocation,
                specification,
                bufferParameters,
                parameters,
                preBufferSeconds,
                batchPlaces))
            .ToArray();
        if (evaluated.Length == 0)
        {
            throw new InvalidOperationException(
                "No deterministic allocation candidate was produced.");
        }

        var evaluation = SelectAllocation(evaluated, parameters);
        var allocation = evaluation.Allocation;
        var buffer = evaluation.Buffer;
        var spread = evaluation.Spread;
        var probabilityContext = new ProbabilityContext(
            specification.RequiredPlaces,
            batchPlaces,
            specification.PlacesPerHost,
            specification,
            parameters);
        matchedCohortKeys.UnionWith(
            BuildCohortBufferInputs(
                allocation.Selected,
                allocation.Selected
                    .Select(pool => pool.ExtraVms)
                    .ToArray(),
                bufferParameters,
                probabilityContext)
                .Select(input => input.CohortKey));
        unmatchedCohortKeys = cohortEvidence.Keys
            .Where(key => !matchedCohortKeys.Contains(key))
            .OrderBy(key => key, StringComparer.Ordinal)
            .ToArray();

        var start = evaluation.Start;
        var batches = BuildBatches(
            allocation.Selected,
            batchPlaces,
            specification.RequiredPlaces,
            specification.PlacesPerHost,
            evaluation.BatchReleaseSpreadSeconds,
            start.StartUtc);
        var poolPlans = BuildPoolPlans(
            specification,
            allocation.Selected,
            batches,
            parameters);
        var cost = BuildCost(
            specification,
            poolPlans,
            parameters,
            preBufferSeconds,
            spread.SpreadSeconds);
        var coverage = BuildCoverage(
            poolPlans,
            candidates.Where(candidate => candidate.Eligible),
            specification.PlacesPerHost);
        var limitViolations = BuildLimitViolations(
            allocation.Selected,
            parameters);
        var uncovered = BuildUncoveredRisks(
            poolPlans,
            coverage,
            parameters,
            start,
            allocation.RemainingPlaces,
            specification.SeatGroups.Count,
            buffer,
            unmatchedCohortKeys,
            limitViolations,
            specification.RequiredPlaces);
        var dispositions = candidates
            .OrderBy(candidate => candidate.Pool.Key.StableId, StringComparer.Ordinal)
            .Select(candidate => new PoolDisposition(
                candidate.Pool,
                candidate.Eligible,
                candidate.ReasonCodes,
                candidate.ExpectedCostPerPlaceUsd))
            .ToArray();
        var decisions = BuildDecisions(
            poolPlans,
            dispositions,
            parameters,
            buffer,
            spread,
            batchPlaces,
            limitViolations);

        return new ExaminationPlan(
            specification.ExamId,
            specification,
            parameters,
            CeilingDivide(
                specification.RequiredPlaces,
                specification.PlacesPerHost),
            allocation.RemainingPlaces,
            poolPlans,
            dispositions,
            batches,
            buffer,
            spread,
            start,
            cost,
            coverage,
            uncovered,
            limitViolations,
            decisions);
    }

    private static IReadOnlyList<WorkingAllocation> AllocateAlternatives(
        ExamSpecification specification,
        IReadOnlyList<WorkingPool> candidates,
        PlannerParameters parameters)
    {
        if (candidates.Count == 0)
        {
            return [AllocatePlaces(specification, candidates, parameters)];
        }

        var orders = new List<IReadOnlyList<WorkingPool>>
        {
            candidates
                .OrderBy(candidate => candidate.Pool.Key.StableId, StringComparer.Ordinal)
                .ToArray(),
            candidates
                .OrderByDescending(candidate => candidate.ExpectedCostPerPlaceUsd)
                .ThenBy(candidate => candidate.Pool.Key.StableId, StringComparer.Ordinal)
                .ToArray(),
        };
        for (var index = 0; index < candidates.Count; index++)
        {
            orders.Add(candidates
                .Skip(index)
                .Concat(candidates.Take(index))
                .ToArray());
        }

        // Regio- en maatplafonds zijn zacht en vervallen in dezelfde volgorde als in de verdeelplanner.
        var ceilings = new[]
        {
            (Region: parameters.MaxRegionShare, Size: parameters.MaxSizeShare),
            (null, parameters.MaxSizeShare),
            (parameters.MaxRegionShare, null),
            (null, null),
        }.Distinct();
        Dictionary<string, WorkingAllocation> byKey = [];
        foreach (var (regionShare, sizeShare) in ceilings)
        {
            byKey = new Dictionary<string, WorkingAllocation>(
                StringComparer.Ordinal);
            foreach (var order in orders)
            {
                var allocation = AllocatePlaces(
                    specification,
                    order,
                    parameters,
                    regionShare,
                    sizeShare);
                byKey.TryAdd(AllocationKey(allocation), allocation);
            }

            if (byKey.Values.Any(allocation => allocation.RemainingPlaces == 0))
            {
                break;
            }
        }

        return byKey.Values
            .OrderBy(allocation => AllocationKey(allocation), StringComparer.Ordinal)
            .ToArray();
    }

    private static WorkingAllocation AllocatePlaces(
        ExamSpecification specification,
        IReadOnlyList<WorkingPool> candidates,
        PlannerParameters parameters,
        double? maxRegionShare = null,
        double? maxSizeShare = null)
    {
        if (specification.RequiredPlaces == 0)
        {
            return new WorkingAllocation([], 0);
        }

        var remaining = specification.RequiredPlaces;
        // Geen verdeling haalt een aandeel kleiner dan één plaats: een pool mag er altijd één nemen.
        var shareLimit = candidates.Count == 1
            ? specification.RequiredPlaces
            : Math.Max(
                1,
                (long)Math.Floor(
                    (decimal)specification.RequiredPlaces
                    * parameters.ExactMaxPoolShare));
        var desiredPoolCount = (int)Math.Min(
            candidates.Count,
            Math.Min(
                parameters.MinPools,
                specification.RequiredPlaces));
        var regionLimit = ShareCap(specification.RequiredPlaces, maxRegionShare);
        var sizeLimit = ShareCap(specification.RequiredPlaces, maxSizeShare);
        var placesByRegion = new Dictionary<string, long>(StringComparer.Ordinal);
        var placesBySize = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);

        var selected = new List<WorkingPool>();
        var selectedCount = 0;
        var remainingExamVms =
            parameters.MaxVmsPerExam ?? long.MaxValue;
        var usedVmsBySubscription =
            new Dictionary<string, long>(StringComparer.Ordinal);
        for (var index = 0; index < candidates.Count && remaining > 0; index++)
        {
            var candidate = candidates[index].WithoutAllocation();
            var poolsStillRequired = Math.Max(
                0,
                desiredPoolCount - selectedCount - 1);
            var futureCapacity = candidates
                .Skip(index + 1)
                .Where(pool => pool.MaximumHosts > 0)
                .Take(poolsStillRequired)
                .ToArray();
            var reserveHosts = futureCapacity.Length;
            var maxForShare = Math.Max(0, Math.Min(remaining, shareLimit));
            var subscriptionVms = usedVmsBySubscription.GetValueOrDefault(
                candidate.Pool.Key.SubscriptionId);
            var subscriptionVmCapacity =
                parameters.MaxVmsPerSubscription is long maxSubscription
                    ? Math.Max(0, maxSubscription - subscriptionVms)
                    : long.MaxValue;
            var availableHosts = Math.Min(
                candidate.MaximumHosts,
                    Math.Min(
                        Math.Max(0, remainingExamVms - reserveHosts),
                        Math.Max(
                            0,
                            subscriptionVmCapacity
                                - futureCapacity.Count(pool =>
                                    pool.Pool.Key.SubscriptionId.Equals(
                                        candidate.Pool.Key.SubscriptionId,
                                        StringComparison.Ordinal)))));
            var maxCapacityPlaces = checked(
                availableHosts * specification.PlacesPerHost);
            var region = candidate.Pool.Key.Region;
            var size = candidate.Pool.Key.VmSize;
            var underCeilings = Math.Max(
                0,
                Math.Min(
                    regionLimit - placesByRegion.GetValueOrDefault(region),
                    sizeLimit - placesBySize.GetValueOrDefault(size)));
            var take = Math.Min(
                Math.Min(Math.Min(maxForShare, maxCapacityPlaces), underCeilings),
                Math.Max(0, remaining - poolsStillRequired));
            if (take == 0)
            {
                continue;
            }

            placesByRegion[region] = placesByRegion.GetValueOrDefault(region) + take;
            placesBySize[size] = placesBySize.GetValueOrDefault(size) + take;

            candidate.PlannedPlaces = take;
            candidate.RequiredVms = CeilingDivide(
                take,
                specification.PlacesPerHost);
            candidate.ExtraVms = 0;
            remaining -= take;
            remainingExamVms -= candidate.RequiredVms;
            usedVmsBySubscription[
                candidate.Pool.Key.SubscriptionId] =
                checked(subscriptionVms + candidate.RequiredVms);
            selected.Add(candidate);
            selectedCount++;
        }

        return new WorkingAllocation(
            selected
                .OrderBy(candidate => candidate.Pool.Key.StableId, StringComparer.Ordinal)
                .ToArray(),
            remaining);
    }

    private static long ShareCap(long requiredPlaces, double? share) =>
        share is { } value && value < 1
            ? (long)Math.Ceiling((decimal)requiredPlaces * (decimal)value)
            : long.MaxValue;

    private static IEnumerable<UncoveredRisk> BuildCeilingRisks(
        IReadOnlyList<PoolPlan> pools,
        PlannerParameters parameters,
        long requiredPlaces)
    {
        foreach (var (code, share, key) in new (string, double?, Func<PoolPlan, string>)[]
        {
            ("RegionShareCeilingExceeded", parameters.MaxRegionShare, pool => pool.Pool.Key.Region),
            ("SizeShareCeilingExceeded", parameters.MaxSizeShare, pool => pool.Pool.Key.VmSize),
        })
        {
            if (share is null || requiredPlaces == 0)
            {
                continue;
            }

            foreach (var group in pools
                .GroupBy(key, StringComparer.OrdinalIgnoreCase)
                .OrderBy(group => group.Key, StringComparer.Ordinal))
            {
                var places = group.Sum(pool => pool.PlannedPlaces);
                if (places > ShareCap(requiredPlaces, share))
                {
                    yield return new UncoveredRisk(
                        code,
                        group.Key,
                        Invariant($"{places} of {requiredPlaces} places are in {group.Key}, above the ceiling of {share}, because not all places fit below it."));
                }
            }
        }
    }

    private static AllocationEvaluation EvaluateAllocation(
        WorkingAllocation allocation,
        ExamSpecification specification,
        BufferParameters bufferParameters,
        PlannerParameters parameters,
        long preBufferSeconds,
        long batchPlaces)
    {
        var probabilityContext = new ProbabilityContext(
            specification.RequiredPlaces,
            batchPlaces,
            specification.PlacesPerHost,
            specification,
            parameters);
        var buffer = AllocateBuffer(
            allocation.Selected,
            allocation.RemainingPlaces,
            bufferParameters,
            parameters,
            probabilityContext);
        var aggregateSpread = ThroughputEstimator.Estimate(
            allocation.Selected.Select(pool => new PoolAttemptLoad(
                pool.Pool.Key,
                checked(pool.RequiredVms + pool.ExtraVms))),
            parameters.Throughput);
        var releaseBatches = BuildBatches(
            allocation.Selected,
            batchPlaces,
            specification.RequiredPlaces,
            specification.PlacesPerHost,
            aggregateSpread.SpreadSeconds,
            null);
        var scheduledSpread = CalculateScheduledSpread(
            releaseBatches,
            parameters.Throughput);
        var spread = new SpreadPlan(
            Math.Max(
                aggregateSpread.SpreadSeconds,
                scheduledSpread.SpreadSeconds),
            scheduledSpread.SpreadSeconds > aggregateSpread.SpreadSeconds
                ? scheduledSpread.BindingLimit
                : aggregateSpread.BindingLimit,
            aggregateSpread.Buckets);
        var estimatedCost = EstimateAllocationCost(
            allocation.Selected,
            specification,
            parameters,
            preBufferSeconds,
            spread.SpreadSeconds);
        var start = BuildStart(
            specification,
            parameters,
            preBufferSeconds,
            spread.SpreadSeconds);
        var limitViolations = BuildLimitViolations(
            allocation.Selected,
            parameters);
        return new AllocationEvaluation(
            allocation,
            buffer,
            spread,
            estimatedCost,
            limitViolations,
            start,
            aggregateSpread.SpreadSeconds);
    }

    private static AllocationEvaluation SelectAllocation(
        IReadOnlyList<AllocationEvaluation> evaluations,
        PlannerParameters parameters)
    {
        var candidates = evaluations
            .Where(evaluation =>
                evaluation.LimitViolations.Count == 0
                && evaluation.Start.IsDetermined
                && !evaluation.Start.IsLate
                && evaluation.Start.RiskCode is null)
            .ToArray();
        if (candidates.Length == 0)
        {
            return SelectDiagnosticAllocation(evaluations);
        }

        AllocationEvaluation? best = null;
        foreach (var candidate in candidates)
        {
            if (best is null
                || IsBetterAllocation(candidate, best, parameters))
            {
                best = candidate;
            }
        }

        return best!;
    }

    private static AllocationEvaluation SelectDiagnosticAllocation(
        IReadOnlyList<AllocationEvaluation> evaluations)
    {
        return evaluations
            .OrderBy(evaluation =>
                evaluation.LimitViolations.Sum(violation =>
                    violation.Actual - violation.Maximum))
            .ThenBy(evaluation => evaluation.Start.IsDetermined ? 0 : 1)
            .ThenBy(evaluation => evaluation.Start.IsLate ? 1 : 0)
            .ThenBy(evaluation => evaluation.Allocation.RemainingPlaces)
            .ThenByDescending(evaluation => evaluation.Buffer.SuccessProbability)
            .ThenBy(evaluation => evaluation.EstimatedCostUsd)
            .ThenBy(evaluation =>
                AllocationKey(evaluation.Allocation),
                StringComparer.Ordinal)
            .First();
    }

    private static bool IsBetterAllocation(
        AllocationEvaluation candidate,
        AllocationEvaluation current,
        PlannerParameters parameters)
    {
        if (candidate.Allocation.RemainingPlaces
            != current.Allocation.RemainingPlaces)
        {
            return candidate.Allocation.RemainingPlaces
                < current.Allocation.RemainingPlaces;
        }

        if (candidate.Buffer.MeetsTarget != current.Buffer.MeetsTarget)
        {
            return candidate.Buffer.MeetsTarget;
        }

        if (!candidate.Buffer.MeetsTarget)
        {
            var probabilityComparison = CompareProbability(
                candidate.Buffer.SuccessProbability,
                current.Buffer.SuccessProbability);
            if (probabilityComparison != 0)
            {
                return probabilityComparison > 0;
            }
        }

        var preferenceComparison = CompareAllocationPreference(
            candidate.Allocation,
            current.Allocation,
            parameters.PreferredPools);
        if (preferenceComparison != 0)
        {
            return preferenceComparison > 0;
        }

        if (candidate.EstimatedCostUsd != current.EstimatedCostUsd)
        {
            return candidate.EstimatedCostUsd < current.EstimatedCostUsd;
        }

        return StringComparer.Ordinal.Compare(
            AllocationKey(candidate.Allocation),
            AllocationKey(current.Allocation)) < 0;
    }

    private static int CompareProbability(
        double candidate,
        double current)
    {
        var scale = Math.Max(
            1,
            Math.Max(Math.Abs(candidate), Math.Abs(current)));
        var tolerance = 1e-12 * scale;
        var difference = candidate - current;
        return Math.Abs(difference) <= tolerance
            ? 0
            : difference > 0
                ? 1
                : -1;
    }

    internal static int CompareCompositionProbability(
        double candidate,
        double current,
        double targetProbability)
    {
        var candidateMeetsTarget = candidate >= targetProbability;
        var currentMeetsTarget = current >= targetProbability;
        if (candidateMeetsTarget != currentMeetsTarget)
        {
            return candidateMeetsTarget ? 1 : -1;
        }

        return CompareProbability(candidate, current);
    }

    private static decimal EstimateAllocationCost(
        IReadOnlyList<WorkingPool> selected,
        ExamSpecification specification,
        PlannerParameters parameters,
        long preBufferSeconds,
        double spreadSeconds)
    {
        var beforeSeconds =
            (decimal)preBufferSeconds
            + (parameters.L99Seconds ?? 0)
            + parameters.HeadroomSeconds
            + (decimal)spreadSeconds;
        var lifetimeSeconds =
            beforeSeconds
            + specification.DurationSeconds
            + specification.PostBufferSeconds;
        var vmCost = selected.Sum(pool =>
            checked(pool.RequiredVms + pool.ExtraVms)
            * lifetimeSeconds
            / 3_600m
            * pool.Pool.PricePerHourUsd);
        var attempts = selected.Sum(pool =>
            checked(pool.RequiredVms + pool.ExtraVms));
        var regionCost =
            parameters.VariableCosts.ImageReplicaStorageUsd
            * selected
                .Select(pool => pool.Pool.Key.Region)
                .Distinct(StringComparer.Ordinal)
                .Count();
        return vmCost
            + regionCost
            + attempts
            * (parameters.VariableCosts.ProbeCostPerVmUsd
                + parameters.VariableCosts.EngineCostPerVmUsd);
    }

    private static string AllocationKey(WorkingAllocation allocation)
    {
        return string.Join(
            ";",
            allocation.Selected
                .OrderBy(pool => pool.Pool.Key.StableId, StringComparer.Ordinal)
                .Select(pool => Invariant(
                    $"{pool.Pool.Key.StableId}:{pool.PlannedPlaces}")));
    }

    private static int CompareAllocationPreference(
        WorkingAllocation candidate,
        WorkingAllocation current,
        IReadOnlyList<string> preferredPools)
    {
        foreach (var preferred in preferredPools)
        {
            var candidateAmount = PreferredAllocationAmount(
                candidate,
                preferred);
            var currentAmount = PreferredAllocationAmount(
                current,
                preferred);
            if (candidateAmount != currentAmount)
            {
                return candidateAmount > currentAmount ? 1 : -1;
            }
        }

        return 0;
    }

    private static long PreferredAllocationAmount(
        WorkingAllocation allocation,
        string preferred)
    {
        return allocation.Selected
            .Where(pool => PoolMatchesPreference(pool.Pool, preferred))
            .Sum(pool => pool.PlannedPlaces);
    }

    private static bool PoolMatchesPreference(
        PoolCapacityAnswer pool,
        string preferred)
    {
        return pool.Key.StableId.Equals(
                preferred,
                StringComparison.OrdinalIgnoreCase)
            || pool.Key.SubscriptionId.Equals(
                preferred,
                StringComparison.OrdinalIgnoreCase);
    }

    private static BufferPlan AllocateBuffer(
        IReadOnlyList<WorkingPool> selected,
        long unassignedPlaces,
        BufferParameters bufferParameters,
        PlannerParameters parameters,
        ProbabilityContext probabilityContext)
    {
        if (unassignedPlaces > 0)
        {
            return new BufferPlan(
                BufferPlanStatus.InsufficientBaseCapacity,
                selected.Sum(pool => pool.RequiredVms),
                0,
                0,
                bufferParameters.TargetProbability,
                -bufferParameters.TargetProbability,
                selected.Select(pool => new PoolBufferAllocation(
                    pool.Pool.Key,
                    pool.RequiredVms,
                    0)),
                "InsufficientBaseCapacity",
                Invariant(
                    $"{unassignedPlaces} places cannot be assigned within maxPoolShare and the available quota."),
                null);
        }

        if (selected.Count == 0)
        {
            return new BufferPlan(
                BufferPlanStatus.TargetMet,
                0,
                0,
                1,
                bufferParameters.TargetProbability,
                1 - bufferParameters.TargetProbability,
                [],
                null,
                null,
                null);
        }

        var requiredVms = selected.Sum(pool => pool.RequiredVms);
        var floorExtraVms = CeilingBasisPoints(
            requiredVms,
            bufferParameters.FloorBasisPoints);
        var theoreticalUpper = CalculateTheoreticalUpper(
            selected,
            bufferParameters);
        var noDataUpper = CalculateTheoreticalUpper(
            selected,
            bufferParameters,
            useNoDataEvidence: true);
        var explicitCap = bufferParameters.StartBasisPoints is int basisPoints
            ? CeilingBasisPoints(requiredVms, basisPoints)
            : (long?)null;
        var capacities = EffectiveExtraCapacities(
            selected,
            parameters);
        var quotaCapacity = selected.Sum(pool =>
            Math.Max(
                0,
                pool.MaximumHosts - pool.RequiredVms));
        var maximumExtraVms = MaximumPlaceableExtra(
            selected,
            capacities,
            parameters);
        var constrainedTarget = SearchTarget(
            selected,
            capacities,
            maximumExtraVms,
            bufferParameters,
            parameters,
            probabilityContext,
            theoreticalUpper);
        var constrainedTargetReached =
            constrainedTarget.Probability >= bufferParameters.TargetProbability;
        var calculatedExtraVms = constrainedTargetReached
            ? constrainedTarget.TotalExtra
            : theoreticalUpper;
        var evidenceInputs = BuildCohortBufferInputs(
            selected,
            new long[selected.Count],
            bufferParameters,
            probabilityContext);
        var hasEvidence = evidenceInputs.Any(input =>
            input.Evidence.FirstAttempts != 0
            || input.Evidence.ProbeAttempts != 0);
        var noDataStart = constrainedTarget.TotalExtra;
        if (hasEvidence)
        {
            var priorContext = probabilityContext with
            {
                UseNoDataEvidence = true,
            };
            noDataStart = SearchTarget(
                selected,
                capacities,
                maximumExtraVms,
                bufferParameters,
                parameters,
                priorContext,
                noDataUpper).TotalExtra;
        }

        var noDataStartFloor = Math.Max(
            floorExtraVms,
            noDataStart);
        if (bufferParameters.Mode == BufferMode.Adaptive
            && bufferParameters.StartBasisPoints is int startBasisPoints)
        {
            noDataStart = Math.Min(
                CeilingBasisPoints(requiredVms, startBasisPoints),
                noDataStartFloor);
        }
        else if (bufferParameters.Mode == BufferMode.FixedPercentage)
        {
            noDataStart = Math.Min(
                bufferParameters.FixedExtraVms
                    ?? CeilingBasisPoints(
                    requiredVms,
                    bufferParameters.StartBasisPoints
                        ?? throw new InvalidOperationException(
                            "Fixed mode requires a percentage or fixed VM count.")),
                maximumExtraVms);
        }
        else
        {
            noDataStart = noDataStartFloor;
        }

        var uncappedPolicy = bufferParameters.Mode switch
        {
            BufferMode.Adaptive => Math.Max(
                floorExtraVms,
                constrainedTargetReached
                    ? constrainedTarget.TotalExtra
                    : calculatedExtraVms),
            BufferMode.Calculated => calculatedExtraVms,
            BufferMode.FixedPercentage => bufferParameters.FixedExtraVms
                ?? explicitCap
                ?? throw new InvalidOperationException(
                    "Fixed mode requires a percentage or fixed VM count."),
            _ => throw new ArgumentOutOfRangeException(nameof(bufferParameters)),
        };
        var desiredExtraVms = bufferParameters.Mode
                == BufferMode.Adaptive
                && explicitCap is long cap
            ? Math.Min(cap, uncappedPolicy)
            : uncappedPolicy;
        var actualExtraVms = Math.Min(
            desiredExtraVms,
            maximumExtraVms);
        var composition = BestComposition(
            selected,
            capacities,
            actualExtraVms,
            bufferParameters,
            parameters,
            probabilityContext,
            timingAware: true);
        foreach (var allocation in composition.Allocations)
        {
            allocation.Pool.ExtraVms = allocation.ExtraVms;
        }

        var multiTargetMet = composition.Probability
            >= bufferParameters.TargetProbability;
        var (causeCode, cause) = BufferCause(
            multiTargetMet,
            actualExtraVms,
            desiredExtraVms,
            maximumExtraVms,
            uncappedPolicy,
            bufferParameters,
            maximumExtraVms < quotaCapacity);
        BufferResult? singlePoolPolicy = null;
        if (selected.Count == 1
            && BuildCohortBufferInputs(
                    selected,
                    [0],
                    bufferParameters,
                    probabilityContext)
                .Select(input => input.CohortKey)
                .Distinct(StringComparer.Ordinal)
                .Count() == 1
            && CanRepresentPolicySum(
                selected[0].RequiredVms,
                bufferParameters))
        {
            var diagnosticParameters = ClampFixedCount(
                bufferParameters,
                actualExtraVms);
            singlePoolPolicy = BufferPolicy.Calculate(
                selected[0].RequiredVms,
                selected[0].Evidence,
                diagnosticParameters);
        }

        return new BufferPlan(
            multiTargetMet
                ? BufferPlanStatus.TargetMet
                : BufferPlanStatus.BelowTarget,
            requiredVms,
            actualExtraVms,
            composition.Probability,
            bufferParameters.TargetProbability,
            composition.Probability - bufferParameters.TargetProbability,
            composition.Allocations.Select(allocation => new PoolBufferAllocation(
                allocation.Pool.Pool.Key,
                allocation.Pool.RequiredVms,
                allocation.ExtraVms)),
            causeCode,
            cause,
            singlePoolPolicy,
            calculatedExtraVms,
            noDataStart,
            floorExtraVms,
            desiredExtraVms);
    }

    private static long CalculateTheoreticalUpper(
        IReadOnlyList<WorkingPool> selected,
        BufferParameters bufferParameters,
        bool useNoDataEvidence = false)
    {
        var cohortGroups = selected
            .GroupBy(
                pool => pool.CohortKey.EvidenceLookupId,
                StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .ToArray();
        var rootTarget = Math.Pow(
            bufferParameters.TargetProbability,
            1d / cohortGroups.Length);
        var rootParameters = new BufferParameters(
            bufferParameters.Mode,
            bufferParameters.StartBasisPoints,
            bufferParameters.FloorBasisPoints,
            rootTarget,
            bufferParameters.PriorFailureProbability,
            bufferParameters.PriorStrength,
            bufferParameters.StrengthCap,
            bufferParameters.ProbeWeight,
            bufferParameters.SensitivityMode,
            bufferParameters.FixedExtraVms);
        var theoreticalUpper = 0L;
        foreach (var cohort in cohortGroups)
        {
            var members = cohort.ToArray();
            var requiredVms = members.Sum(pool => pool.RequiredVms);
            var cohortEvidence = useNoDataEvidence
                ? BufferEvidence.None
                : members[0].Evidence;
            var cohortUpper = BufferPolicy.CalculateCalculatedBuffer(
                requiredVms,
                cohortEvidence,
                rootParameters);
            theoreticalUpper = checked(theoreticalUpper + cohortUpper);
        }

        return theoreticalUpper;
    }

    private static MultiPoolBufferSearchResult SearchTarget(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        long maximumExtra,
        BufferParameters bufferParameters,
        PlannerParameters? plannerParameters,
        ProbabilityContext probabilityContext,
        long? initialUpper = null)
    {
        maximumExtra = Math.Min(
            maximumExtra,
            capacities.Sum());
        long lower = 0;
        var lowerResult = BestComposition(
            pools,
            capacities,
            lower,
            bufferParameters,
            plannerParameters,
            probabilityContext);
        if (lowerResult.Probability >= bufferParameters.TargetProbability)
        {
            return SelectTimingFeasibleTarget(
                pools,
                capacities,
                maximumExtra,
                lowerResult,
                bufferParameters,
                plannerParameters,
                probabilityContext);
        }

        var upper = Math.Min(
            maximumExtra,
            Math.Max(
                1,
                initialUpper ?? maximumExtra));
        var upperResult = BestComposition(
            pools,
            capacities,
            upper,
            bufferParameters,
            plannerParameters,
            probabilityContext);
        while (upperResult.Probability < bufferParameters.TargetProbability
            && upper < maximumExtra)
        {
            upper = upper > maximumExtra / 2
                ? maximumExtra
                : Math.Min(maximumExtra, checked(upper * 2));
            upperResult = BestComposition(
                pools,
                capacities,
                upper,
                bufferParameters,
                plannerParameters,
                probabilityContext);
        }

        if (upperResult.Probability < bufferParameters.TargetProbability)
        {
            return upperResult;
        }

        while (upper - lower > 1)
        {
            var midpoint = lower + ((upper - lower) / 2);
            var midpointResult = BestComposition(
                pools,
                capacities,
                midpoint,
                bufferParameters,
                plannerParameters,
                probabilityContext);
            if (midpointResult.Probability
                >= bufferParameters.TargetProbability)
            {
                upper = midpoint;
                upperResult = midpointResult;
            }
            else
            {
                lower = midpoint;
            }
        }

        return SelectTimingFeasibleTarget(
            pools,
            capacities,
            maximumExtra,
            upperResult,
            bufferParameters,
            plannerParameters,
            probabilityContext);
    }

    private static MultiPoolBufferSearchResult SelectTimingFeasibleTarget(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        long maximumExtra,
        MultiPoolBufferSearchResult probabilityMinimum,
        BufferParameters bufferParameters,
        PlannerParameters? plannerParameters,
        ProbabilityContext probabilityContext)
    {
        if (!RequiresStartFeasibility(probabilityContext))
        {
            return probabilityMinimum;
        }

        var baseComposition = BestComposition(
            pools,
            capacities,
            0,
            bufferParameters,
            plannerParameters,
            probabilityContext,
            timingAware: true);
        if (!baseComposition.FitsStart)
        {
            return probabilityMinimum;
        }

        var current = BestComposition(
            pools,
            capacities,
            probabilityMinimum.TotalExtra,
            bufferParameters,
            plannerParameters,
            probabilityContext,
            timingAware: true);
        if (current.Probability >= bufferParameters.TargetProbability
            && current.FitsStart)
        {
            return current;
        }

        const long maximumSearchSteps = 256;
        var remaining = maximumExtra - probabilityMinimum.TotalExtra;
        var last = probabilityMinimum.TotalExtra
            + Math.Min(remaining, maximumSearchSteps);
        var totalExtra = probabilityMinimum.TotalExtra;
        while (totalExtra < last)
        {
            totalExtra++;
            try
            {
                current = BestComposition(
                    pools,
                    capacities,
                    totalExtra,
                    bufferParameters,
                    plannerParameters,
                    probabilityContext,
                    timingAware: true);
            }
            catch (InvalidOperationException)
            {
                continue;
            }

            if (current.Probability >= bufferParameters.TargetProbability
                && current.FitsStart)
            {
                return current;
            }
        }

        return BestComposition(
            pools,
            capacities,
            probabilityMinimum.TotalExtra,
            bufferParameters,
            plannerParameters,
            probabilityContext,
            timingAware: true);
    }

    private static bool RequiresStartFeasibility(
        ProbabilityContext context)
    {
        return context.Parameters.L99Seconds is not null
            && context.Parameters.PlanningTimeUtc is not null;
    }

    private static long[] EffectiveExtraCapacities(
        IReadOnlyList<WorkingPool> pools,
        PlannerParameters parameters)
    {
        var capacities = pools
            .Select(pool => Math.Max(
                0,
                pool.MaximumHosts - pool.RequiredVms))
            .ToArray();

        if (parameters.MaxVmsPerSubscription is long maxSubscription)
        {
            foreach (var group in pools
                .Select((pool, index) => (pool, index))
                .GroupBy(
                    item => item.pool.Pool.Key.SubscriptionId,
                    StringComparer.Ordinal))
            {
                var required = group.Sum(item =>
                    item.pool.RequiredVms);
                var remaining = Math.Max(
                    0,
                    maxSubscription - required);
                foreach (var item in group)
                {
                    capacities[item.index] = Math.Min(
                        capacities[item.index],
                        remaining);
                }
            }
        }

        if (parameters.MaxVmsPerExam is long maxExam)
        {
            var required = pools.Sum(pool => pool.RequiredVms);
            var remaining = Math.Max(0, maxExam - required);
            for (var index = 0; index < capacities.Length; index++)
            {
                capacities[index] = Math.Min(
                    capacities[index],
                    remaining);
            }
        }

        return capacities;
    }

    private static long MaximumFeasibleExtra(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        PlannerParameters parameters)
    {
        var bySubscription = pools
            .Select((pool, index) => (pool, index))
            .GroupBy(
                item => item.pool.Pool.Key.SubscriptionId,
                StringComparer.Ordinal)
            .Aggregate(
                0L,
                (total, group) =>
                {
                    var quotaCapacity = group.Sum(item =>
                        capacities[item.index]);
                    if (parameters.MaxVmsPerSubscription
                        is long maxSubscription)
                    {
                        var required = group.Sum(item =>
                            item.pool.RequiredVms);
                        quotaCapacity = Math.Min(
                            quotaCapacity,
                            Math.Max(0, maxSubscription - required));
                    }

                    return checked(total + quotaCapacity);
                });
        if (parameters.MaxVmsPerExam is long maxExam)
        {
            var required = pools.Sum(pool => pool.RequiredVms);
            bySubscription = Math.Min(
                bySubscription,
                Math.Max(0, maxExam - required));
        }

        var baseHostPools = pools.Sum(pool =>
            pool.RequiredVms == 0
                ? 0
                : CeilingDivide(
                    pool.RequiredVms,
                    parameters.MaxHostsPerPool));
        if (baseHostPools > parameters.MaxHostPoolsPerWorkspace)
        {
            return 0;
        }

        var existingHostPoolCapacity = pools.Sum(pool =>
        {
            var poolsForBase = pool.RequiredVms == 0
                ? 0
                : CeilingDivide(
                    pool.RequiredVms,
                    parameters.MaxHostsPerPool);
            return checked(
                (poolsForBase * (long)parameters.MaxHostsPerPool)
                - pool.RequiredVms);
        });
        var remainingHostPools =
            parameters.MaxHostPoolsPerWorkspace - baseHostPools;
        bySubscription = Math.Min(
            bySubscription,
            checked(
                existingHostPoolCapacity
                + remainingHostPools
                    * (long)parameters.MaxHostsPerPool));

        return bySubscription;
    }

    private static long MaximumPlaceableExtra(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        PlannerParameters parameters)
    {
        var maximum = MaximumFeasibleExtra(
            pools,
            capacities,
            parameters);
        if (maximum == 0 || CanBuildComposition(
                pools,
                capacities,
                maximum,
                parameters))
        {
            return maximum;
        }

        long lower = 0;
        long upper = maximum;
        while (upper - lower > 1)
        {
            var midpoint = lower + ((upper - lower) / 2);
            if (CanBuildComposition(
                    pools,
                    capacities,
                    midpoint,
                    parameters))
            {
                lower = midpoint;
            }
            else
            {
                upper = midpoint;
            }
        }

        return lower;
    }

    private static bool CanBuildComposition(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        long totalExtra,
        PlannerParameters parameters)
    {
        if (pools.Count == 1)
        {
            var extras = new[] { totalExtra };
            return extras[0] <= capacities[0]
                && CompositionIsFeasible(
                    pools,
                    extras,
                    parameters);
        }

        if (pools.Count == 2)
        {
            var minimumFirst = Math.Max(
                0,
                totalExtra - capacities[1]);
            var maximumFirst = Math.Min(
                capacities[0],
                totalExtra);
            for (var first = minimumFirst;
                first <= maximumFirst;
                first++)
            {
                if (CompositionIsFeasible(
                    pools,
                    [first, totalExtra - first],
                    parameters))
                {
                    return true;
                }
            }

            return false;
        }

        try
        {
            foreach (var composition in GenerateCompositions(
                pools,
                capacities,
                totalExtra,
                parameters))
            {
                if (CompositionIsFeasible(
                    pools,
                    composition,
                    parameters))
                {
                    return true;
                }
            }
        }
        catch (InvalidOperationException)
        {
            return false;
        }

        return false;
    }

    private static bool CompositionIsFeasible(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> extras,
        PlannerParameters? parameters)
    {
        if (parameters is null)
        {
            return true;
        }

        var total = pools.Select((pool, index) =>
            checked(pool.RequiredVms + extras[index])).Sum();
        if (parameters.MaxVmsPerExam is long maxExam
            && total > maxExam)
        {
            return false;
        }

        if (parameters.MaxVmsPerSubscription is long maxSubscription
            && pools.Select((pool, index) => (pool, index))
                .GroupBy(
                    item => item.pool.Pool.Key.SubscriptionId,
                    StringComparer.Ordinal)
                .Any(group => group.Sum(item =>
                    checked(item.pool.RequiredVms + extras[item.index]))
                    > maxSubscription))
        {
            return false;
        }

        var hostPools = pools.Select((pool, index) =>
            checked(
                (pool.RequiredVms + extras[index] - 1)
                / parameters.MaxHostsPerPool)
            + (pool.RequiredVms + extras[index] == 0 ? 0 : 1)).Sum();
        return hostPools <= parameters.MaxHostPoolsPerWorkspace;
    }

    private static MultiPoolBufferSearchResult BestComposition(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        long totalExtra,
        BufferParameters bufferParameters,
        PlannerParameters? plannerParameters,
        ProbabilityContext probabilityContext,
        bool timingAware = false)
    {
        if (pools.Count == 1)
        {
            var extras = new[] { totalExtra };
            if (extras[0] > capacities[0]
                || !CompositionIsFeasible(
                    pools,
                    extras,
                    plannerParameters))
            {
                if (totalExtra == 0)
                {
                    return ToSearchResult(
                        pools,
                        EvaluateComposition(
                            pools,
                            extras,
                            bufferParameters,
                            probabilityContext,
                            timingAware));
                }

                throw new InvalidOperationException(
                    "No feasible one-pool buffer composition was found.");
            }

            return ToSearchResult(
                pools,
                EvaluateComposition(
                    pools,
                    extras,
                    bufferParameters,
                    probabilityContext,
                    timingAware));
        }

        if (pools.Count == 2)
        {
            var minimumFirst = Math.Max(
                0,
                totalExtra - capacities[1]);
            var maximumFirst = Math.Min(capacities[0], totalExtra);
            WeightedComposition? best = null;
            for (var first = minimumFirst; first <= maximumFirst; first++)
            {
                var composition = new[]
                {
                    first,
                    totalExtra - first,
                };
                if (!CompositionIsFeasible(
                    pools,
                    composition,
                    plannerParameters))
                {
                    continue;
                }

                var candidate = EvaluateComposition(
                    pools,
                    composition,
                    bufferParameters,
                    probabilityContext,
                    timingAware);
                if (best is null
                    || IsBetterComposition(
                        candidate,
                        best,
                        bufferParameters.TargetProbability,
                        timingAware))
                {
                    best = candidate;
                }
            }

            return ToSearchResult(
                pools,
                best ?? (
                    totalExtra == 0
                        ? EvaluateComposition(
                            pools,
                            [0, 0],
                            bufferParameters,
                            probabilityContext,
                            timingAware)
                        : throw new InvalidOperationException(
                            "No feasible two-pool buffer composition was found.")));
        }

        WeightedComposition? multiBest = null;
        foreach (var composition in GenerateCompositions(
            pools,
            capacities,
            totalExtra,
            plannerParameters)
            .DistinctBy(CompositionKey, StringComparer.Ordinal)
            .Where(composition => CompositionIsFeasible(
                pools,
                composition,
                plannerParameters)))
        {
            var candidate = EvaluateComposition(
                pools,
                composition,
                bufferParameters,
                probabilityContext,
                timingAware);
            if (multiBest is null
                || IsBetterComposition(
                    candidate,
                    multiBest,
                    bufferParameters.TargetProbability,
                    timingAware))
            {
                multiBest = candidate;
            }
        }

        return ToSearchResult(
            pools,
            multiBest ?? (
                totalExtra == 0
                    ? EvaluateComposition(
                        pools,
                        new long[pools.Count],
                        bufferParameters,
                        probabilityContext,
                        timingAware)
                    : throw new InvalidOperationException(
                        "No feasible multi-pool buffer composition was found.")));
    }

    private static IReadOnlyList<long[]> GenerateCompositions(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> capacities,
        long totalExtra,
        PlannerParameters? plannerParameters)
    {
        var weightSets = new[]
        {
            pools.Select(pool => (double)pool.RequiredVms).ToArray(),
            pools.Select(_ => 1d).ToArray(),
            capacities.Select(capacity => (double)capacity).ToArray(),
            pools.Select(pool =>
                    1d / Math.Max(
                        1e-12,
                        (double)pool.Pool.PricePerHourUsd))
                .ToArray(),
            pools.Select(pool =>
                    1d / Math.Max(
                        1e-12,
                        pool.Posterior.Alpha
                            / (pool.Posterior.Alpha + pool.Posterior.Beta)))
                .ToArray(),
        };
        var result = new List<long[]>();
        foreach (var weights in weightSets)
        {
            try
            {
                result.Add(Waterfill(
                    capacities,
                    weights,
                    totalExtra,
                    pools,
                    plannerParameters));
            }
            catch (InvalidOperationException)
            {
                // Another deterministic strategy may fit the same hard limits.
            }
        }

        return result;
    }

    private static long[] Waterfill(
        IReadOnlyList<long> capacities,
        IReadOnlyList<double> weights,
        long totalExtra,
        IReadOnlyList<WorkingPool> pools,
        PlannerParameters? plannerParameters)
    {
        if (totalExtra > capacities.Sum())
        {
            throw new ArgumentOutOfRangeException(
                nameof(totalExtra),
                "The requested extra VMs exceed available capacity.");
        }

        var extras = new long[capacities.Count];
        for (long allocated = 0; allocated < totalExtra; allocated++)
        {
            var selected = -1;
            var score = double.PositiveInfinity;
            for (var index = 0; index < capacities.Count; index++)
            {
                if (extras[index] >= capacities[index])
                {
                    continue;
                }

                extras[index]++;
                var feasible = CompositionIsFeasible(
                    pools,
                    extras,
                    plannerParameters);
                extras[index]--;
                if (!feasible)
                {
                    continue;
                }

                var weight = weights[index] > 0
                    ? weights[index]
                    : 1;
                var next = (extras[index] + 1) / weight;
                if (next < score
                    || next == score
                        && (selected < 0
                            || index < selected))
                {
                    score = next;
                    selected = index;
                }
            }

            if (selected < 0)
            {
                throw new InvalidOperationException(
                    "No pool can accept the next extra VM.");
            }

            extras[selected]++;
        }

        return extras;
    }

    private static MultiPoolBufferSearchResult ToSearchResult(
        IReadOnlyList<WorkingPool> pools,
        WeightedComposition composition)
    {
        return new MultiPoolBufferSearchResult(
            composition.Probability,
            pools.Select((pool, index) => new WorkingBufferAllocation(
                pool,
                composition.Extras[index])).ToArray(),
            composition.FitsStart);
    }

    private static double Probability(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> extras,
        BufferParameters parameters,
        ProbabilityContext context)
    {
        return MultiPoolBufferCalculator.CalculateProbability(
            BuildCohortBufferInputs(
                pools,
                extras,
                parameters,
                context));
    }

    private static IReadOnlyList<CohortBufferInput> BuildCohortBufferInputs(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> extras,
        BufferParameters parameters,
        ProbabilityContext context)
    {
        var shape = BuildBatchShape(
            pools,
            extras,
            context.BatchPlaces,
            context.RequiredPlaces,
            context.PlacesPerHost);
        var batchSizes = shape
            .GroupBy(batch => batch.Tranche)
            .ToDictionary(
                group => group.Key,
                group => Math.Max(
                    1,
                    group.Sum(batch => batch.PlannedPlaces)));
        return shape
            .Select(batch =>
            {
                var cohortKey = CohortKey.For(
                    batch.Pool.Pool,
                    batchSizes[batch.Tranche],
                    context.Parameters.CohortGranularity,
                    context.Parameters.BatchSizeClassLimits);
                var evidence = context.UseNoDataEvidence
                    ? BufferEvidence.None
                    : ResolveEvidence(
                        cohortKey,
                        batch.Pool.CohortEvidence);
                return new CohortBufferInput(
                    cohortKey.EvidenceLookupId,
                    batch.RequiredVms,
                    batch.ExtraVms,
                    evidence,
                    parameters);
            })
            .ToArray();
    }

    private static WeightedComposition EvaluateComposition(
        IReadOnlyList<WorkingPool> pools,
        long[] extras,
        BufferParameters parameters,
        ProbabilityContext context,
        bool timingAware = false)
    {
        var probability = Probability(
            pools,
            extras,
            parameters,
            context);
        var cost = pools
            .Select((pool, index) =>
                pool.Pool.PricePerHourUsd * extras[index])
            .Sum();
        var fitsStart = true;
        if (timingAware && RequiresStartFeasibility(context))
        {
            var spread = CalculateCompositionSpread(
                pools,
                extras,
                context);
            var start = BuildStart(
                context.Specification,
                context.Parameters,
                context.Parameters.PreBufferSeconds
                    ?? context.Specification.PreBufferSeconds,
                spread.SpreadSeconds);
            fitsStart = start.IsDetermined
                && !start.IsLate
                && start.RiskCode is null;
        }

        return new WeightedComposition(
            extras,
            probability,
            cost,
            fitsStart);
    }

    private static bool IsBetterComposition(
        WeightedComposition candidate,
        WeightedComposition current,
        double targetProbability,
        bool timingAware)
    {
        var candidateMeetsTarget =
            candidate.Probability >= targetProbability;
        var currentMeetsTarget =
            current.Probability >= targetProbability;
        if (candidateMeetsTarget != currentMeetsTarget)
        {
            return candidateMeetsTarget;
        }

        if (timingAware
            && candidate.FitsStart != current.FitsStart)
        {
            return candidate.FitsStart;
        }

        var probabilityComparison = CompareCompositionProbability(
            candidate.Probability,
            current.Probability,
            targetProbability);
        if (probabilityComparison != 0)
        {
            return probabilityComparison > 0;
        }

        if (candidate.TotalCostUsd != current.TotalCostUsd)
        {
            return candidate.TotalCostUsd < current.TotalCostUsd;
        }

        return StringComparer.Ordinal.Compare(
            CompositionKey(candidate.Extras),
            CompositionKey(current.Extras)) < 0;
    }

    private static (string? Code, string? Cause) BufferCause(
        bool targetMet,
        long actualExtra,
        long policyExtra,
        long quotaExtra,
        long uncappedPolicy,
        BufferParameters parameters,
        bool hardLimitBinds)
    {
        if (targetMet)
        {
            return (null, null);
        }

        if (actualExtra < policyExtra)
        {
            return (
                hardLimitBinds
                    ? "VmLimitExhausted"
                    : "QuotaExhausted",
                hardLimitBinds
                    ? Invariant(
                        $"The configured VM limits supply at most {quotaExtra} extra VMs, but the selected policy requires {policyExtra}.")
                    : Invariant(
                        $"Quota supplies {quotaExtra} extra VMs, but the selected policy requires {policyExtra}."));
        }

        if (parameters.Mode == BufferMode.Adaptive
            && parameters.StartBasisPoints is not null
            && policyExtra < uncappedPolicy)
        {
            return (
                "BufferCapBinds",
                Invariant(
                    $"The fixed start cap permits {policyExtra} extra VMs, while the uncapped policy requires {uncappedPolicy}."));
        }

        if (parameters.Mode == BufferMode.FixedPercentage)
        {
            return (
                "TargetProbabilityUnachievable",
                Invariant(
                    $"The fixed-percentage policy selects {policyExtra} extra VMs, but that composition cannot reach the target probability."));
        }

        return (
            "TargetProbabilityUnachievable",
            Invariant(
                $"The selected composition uses {actualExtra} extra VMs but cannot reach the target probability."));
    }

    private static string CompositionKey(long[] extras)
    {
        return string.Join(
            ",",
            extras.Select(extra => extra.ToString(
                System.Globalization.CultureInfo.InvariantCulture)));
    }

    private static long CeilingBasisPoints(long count, int basisPoints)
    {
        var whole = (count / BufferParameters.BasisPointScale)
            * basisPoints;
        var remainder = count % BufferParameters.BasisPointScale;
        var partial = (
                remainder * basisPoints
                + BufferParameters.BasisPointScale
                - 1)
            / BufferParameters.BasisPointScale;
        return whole + partial;
    }

    private static bool CanRepresentPolicySum(
        long requiredVms,
        BufferParameters parameters)
    {
        return parameters.FixedExtraVms is not long fixedExtraVms
            || fixedExtraVms <= long.MaxValue - requiredVms;
    }

    private static BufferParameters ClampFixedCount(
        BufferParameters parameters,
        long extraVms)
    {
        if (parameters.FixedExtraVms is not long fixedExtraVms
            || fixedExtraVms <= extraVms)
        {
            return parameters;
        }

        return new BufferParameters(
            parameters.Mode,
            parameters.StartBasisPoints,
            parameters.FloorBasisPoints,
            parameters.TargetProbability,
            parameters.PriorFailureProbability,
            parameters.PriorStrength,
            parameters.StrengthCap,
            parameters.ProbeWeight,
            parameters.SensitivityMode,
            extraVms);
    }

    private static WorkingPool BuildCandidate(
        ExamSpecification specification,
        PoolCapacityAnswer pool,
        CohortKey cohortKey,
        BufferEvidence evidence,
        IReadOnlyDictionary<string, BufferEvidence> cohortEvidence,
        PlannerParameters parameters,
        BufferParameters bufferParameters)
    {
        var reasons = new List<string>();
        if (!pool.HasEntitlement)
        {
            reasons.Add("NoEntitlement");
        }

        if (pool.Restricted)
        {
            reasons.Add("Restricted");
        }

        if (!pool.PolicyAllowed)
        {
            reasons.Add("PolicyDenied");
        }

        if (!specification.AllowedRegions.Contains(
            pool.Key.Region,
            StringComparer.OrdinalIgnoreCase))
        {
            reasons.Add("RegionNotAllowed");
        }

        if (!specification.EquivalenceClasses.Contains(
            pool.EquivalenceClass,
            StringComparer.OrdinalIgnoreCase))
        {
            reasons.Add("VmClassNotEquivalent");
        }

        if (!pool.ResidencyAllowed)
        {
            reasons.Add("ResidencyMismatch");
        }

        if (!pool.ImageReplicaReady)
        {
            reasons.Add("ImageReplicaNotReady");
        }

        if (!pool.SubnetProven)
        {
            reasons.Add("SubnetNotProven");
        }

        if (pool.MaximumHostsByQuota == 0)
        {
            reasons.Add("NoQuotaCapacity");
        }

        if (parameters.PlanningTimeUtc is { } planningTime
            && !pool.IsFreshAt(planningTime))
        {
            reasons.Add("K1AnswerExpired");
        }

        var posterior = BufferPolicy.PosteriorParameters(
            evidence,
            bufferParameters);
        var failureMean = posterior.Alpha / (posterior.Alpha + posterior.Beta);
        var estimatedHours =
            (decimal)specification.DurationSeconds
            + (parameters.PreBufferSeconds ?? specification.PreBufferSeconds)
            + parameters.HeadroomSeconds
            + (parameters.L99Seconds ?? 0);
        estimatedHours += specification.PostBufferSeconds;
        estimatedHours /= 3_600m * specification.PlacesPerHost;
        var expectedAttempts =
            1m / (decimal)Math.Max(1e-12, 1 - failureMean);
        var expectedCost = decimal.Round(
            pool.PricePerHourUsd * estimatedHours * expectedAttempts,
            12,
            MidpointRounding.AwayFromZero);

        return new WorkingPool(
            pool,
            cohortKey,
            evidence,
            posterior,
            reasons,
            expectedCost,
            pool.MaximumHostsByQuota,
            PreferredRank(
                pool,
                parameters.PreferredPools),
            cohortEvidence);
    }

    private static int PreferredRank(
        PoolCapacityAnswer pool,
        IReadOnlyList<string> preferredPools)
    {
        if (preferredPools.Count == 0)
        {
            return 0;
        }

        for (var index = 0; index < preferredPools.Count; index++)
        {
            var preferred = preferredPools[index].Trim();
            if (pool.Key.StableId.Equals(
                    preferred,
                    StringComparison.OrdinalIgnoreCase)
                || pool.Key.SubscriptionId.Equals(
                    preferred,
                    StringComparison.OrdinalIgnoreCase))
            {
                return index;
            }
        }

        return preferredPools.Count;
    }

    private static Dictionary<string, BufferEvidence> IndexCohortStatistics(
        IEnumerable<CohortStatistics>? statistics)
    {
        var result = new Dictionary<string, BufferEvidence>(
            StringComparer.Ordinal);
        if (statistics is null)
        {
            return result;
        }

        var dayKeys = new HashSet<string>(StringComparer.Ordinal);
        foreach (var statistic in statistics)
        {
            ArgumentNullException.ThrowIfNull(statistic);
            if (!dayKeys.Add(statistic.Key.StableId))
            {
                throw new ArgumentException(
                    $"Duplicate cohort statistics for '{statistic.Key.StableId}'.",
                    nameof(statistics));
            }

            var lookupKey = statistic.Key.EvidenceLookupId;
            if (!result.TryGetValue(lookupKey, out var aggregate))
            {
                result.Add(lookupKey, statistic.Evidence);
                continue;
            }

            result[lookupKey] = new BufferEvidence(
                checked(aggregate.FirstAttempts
                    + statistic.Evidence.FirstAttempts),
                checked(aggregate.FirstFailures
                    + statistic.Evidence.FirstFailures),
                checked(aggregate.ProbeAttempts
                    + statistic.Evidence.ProbeAttempts),
                checked(aggregate.ProbeFailures
                    + statistic.Evidence.ProbeFailures));
        }

        return result;
    }

    private static BufferEvidence ResolveEvidence(
        CohortKey key,
        IReadOnlyDictionary<string, BufferEvidence> statistics)
    {
        return statistics.TryGetValue(
            key.EvidenceLookupId,
            out var evidence)
            ? evidence
            : BufferEvidence.None;
    }

    private static IReadOnlyList<PlannedBatch> BuildBatches(
        IReadOnlyList<WorkingPool> selected,
        long batchPlaces,
        long requiredPlaces,
        int placesPerHost,
        double spreadSeconds,
        DateTimeOffset? startUtc)
    {
        if (selected.Count == 0)
        {
            return [];
        }

        var shape = BuildBatchShape(
            selected,
            selected.Select(pool => pool.ExtraVms).ToArray(),
            batchPlaces,
            requiredPlaces,
            placesPerHost);
        var totalVms = selected.Sum(pool =>
            checked(pool.RequiredVms + pool.ExtraVms));
        var releasedVms = 0L;
        var batches = new List<PlannedBatch>();
        var sequence = 1;
        foreach (var tranche in shape
            .GroupBy(batch => batch.Tranche)
            .OrderBy(group => group.Key))
        {
            var offset = totalVms == 0
                ? 0
                : releasedVms * spreadSeconds / totalVms;
            foreach (var batch in tranche
                .OrderBy(item =>
                    item.Pool.Pool.Key.StableId,
                    StringComparer.Ordinal))
            {
                var attemptVms =
                    checked(batch.RequiredVms + batch.ExtraVms);
                if (attemptVms == 0)
                {
                    continue;
                }

                batches.Add(new PlannedBatch(
                    sequence++,
                    batch.Tranche,
                    batch.Pool.Pool.Key,
                    batch.PlannedPlaces,
                    attemptVms,
                    offset,
                    startUtc?.AddSeconds(offset)));
            }

            releasedVms += tranche.Sum(batch =>
                checked(batch.RequiredVms + batch.ExtraVms));
        }

        return batches;
    }

    private static ScheduledSpreadResult CalculateScheduledSpread(
        IReadOnlyList<PlannedBatch> batches,
        ThroughputParameters parameters)
    {
        var states = new Dictionary<string, ThroughputQueue>(
            StringComparer.Ordinal);
        var latestRelease = 0d;
        foreach (var release in batches
            .GroupBy(batch => batch.ReleaseOffsetSeconds)
            .OrderBy(group => group.Key))
        {
            latestRelease = release.Key;
            foreach (var batch in release.OrderBy(
                batch => batch.Pool.StableId,
                StringComparer.Ordinal))
            {
                AddThroughputCalls(
                    states,
                    "ArmWrites",
                    batch.Pool.SubscriptionId,
                    parameters.ArmBurst * parameters.LimitUtilization,
                    parameters.ArmRefillPerSecond
                        * parameters.LimitUtilization,
                    checked(
                        batch.AttemptVms * parameters.ArmWritesPerVm),
                    release.Key);

                var networkScope = FormattableString.Invariant(
                    $"{batch.Pool.SubscriptionId}|{batch.Pool.Region}");
                AddThroughputCalls(
                    states,
                    "NetworkWrites",
                    networkScope,
                    0,
                    parameters.NetworkLimitPerWindow
                        * parameters.LimitUtilization
                        / parameters.NetworkWindowSeconds,
                    checked(
                        batch.AttemptVms * parameters.NetworkWritesPerVm),
                    release.Key);

                AddThroughputCalls(
                    states,
                    "ComputePutVm",
                    networkScope,
                    parameters.ComputeBurst
                        * parameters.LimitUtilization,
                    parameters.ComputeRefillPerSecond
                        * parameters.LimitUtilization,
                    checked(
                        batch.AttemptVms * parameters.ComputePutPerVm),
                    release.Key);
                AddThroughputCalls(
                    states,
                    "ComputeUpdateVm",
                    networkScope,
                    parameters.ComputeBurst
                        * parameters.LimitUtilization,
                    parameters.ComputeRefillPerSecond
                        * parameters.LimitUtilization,
                    checked(
                        batch.AttemptVms * parameters.ComputeUpdatePerVm),
                    release.Key);
            }
        }

        if (states.Count == 0)
        {
            return new ScheduledSpreadResult(latestRelease, "None");
        }

        var binding = states
            .Select(pair => (
                pair.Key,
                Completion: pair.Value.CompletionTime))
            .OrderByDescending(item => item.Completion)
            .ThenBy(item => item.Key, StringComparer.Ordinal)
            .First();
        return new ScheduledSpreadResult(
            Math.Max(latestRelease, binding.Completion),
            binding.Key);
    }

    internal static double CalculateScheduledSpreadSeconds(
        IReadOnlyList<PlannedBatch> batches,
        ThroughputParameters? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(batches);
        return CalculateScheduledSpread(
            batches,
            parameters ?? ThroughputParameters.Default)
            .SpreadSeconds;
    }

    private static void AddThroughputCalls(
        IDictionary<string, ThroughputQueue> states,
        string limit,
        string scope,
        double effectiveBurst,
        double effectiveRate,
        long calls,
        double releaseOffsetSeconds)
    {
        if (calls == 0)
        {
            return;
        }

        var key = FormattableString.Invariant(
            $"{limit}:{scope}");
        if (!states.TryGetValue(key, out var state))
        {
            state = new ThroughputQueue(
                effectiveBurst,
                effectiveRate);
            states.Add(key, state);
        }

        state.Add(calls, releaseOffsetSeconds);
    }

    private static SpreadPlan CalculateCompositionSpread(
        IReadOnlyList<WorkingPool> pools,
        IReadOnlyList<long> extras,
        ProbabilityContext context)
    {
        var aggregate = ThroughputEstimator.Estimate(
            pools.Select((pool, index) => new PoolAttemptLoad(
                pool.Pool.Key,
                checked(pool.RequiredVms + extras[index]))),
            context.Parameters.Throughput);
        var batches = BuildBatches(
            pools,
            context,
            extras,
            aggregate.SpreadSeconds);
        var scheduled = CalculateScheduledSpread(
            batches,
            context.Parameters.Throughput);
        return new SpreadPlan(
            Math.Max(
                aggregate.SpreadSeconds,
                scheduled.SpreadSeconds),
            scheduled.SpreadSeconds > aggregate.SpreadSeconds
                ? scheduled.BindingLimit
                : aggregate.BindingLimit,
            aggregate.Buckets);
    }

    private static IReadOnlyList<PlannedBatch> BuildBatches(
        IReadOnlyList<WorkingPool> pools,
        ProbabilityContext context,
        IReadOnlyList<long> extras,
        double spreadSeconds)
    {
        var shape = BuildBatchShape(
            pools,
            extras,
            context.BatchPlaces,
            context.RequiredPlaces,
            context.PlacesPerHost);
        var totalVms = shape.Sum(batch =>
            checked(batch.RequiredVms + batch.ExtraVms));
        var releasedVms = 0L;
        var batches = new List<PlannedBatch>();
        var sequence = 1;
        foreach (var tranche in shape
            .GroupBy(batch => batch.Tranche)
            .OrderBy(group => group.Key))
        {
            var offset = totalVms == 0
                ? 0
                : releasedVms * spreadSeconds / totalVms;
            foreach (var batch in tranche
                .OrderBy(item =>
                    item.Pool.Pool.Key.StableId,
                    StringComparer.Ordinal))
            {
                var attemptVms =
                    checked(batch.RequiredVms + batch.ExtraVms);
                batches.Add(new PlannedBatch(
                    sequence++,
                    batch.Tranche,
                    batch.Pool.Pool.Key,
                    batch.PlannedPlaces,
                    attemptVms,
                    offset,
                    null));
            }

            releasedVms += tranche.Sum(batch =>
                checked(batch.RequiredVms + batch.ExtraVms));
        }

        return batches;
    }

    private static IReadOnlyList<BatchShape> BuildBatchShape(
        IReadOnlyList<WorkingPool> selected,
        IReadOnlyList<long> extras,
        long batchPlaces,
        long requiredPlaces,
        int placesPerHost)
    {
        if (selected.Count == 0)
        {
            return [];
        }

        if (extras.Count != selected.Count)
        {
            throw new ArgumentException(
                "One extra-VM value is required for every selected pool.",
                nameof(extras));
        }

        var trancheCount = Math.Max(
            1,
            CeilingDivide(requiredPlaces, batchPlaces));
        var baseVms = selected
            .Select(pool => DistributeCount(pool.RequiredVms, trancheCount))
            .ToArray();
        var extraVms = extras
            .Select(extra => PlaceInLastTranche(extra, trancheCount))
            .ToArray();
        var places = selected
            .Select((pool, index) => DistributePlaces(
                pool.PlannedPlaces,
                baseVms[index],
                placesPerHost))
            .ToArray();
        var result = new List<BatchShape>();
        for (var tranche = 1; tranche <= trancheCount; tranche++)
        {
            for (var index = 0; index < selected.Count; index++)
            {
                var required = baseVms[index][tranche - 1];
                var extra = extraVms[index][tranche - 1];
                if (required == 0 && extra == 0)
                {
                    continue;
                }

                result.Add(new BatchShape(
                    tranche,
                    selected[index],
                    places[index][tranche - 1],
                    required,
                    extra));
            }
        }

        return result;
    }

    private static IReadOnlyList<PoolPlan> BuildPoolPlans(
        ExamSpecification specification,
        IReadOnlyList<WorkingPool> selected,
        IReadOnlyList<PlannedBatch> batches,
        PlannerParameters parameters)
    {
        return selected
            .Select(pool =>
            {
                var attempts = checked(pool.RequiredVms + pool.ExtraVms);
                var remaining = attempts;
                var hostPools = new List<PlannedHostPool>();
                var hostPoolNumber = 1;
                while (remaining > 0)
                {
                    var hosts = (int)Math.Min(
                        remaining,
                        parameters.MaxHostsPerPool);
                    hostPools.Add(new PlannedHostPool(
                        hostPoolNumber++,
                        hosts,
                        "PI-63:maxHostsPerPool"));
                    remaining -= hosts;
                }

                var decisions = new List<PlanDecision>
                {
                    new(
                        $"pool:{pool.Pool.Key.StableId}",
                        "selected",
                        "§5.5 expected total cost per place"),
                    new(
                        $"pool:{pool.Pool.Key.StableId}",
                        Invariant($"{pool.PlannedPlaces} places"),
                        "PI-55:maxPoolShare and PI-56:minPools"),
                    new(
                        $"pool:{pool.Pool.Key.StableId}",
                        Invariant($"{pool.ExtraVms} buffer VMs"),
                        "TD-12 / BufferPolicy"),
                };

                return new PoolPlan(
                    pool.Pool,
                    pool.PlannedPlaces,
                    pool.RequiredVms,
                    pool.ExtraVms,
                    pool.Evidence,
                    pool.Posterior,
                    pool.ExpectedCostPerPlaceUsd,
                    hostPools,
                    BuildSeatGroupAllocations(
                        specification,
                        selected,
                        pool),
                    batches
                        .Where(batch => batch.Pool == pool.Pool.Key)
                        .ToArray(),
                    decisions);
            })
            .ToArray();
    }

    private static StartPlan BuildStart(
        ExamSpecification specification,
        PlannerParameters parameters,
        long preBufferSeconds,
        double spreadSeconds)
    {
        if (parameters.L99Seconds is not long l99Seconds)
        {
            return new StartPlan(
                specification.DeadlineUtc,
                null,
                preBufferSeconds,
                null,
                parameters.HeadroomSeconds,
                spreadSeconds,
                "MissingL99",
                "UNDETERMINED");
        }

        double leadSeconds;
        try
        {
            leadSeconds = checked(
                preBufferSeconds
                + l99Seconds
                + parameters.HeadroomSeconds)
                + spreadSeconds;
        }
        catch (OverflowException)
        {
            return new StartPlan(
                specification.DeadlineUtc,
                null,
                preBufferSeconds,
                l99Seconds,
                parameters.HeadroomSeconds,
                spreadSeconds,
                "LeadTimeOverflow",
                "UNDETERMINED",
                false,
                "LeadTimeOverflow");
        }

        DateTimeOffset start;
        try
        {
            start = specification.DeadlineUtc.AddSeconds(-leadSeconds);
        }
        catch (ArgumentOutOfRangeException)
        {
            return new StartPlan(
                specification.DeadlineUtc,
                null,
                preBufferSeconds,
                l99Seconds,
                parameters.HeadroomSeconds,
                spreadSeconds,
                "LeadTimeOutsideRange",
                "UNDETERMINED",
                false,
                "LeadTimeOutsideRange");
        }

        var planningTime = parameters.PlanningTimeUtc;
        var availableLeadSeconds = planningTime is null
            ? (double?)null
            : (specification.DeadlineUtc - planningTime.Value)
                .TotalSeconds;
        var riskCode = start < planningTime
            || availableLeadSeconds < l99Seconds + spreadSeconds
                ? "InsufficientLeadTime"
                : null;
        return new StartPlan(
            specification.DeadlineUtc,
            start,
            preBufferSeconds,
            l99Seconds,
            parameters.HeadroomSeconds,
            spreadSeconds,
            null,
            "GEMETEN",
            riskCode is not null,
            riskCode,
            availableLeadSeconds);
    }

    private static long[] DistributeCount(long total, long parts)
    {
        var result = new long[(int)parts];
        var remaining = total;
        for (var index = 0; index < result.Length; index++)
        {
            var remainingParts = checked(parts - index);
            result[index] = CeilingDivide(remaining, remainingParts);
            remaining -= result[index];
        }

        return result;
    }

    private static long[] PlaceInLastTranche(long total, long parts)
    {
        var result = new long[(int)parts];
        result[^1] = total;
        return result;
    }

    private static long[] DistributePlaces(
        long total,
        IReadOnlyList<long> baseVms,
        int placesPerHost)
    {
        var result = new long[baseVms.Count];
        var active = baseVms.Count(value => value > 0);
        var remaining = total;
        for (var index = 0; index < result.Length; index++)
        {
            if (baseVms[index] == 0)
            {
                continue;
            }

            var desired = CeilingDivide(remaining, active);
            var capacity = checked(baseVms[index] * placesPerHost);
            var futureCapacity = baseVms
                .Skip(index + 1)
                .Sum(value => checked(value * placesPerHost));
            var minimumNow = Math.Max(0, remaining - futureCapacity);
            result[index] = Math.Min(
                capacity,
                Math.Max(minimumNow, Math.Min(desired, capacity)));
            remaining -= result[index];
            active--;
        }

        if (remaining != 0)
        {
            throw new InvalidOperationException(
                "Host tranches cannot carry all assigned places.");
        }

        return result;
    }

    private static IReadOnlyList<SeatGroupAllocation> BuildSeatGroupAllocations(
        ExamSpecification specification,
        IReadOnlyList<WorkingPool> selected,
        WorkingPool targetPool)
    {
        var groups = specification.SeatGroups
            .OrderBy(group => group.Id, StringComparer.Ordinal)
            .Select(group => (
                group.Id,
                Remaining: group.Places))
            .ToList();
        var result = new List<SeatGroupAllocation>();
        foreach (var pool in selected
            .OrderBy(pool => pool.Pool.Key.StableId, StringComparer.Ordinal))
        {
            var remaining = pool.PlannedPlaces;
            for (var index = 0;
                index < groups.Count && remaining > 0;
                index++)
            {
                var take = Math.Min(groups[index].Remaining, remaining);
                if (take == 0)
                {
                    continue;
                }

                groups[index] = (
                    groups[index].Id,
                    groups[index].Remaining - take);
                remaining -= take;
                if (pool == targetPool)
                {
                    result.Add(new SeatGroupAllocation(
                        groups[index].Id,
                        take,
                        CeilingDivide(
                            take,
                            specification.PlacesPerHost)));
                }
            }
        }

        return result
            .GroupBy(allocation => allocation.SeatGroupId, StringComparer.Ordinal)
            .Select(group => new SeatGroupAllocation(
                group.Key,
                group.Sum(allocation => allocation.PlannedPlaces),
                group.Sum(allocation => allocation.HostCount)))
            .OrderBy(allocation => allocation.SeatGroupId, StringComparer.Ordinal)
            .ToArray();
    }

    private static CostEstimate BuildCost(
        ExamSpecification specification,
        IReadOnlyList<PoolPlan> pools,
        PlannerParameters parameters,
        long preBufferSeconds,
        double spreadSeconds)
    {
        decimal? beforeHours = null;
        decimal? baseCost = null;
        decimal? bufferCost = null;
        decimal? total = null;
        var poolCosts = new List<PoolCostEstimate>();
        var afterHours = 0m;
        var duringHours = 0m;
        if (parameters.L99Seconds is long l99Seconds)
        {
            var beforeSeconds =
                (decimal)preBufferSeconds
                + l99Seconds
                + parameters.HeadroomSeconds
                + (decimal)spreadSeconds;
            beforeHours = 0m;
            baseCost = 0m;
            bufferCost = 0m;
            foreach (var pool in pools)
            {
                var baseVmHours = pool.RequiredVms
                    * (beforeSeconds
                        + specification.DurationSeconds
                        + specification.PostBufferSeconds)
                    / 3_600m;
                var bufferVmHours = pool.ExtraVms
                    * (beforeSeconds
                        + specification.DurationSeconds
                        + specification.PostBufferSeconds)
                    / 3_600m;
                var totalPoolHours = baseVmHours + bufferVmHours;
                var cost = totalPoolHours * pool.Pool.PricePerHourUsd;
                beforeHours += pool.AttemptVms * beforeSeconds / 3_600m;
                duringHours += pool.AttemptVms
                    * (decimal)specification.DurationSeconds
                    / 3_600m;
                afterHours += pool.AttemptVms
                    * (decimal)specification.PostBufferSeconds
                    / 3_600m;
                baseCost += baseVmHours * pool.Pool.PricePerHourUsd;
                bufferCost += bufferVmHours * pool.Pool.PricePerHourUsd;
                poolCosts.Add(new PoolCostEstimate(
                    pool.Pool.Key,
                    RoundMoney(baseVmHours),
                    RoundMoney(bufferVmHours),
                    RoundMoney(totalPoolHours),
                    RoundMoney(cost)));
            }
        }
        else
        {
            foreach (var pool in pools)
            {
                poolCosts.Add(new PoolCostEstimate(
                    pool.Pool.Key,
                    null,
                    null,
                    null,
                    null));
            }
        }

        var attemptVms = pools.Sum(pool => pool.AttemptVms);
        var regionReplicaCount = pools
            .Select(pool => pool.Pool.Key.Region)
            .Distinct(StringComparer.Ordinal)
            .Count();
        var replicaCost =
            parameters.VariableCosts.ImageReplicaStorageUsd
            * regionReplicaCount;
        var probeCost =
            parameters.VariableCosts.ProbeCostPerVmUsd
            * attemptVms;
        var engineCost =
            parameters.VariableCosts.EngineCostPerVmUsd
            * attemptVms;
        var complete = parameters.L99Seconds is not null;
        if (complete)
        {
            total = baseCost
                + bufferCost
                + replicaCost
                + probeCost
                + engineCost;
        }

        return new CostEstimate(
            beforeHours is null ? null : RoundMoney(beforeHours.Value),
            complete ? RoundMoney(duringHours) : null,
            complete ? RoundMoney(afterHours) : null,
            baseCost is null ? null : RoundMoney(baseCost.Value),
            bufferCost is null ? null : RoundMoney(bufferCost.Value),
            RoundMoney(replicaCost),
            RoundMoney(probeCost),
            RoundMoney(engineCost),
            total is null ? null : RoundMoney(total.Value),
            complete,
            complete
                ? "Modeled VM-hours from prebuffer + L99 + S + headroom, exam duration, and post-buffer; variable costs from parameters."
                : "Incomplete: l99Seconds is required to determine pre-run VM-hours and total VM cost.",
            poolCosts);
    }

    private static IReadOnlyList<FailureDomainCoverage> BuildCoverage(
        IReadOnlyList<PoolPlan> pools,
        IEnumerable<WorkingPool> eligibleCandidates,
        int placesPerHost)
    {
        var candidates = eligibleCandidates.ToArray();
        var assignedTotal = pools.Sum(pool => pool.PlannedPlaces);
        var entitlementTotal = candidates.Sum(pool =>
            checked(pool.MaximumHosts * placesPerHost));
        return
        [
            Coverage(
                FailureDomain.Zone,
                pools.Select(pool => (
                    $"{pool.Pool.Key.SubscriptionId}|{pool.Pool.Key.Region}|{pool.Pool.Key.Zone}",
                    pool.PlannedPlaces)),
                assignedTotal,
                candidates.Select(pool => (
                    $"{pool.Pool.Key.SubscriptionId}|{pool.Pool.Key.Region}|{pool.Pool.Key.Zone}",
                    checked(pool.MaximumHosts * placesPerHost))),
                entitlementTotal),
            Coverage(
                FailureDomain.Region,
                pools.Select(pool => (
                    pool.Pool.Key.Region,
                    pool.PlannedPlaces)),
                assignedTotal,
                candidates.Select(pool => (
                    pool.Pool.Key.Region,
                    checked(pool.MaximumHosts * placesPerHost))),
                entitlementTotal),
            Coverage(
                FailureDomain.Subscription,
                pools.Select(pool => (
                    pool.Pool.Key.SubscriptionId,
                    pool.PlannedPlaces)),
                assignedTotal,
                candidates.Select(pool => (
                    pool.Pool.Key.SubscriptionId,
                    checked(pool.MaximumHosts * placesPerHost))),
                entitlementTotal),
            Coverage(
                FailureDomain.VmFamily,
                pools.Select(pool => (
                    pool.Pool.VmFamily,
                    pool.PlannedPlaces)),
                assignedTotal,
                candidates.Select(pool => (
                    pool.Pool.VmFamily,
                    checked(pool.MaximumHosts * placesPerHost))),
                entitlementTotal),
        ];
    }

    private static FailureDomainCoverage Coverage(
        FailureDomain domain,
        IEnumerable<(string Key, long Places)> entries,
        long assignedTotal,
        IEnumerable<(string Key, long Places)> entitlementEntries,
        long entitlementTotal)
    {
        var assigned = CoverageStatistics(entries, assignedTotal);
        var entitlement = CoverageStatistics(
            entitlementEntries,
            entitlementTotal);
        var assessment = assigned.Total == 0
            ? "No assigned places."
            : assigned.MeetsTarget
                ? "The assigned alternatives cover the largest domain."
                : "The assigned alternatives cover less than the largest domain.";
        return new FailureDomainCoverage(
            domain,
            assigned.LargestDomain,
            assigned.LargestShare,
            assigned.CoveragePercent,
            assigned.MeetsTarget,
            assessment,
            entitlement.LargestDomain,
            entitlement.LargestShare,
            entitlement.CoveragePercent,
            entitlement.MeetsTarget);
    }

    private static DomainCoverageStatistics CoverageStatistics(
        IEnumerable<(string Key, long Places)> entries,
        long total)
    {
        var groups = entries
            .GroupBy(entry => entry.Key, StringComparer.Ordinal)
            .Select(group => (
                Key: group.Key,
                Places: group.Sum(entry => entry.Places)))
            .OrderByDescending(group => group.Places)
            .ThenBy(group => group.Key, StringComparer.Ordinal)
            .ToArray();
        if (total == 0 || groups.Length == 0)
        {
            return new DomainCoverageStatistics(
                "None",
                0,
                0,
                false,
                0);
        }

        var largest = groups[0];
        var largestShare = (double)largest.Places / total;
        var outsideShare = 1 - largestShare;
        var coverage = largest.Places == 0
            ? 0
            : (double)(total - largest.Places) / largest.Places * 100;
        var meets = largestShare > 0 && outsideShare >= largestShare;
        return new DomainCoverageStatistics(
            largest.Key,
            largestShare,
            coverage,
            meets,
            total);
    }

    private static IReadOnlyList<UncoveredRisk> BuildUncoveredRisks(
        IReadOnlyList<PoolPlan> pools,
        IReadOnlyList<FailureDomainCoverage> coverage,
        PlannerParameters parameters,
        StartPlan start,
        long unassignedPlaces,
        int seatGroupCount,
        BufferPlan buffer,
        IReadOnlyList<string> unmatchedCohortKeys,
        IReadOnlyList<PlanLimitViolation> limitViolations,
        long requiredPlaces)
    {
        var risks = new List<UncoveredRisk>(
            BuildCeilingRisks(pools, parameters, requiredPlaces));
        if (pools.Select(pool => pool.Pool.Key.Region)
            .Distinct(StringComparer.Ordinal)
            .Count() <= 1)
        {
            risks.Add(new UncoveredRisk(
                "SharedRegionControlPlane",
                "Region",
                "A regional control-plane outage can affect every selected pool."));
        }

        if (pools.Select(pool => pool.Pool.Key.SubscriptionId)
            .Distinct(StringComparer.Ordinal)
            .Count() <= 1)
        {
            risks.Add(new UncoveredRisk(
                "SharedSubscriptionThrottle",
                "Subscription",
                "A subscription throttle or entitlement failure can affect every selected pool."));
        }

        risks.Add(new UncoveredRisk(
            "SharedExamImage",
            "Image",
            "The selected pools use the same exam image and its common configuration."));
        risks.Add(new UncoveredRisk(
            "SharedIdentityTenant",
            "Identity",
            "Entra identity and tenant dependencies are shared by this plan."));
        risks.Add(new UncoveredRisk(
            "SharedLicenseDependency",
            "License",
            "Common licensing or application activation can affect every host."));
        risks.Add(new UncoveredRisk(
            "SharedNetworkDependency",
            "Network",
            "Common DNS, proxy, route, or egress dependencies are not diversified by the VM buffer."));
        risks.Add(new UncoveredRisk(
            "EngineFailureBeyondHeadroom",
            "Engine",
            Invariant(
                $"An engine outage longer than the configured {parameters.HeadroomSeconds}-second failover headroom is not covered.")));
        if (parameters.PlanningTimeUtc is null)
        {
            risks.Add(new UncoveredRisk(
                "K1FreshnessTimeMissing",
                "K1",
                "The plan has no planningTimeUtc, so the validity of every K1 pool answer is unproven and the plan cannot be released."));
        }
        if (start.RiskCode is not null)
        {
            risks.Add(new UncoveredRisk(
                start.RiskCode,
                "Timing",
                start.RiskCode == "InsufficientLeadTime"
                    ? $"The computed S0 is before planning time or the available time to D is shorter than L99 + S."
                    : $"S0 cannot be represented because the lead-time calculation is invalid: {start.IndeterminateReasonCode}."));
        }

        if (unassignedPlaces > 0)
        {
            risks.Add(new UncoveredRisk(
                "AllocationConstraint",
                "Capacity",
                Invariant(
                    $"{unassignedPlaces} places remain unassigned because maxPoolShare, minPools, and K1 capacity cannot form an integer allocation.")));
        }

        if (seatGroupCount > 1)
        {
            risks.Add(new UncoveredRisk(
                "BufferNotCalculatedPerSeatGroup",
                "SeatGroup",
                "This plan treats all seat groups as interchangeable and calculates one shared buffer rather than a buffer per non-interchangeable seat group."));
        }

        var hasHardBlockers =
            parameters.PlanningTimeUtc is null
            || unassignedPlaces != 0
            || !start.IsDetermined
            || start.IsLate
            || start.RiskCode is not null
            || limitViolations.Count != 0;
        if (!buffer.MeetsTarget
            && !hasHardBlockers
            && parameters.BelowTargetAction == BelowTargetAction.Warn)
        {
            risks.Add(new UncoveredRisk(
                "BelowTargetReleasedWithWarning",
                "TargetProbability",
                Invariant(
                    $"The plan is released under belowTargetAction=warn although its success probability is {buffer.SuccessProbability}; the target is {buffer.TargetProbability}.")));
        }
        else if (!buffer.MeetsTarget
            && (hasHardBlockers
                || parameters.BelowTargetAction == BelowTargetAction.Block))
        {
            risks.Add(new UncoveredRisk(
                hasHardBlockers
                    ? "BelowTargetNotReleased"
                    : "BelowTargetBlocked",
                "TargetProbability",
                Invariant(
                    $"The plan is not released: its success probability is {buffer.SuccessProbability}; the target is {buffer.TargetProbability}; hard blockers or belowTargetAction=block prevent release.")));
        }

        foreach (var key in unmatchedCohortKeys)
        {
            risks.Add(new UncoveredRisk(
                "UnmatchedCohortStatistics",
                "Cohort",
                $"Cohort statistics for '{key}' do not match any K1 pool in this plan and were not used; the matching pool continues with the prior only if eligible."));
        }

        foreach (var domain in coverage.Where(item => !item.MeetsTarget))
        {
            risks.Add(new UncoveredRisk(
                $"Insufficient{domain.Domain}Coverage",
                domain.Domain.ToString(),
                $"The available allocation outside {domain.LargestDomain} is below the largest-domain share."));
        }

        return risks
            .OrderBy(risk => risk.Code, StringComparer.Ordinal)
            .ToArray();
    }

    private static IReadOnlyList<PlanLimitViolation> BuildLimitViolations(
        IReadOnlyList<WorkingPool> pools,
        PlannerParameters parameters)
    {
        var violations = new List<PlanLimitViolation>();
        var total = pools.Sum(pool =>
            checked(pool.RequiredVms + pool.ExtraVms));
        if (parameters.MaxVmsPerExam is long maxExam
            && total > maxExam)
        {
            violations.Add(new PlanLimitViolation(
                "MaxVmsPerExamExceeded",
                total,
                maxExam,
                "exam"));
        }

        if (parameters.MaxVmsPerSubscription is long maxSubscription)
        {
            foreach (var group in pools
                .GroupBy(pool => pool.Pool.Key.SubscriptionId, StringComparer.Ordinal)
                .OrderBy(group => group.Key, StringComparer.Ordinal))
            {
                var count = group.Sum(pool =>
                    checked(pool.RequiredVms + pool.ExtraVms));
                if (count > maxSubscription)
                {
                    violations.Add(new PlanLimitViolation(
                        "MaxVmsPerSubscriptionExceeded",
                        count,
                        maxSubscription,
                        group.Key));
                }
            }
        }

        var hostPools = pools.Sum(pool =>
        {
            var attempts = checked(pool.RequiredVms + pool.ExtraVms);
            return attempts == 0
                ? 0
                : CeilingDivide(
                    attempts,
                    parameters.MaxHostsPerPool);
        });
        if (hostPools > parameters.MaxHostPoolsPerWorkspace)
        {
            violations.Add(new PlanLimitViolation(
                "MaxHostPoolsPerWorkspaceExceeded",
                hostPools,
                parameters.MaxHostPoolsPerWorkspace,
                "workspace"));
        }

        return violations;
    }

    private static IReadOnlyList<PlanDecision> BuildDecisions(
        IReadOnlyList<PoolPlan> poolPlans,
        IReadOnlyList<PoolDisposition> poolDispositions,
        PlannerParameters parameters,
        BufferPlan buffer,
        SpreadPlan spread,
        long batchPlaces,
        IReadOnlyList<PlanLimitViolation> limitViolations)
    {
        var decisions = new List<PlanDecision>
        {
            new(
                "pool-order",
                parameters.PreferredPools.Count == 0
                    ? "eligible pools sorted by expected total cost per place"
                    : $"target probability, then preferred pool list by order and amount before cost: {string.Join(", ", parameters.PreferredPools)}",
                "§5.5 pool choice / FR-K2-01"),
            new(
                "pool-share",
                parameters.MaxPoolShare.ToString(
                    "P0",
                    System.Globalization.CultureInfo.InvariantCulture),
                "PI-55:maxPoolShare"),
            new(
                "pool-count",
                Invariant(
                    $"at least {parameters.MinPools} where capacity permits"),
                "PI-56:minPools"),
            new(
                "buffer",
                Invariant(
                    $"{buffer.ExtraVms} extra VMs, target {buffer.TargetProbability}"),
                "TD-12 / BufferPolicy / NFR-K-02"),
            new(
                "below-target-action",
                parameters.BelowTargetAction.ToString().ToLowerInvariant(),
                "PI-51:belowTargetAction"),
            new(
                "tranches",
                Invariant($"{batchPlaces} places"),
                "FR-K2-03 / batchSizeFraction"),
            new(
                "host-pools",
                Invariant(
                    $"at most {parameters.MaxHostsPerPool} hosts each"),
                "PI-63:maxHostsPerPool / FR-K2-01"),
            new(
                "spread",
                Invariant(
                    $"{spread.SpreadSeconds} seconds via {spread.BindingLimit}"),
                "§7.1 throughput limits"),
            new(
                "start",
                "D - (prebuffer + L99 + S + headroom)",
                "§5.5 / FR-K2-11 / PI-46"),
        };

        foreach (var pool in poolPlans)
        {
            decisions.AddRange(pool.Decisions);
        }

        foreach (var disposition in poolDispositions)
        {
            decisions.Add(new PlanDecision(
                $"pool-filter:{disposition.Pool.Key.StableId}",
                disposition.Eligible
                    ? "eligible"
                    : $"excluded: {string.Join(", ", disposition.ReasonCodes)}",
                "FR-K1-04 / §5.5 pool filters"));
        }

        if (parameters.MaxVmsPerExam is long maxExam)
        {
            decisions.Add(new PlanDecision(
                "vm-admission-cap",
                Invariant($"{maxExam} VMs per exam"),
                "TD-20:maxVmsPerExam"));
        }

        if (parameters.MaxVmsPerSubscription is long maxSubscription)
        {
            decisions.Add(new PlanDecision(
                "vm-subscription-cap",
                Invariant($"{maxSubscription} VMs per subscription"),
                "TD-20:maxVmsPerSubscription"));
        }

        foreach (var violation in limitViolations)
        {
            decisions.Add(new PlanDecision(
                $"limit:{violation.Scope}",
                Invariant(
                    $"{violation.Actual} exceeds {violation.Maximum}"),
                "TD-20 hard VM admission cap"));
        }

        return decisions
            .OrderBy(decision => decision.Subject, StringComparer.Ordinal)
            .ThenBy(decision => decision.Choice, StringComparer.Ordinal)
            .ThenBy(decision => decision.RuleOrParameter, StringComparer.Ordinal)
            .ToArray();
    }

    private static long BatchPlaces(long places, double fraction)
    {
        if (places == 0)
        {
            return 1;
        }

        var value = (decimal)places * (decimal)fraction;
        return Math.Max(1, (long)Math.Ceiling(value));
    }

    private static long CeilingDivide(long value, long divisor)
    {
        return value == 0
            ? 0
            : checked(((value - 1) / divisor) + 1);
    }

    private static long DivideRemaining(long remaining, long remainingParts)
    {
        return remaining == 0
            ? 0
            : CeilingDivide(remaining, remainingParts);
    }

    private static decimal RoundMoney(decimal value)
    {
        return decimal.Round(value, 6, MidpointRounding.AwayFromZero);
    }

    private static string Invariant(FormattableString value)
    {
        return FormattableString.Invariant(value);
    }

    private sealed class WorkingPool
    {
        public WorkingPool(
            PoolCapacityAnswer pool,
            CohortKey cohortKey,
            BufferEvidence evidence,
            BetaParameters posterior,
            IReadOnlyList<string> reasonCodes,
            decimal expectedCostPerPlaceUsd,
            long maximumHosts,
            int preferenceRank,
            IReadOnlyDictionary<string, BufferEvidence> cohortEvidence)
        {
            Pool = pool;
            CohortKey = cohortKey;
            Evidence = evidence;
            Posterior = posterior;
            ReasonCodes = reasonCodes;
            ExpectedCostPerPlaceUsd = expectedCostPerPlaceUsd;
            MaximumHosts = maximumHosts;
            PreferenceRank = preferenceRank;
            CohortEvidence = cohortEvidence;
        }

        public PoolCapacityAnswer Pool { get; }

        public CohortKey CohortKey { get; }

        public BufferEvidence Evidence { get; }

        public BetaParameters Posterior { get; }

        public IReadOnlyList<string> ReasonCodes { get; }

        public bool Eligible => ReasonCodes.Count == 0;

        public decimal ExpectedCostPerPlaceUsd { get; }

        public long MaximumHosts { get; }

        public int PreferenceRank { get; }

        public IReadOnlyDictionary<string, BufferEvidence> CohortEvidence { get; }

        public long PlannedPlaces { get; set; }

        public long RequiredVms { get; set; }

        public long ExtraVms { get; set; }

        public WorkingPool WithoutAllocation()
        {
            return new WorkingPool(
                Pool,
                CohortKey,
                Evidence,
                Posterior,
                ReasonCodes,
                ExpectedCostPerPlaceUsd,
                MaximumHosts,
                PreferenceRank,
                CohortEvidence);
        }

        public WorkingPool WithEvidence(
            BufferEvidence evidence,
            BufferParameters parameters)
        {
            ArgumentNullException.ThrowIfNull(evidence);
            var posterior = BufferPolicy.PosteriorParameters(
                evidence,
                parameters);
            var copy = new WorkingPool(
                Pool,
                CohortKey,
                evidence,
                posterior,
                ReasonCodes,
                ExpectedCostPerPlaceUsd,
                MaximumHosts,
                PreferenceRank,
                CohortEvidence)
            {
                PlannedPlaces = PlannedPlaces,
                RequiredVms = RequiredVms,
                ExtraVms = ExtraVms,
            };
            return copy;
        }
    }

    private sealed record WorkingAllocation(
        IReadOnlyList<WorkingPool> Selected,
        long RemainingPlaces);

    private sealed record BatchShape(
        int Tranche,
        WorkingPool Pool,
        long PlannedPlaces,
        long RequiredVms,
        long ExtraVms);

    private sealed record ScheduledSpreadResult(
        double SpreadSeconds,
        string BindingLimit);

    private sealed class ThroughputQueue
    {
        private double availableTokens;
        private double lastTime;
        private double pendingCalls;

        public ThroughputQueue(
            double burst,
            double refillPerSecond)
        {
            if (!double.IsFinite(burst)
                || burst < 0)
            {
                throw new ArgumentOutOfRangeException(nameof(burst));
            }

            if (!double.IsFinite(refillPerSecond)
                || refillPerSecond <= 0)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(refillPerSecond));
            }

            Burst = burst;
            RefillPerSecond = refillPerSecond;
            availableTokens = burst;
        }

        public double Burst { get; }

        public double RefillPerSecond { get; }

        public double CompletionTime =>
            pendingCalls == 0
                ? lastTime
                : lastTime + (pendingCalls / RefillPerSecond);

        public void Add(long calls, double time)
        {
            if (calls < 0)
            {
                throw new ArgumentOutOfRangeException(nameof(calls));
            }

            if (time < lastTime)
            {
                throw new ArgumentOutOfRangeException(nameof(time));
            }

            Advance(time);
            pendingCalls += calls;
            var immediate = Math.Min(availableTokens, pendingCalls);
            availableTokens -= immediate;
            pendingCalls -= immediate;
        }

        private void Advance(double time)
        {
            var elapsed = time - lastTime;
            if (pendingCalls == 0)
            {
                availableTokens = Math.Min(
                    Burst,
                    availableTokens
                        + elapsed * RefillPerSecond);
                lastTime = time;
                return;
            }

            var availableWork = availableTokens
                + elapsed * RefillPerSecond;
            if (pendingCalls > availableWork)
            {
                pendingCalls -= availableWork;
                availableTokens = 0;
                lastTime = time;
                return;
            }

            var drainSeconds = Math.Max(
                0,
                (pendingCalls - availableTokens)
                    / RefillPerSecond);
            var tokensAfterDrain = Math.Max(
                0,
                availableTokens - pendingCalls);
            availableTokens = Math.Min(
                Burst,
                tokensAfterDrain
                    + (elapsed - drainSeconds) * RefillPerSecond);
            pendingCalls = 0;
            lastTime = time;
        }
    }

    private sealed record ProbabilityContext(
        long RequiredPlaces,
        long BatchPlaces,
        int PlacesPerHost,
        ExamSpecification Specification,
        PlannerParameters Parameters,
        bool UseNoDataEvidence = false);

    private sealed record WeightedComposition(
        long[] Extras,
        double Probability,
        decimal TotalCostUsd,
        bool FitsStart);

    private sealed record WorkingBufferAllocation(
        WorkingPool Pool,
        long ExtraVms);

    private sealed record MultiPoolBufferSearchResult(
        double Probability,
        IReadOnlyList<WorkingBufferAllocation> Allocations,
        bool FitsStart)
    {
        public long TotalExtra => Allocations.Sum(
            allocation => allocation.ExtraVms);
    }

    private sealed record AllocationEvaluation(
        WorkingAllocation Allocation,
        BufferPlan Buffer,
        SpreadPlan Spread,
        decimal EstimatedCostUsd,
        IReadOnlyList<PlanLimitViolation> LimitViolations,
        StartPlan Start,
        double BatchReleaseSpreadSeconds);

    private sealed record DomainCoverageStatistics(
        string LargestDomain,
        double LargestShare,
        double CoveragePercent,
        bool MeetsTarget,
        long Total);

}
