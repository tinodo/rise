namespace Rise.Core.Distribution;

/// <summary>
/// Step 6: distributes the VMs over the candidates and decides the
/// number of extra VMs.
/// </summary>
/// <remarks>
/// The planner fills the cheapest candidates first within the budgets
/// and the soft share ceilings. It then finds the smallest total that
/// meets the target probability with the exact beta-binomial model of
/// the buffer policy. It finds a cheap plan that fits, not a proven
/// minimum. The result is pure: the same request gives the same plan.
/// The allocations of the plan are listed in the order that the planner
/// filled them: the cheapest first. That is the order in which the VMs
/// are requested. Cheapest is the hourly price divided by the chance that
/// a request succeeds. Without observations every candidate has the same
/// chance, so then it is the hourly price.
/// </remarks>
public static class CandidatePlanner
{
    private const long UnconstrainedCapacity = CapacityBudget.MaximumCapacity;
    private const double ProbabilityTolerance = 1e-12;
    private const long LinearScanExtraVms = 400;

    public static CandidatePlan Plan(PlanRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);

        // A plan that needs a subnet without proof, or a path without an
        // envelope, cannot start. When the qualified candidates are enough,
        // the plan uses only those, and says which subnets it left out.
        var qualified = request.Candidates
            .Where(candidate =>
                !candidate.NeedsCanary && candidate.EgressEnvelopeKnown)
            .ToArray();
        if (qualified.Length > 0 && qualified.Length < request.Candidates.Count)
        {
            var leftOut = request.Candidates
                .Where(candidate =>
                    candidate.NeedsCanary || !candidate.EgressEnvelopeKnown)
                .Select(candidate => candidate.SubnetId)
                .Distinct(StringComparer.Ordinal)
                .OrderBy(subnet => subnet, StringComparer.Ordinal)
                .ToArray();
            var plan = PlanCore(
                new PlanRequest(
                    request.RequiredVms,
                    qualified,
                    request.Budgets,
                    request.Settings,
                    request.AdditionalGaps),
                [
                    new PlanFinding(
                        PlanFindingKind.UnqualifiedCandidatesLeftOut,
                        string.Join(", ", leftOut.Take(3)),
                        leftOut.Length),
                ]);
            if (plan.Outcome != PlanOutcome.Infeasible)
            {
                return plan;
            }
        }

        return PlanCore(request, []);
    }

    private static CandidatePlan PlanCore(
        PlanRequest request,
        IReadOnlyList<PlanFinding> notes)
    {
        var problem = new Problem(request);
        var findings = new List<PlanFinding>();
        var required = request.RequiredVms;
        var settings = request.Settings;

        var fill = problem.MaximumFill();
        var maximum = fill.Total;
        var upper = problem.UpperBound();
        if (maximum < required)
        {
            findings.Add(
                upper < required
                    ? new PlanFinding(
                        PlanFindingKind.MaximumBelowRequired,
                        string.Empty,
                        upper,
                        required)
                    : new PlanFinding(
                        PlanFindingKind.MaximumUndetermined,
                        string.Empty,
                        maximum,
                        upper));
            var shortAllocation = problem.Allocate(maximum).Allocation;
            findings.AddRange(problem.Gaps(shortAllocation));
            return problem.Build(
                PlanOutcome.Infeasible,
                shortAllocation,
                maximum,
                0,
                maximum,
                upper,
                findings,
                []);
        }

        var minimal = problem.MinimalTotalForTarget(required, maximum);
        var calculatedExtra = (minimal ?? maximum) - required;
        var policyTotal = required + problem.ExtraByPolicy(
            required,
            calculatedExtra);
        var clamped = policyTotal > maximum;
        var total = Math.Min(policyTotal, maximum);

        var attempt = problem.Allocate(total);
        var trimmedByCost = false;
        var overCeiling = false;
        if (settings.CostCeiling is not null)
        {
            var affordable = problem.CostBound(total, out overCeiling);
            if (affordable < total)
            {
                total = affordable;
                attempt = problem.Allocate(total);
                trimmedByCost = true;
            }
        }

        var probability = problem.Probability(attempt.Allocation, total);
        var belowTarget = probability
            < settings.Buffer.TargetProbability - ProbabilityTolerance;
        if (belowTarget)
        {
            if (trimmedByCost || overCeiling)
            {
                findings.Add(new PlanFinding(PlanFindingKind.BelowTargetByCost));
            }
            else if (minimal is null || clamped)
            {
                findings.Add(
                    new PlanFinding(PlanFindingKind.BelowTargetByCapacity));
            }
            else
            {
                findings.Add(new PlanFinding(
                    PlanFindingKind.BelowTargetByBufferPolicy));
            }
        }
        else if (trimmedByCost)
        {
            findings.Add(new PlanFinding(
                PlanFindingKind.CostCeilingLimitsExtraVms,
                string.Empty,
                total,
                policyTotal));
        }

        if (overCeiling && settings.CostCeiling is { } ceiling)
        {
            findings.Add(new PlanFinding(
                PlanFindingKind.CostCeilingExceeded,
                string.Empty,
                Hundredths(problem.CeilingCost(attempt.Allocation)),
                Hundredths(ceiling)));
        }

        if (attempt.RegionShareLapsed)
        {
            findings.Add(new PlanFinding(PlanFindingKind.RegionShareLapsed));
        }

        if (attempt.SizeShareLapsed)
        {
            findings.Add(new PlanFinding(PlanFindingKind.SizeShareLapsed));
        }

        if (attempt.PackingFallback)
        {
            findings.Add(new PlanFinding(PlanFindingKind.PackingOrderFallback));
        }

        if (total > settings.ProvenScaleVms)
        {
            findings.Add(new PlanFinding(
                PlanFindingKind.NotProvenAtScale,
                string.Empty,
                total,
                settings.ProvenScaleVms));
        }

        var gaps = problem.Gaps(attempt.Allocation);
        var unpriced = problem.SizesWithoutConservativePrice(attempt.Allocation);
        if (unpriced.Count > 0)
        {
            var missingPrice = new PlanFinding(
                PlanFindingKind.ConservativePriceMissing,
                string.Join(", ", unpriced.Take(5)),
                unpriced.Count);

            // Under a cost ceiling the cost cannot be checked against the
            // conservative price without it: that is a gap, not a remark.
            if (settings.CostCeiling is not null)
            {
                gaps.Add(missingPrice);
            }
            else
            {
                findings.Add(missingPrice);
            }
        }

        findings.AddRange(gaps);
        foreach (var region in attempt.Allocation
            .Select((vms, index) => (Candidate: request.Candidates[index], Vms: vms))
            .Where(item => item.Vms > 0)
            .GroupBy(item => item.Candidate.Region, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal))
        {
            var vms = region.Sum(item => item.Vms);
            if (settings.MaxVmsPerRegionAndImage is { } limit && vms > limit)
            {
                findings.Add(new PlanFinding(
                    PlanFindingKind.ImageLimitPerRegion,
                    region.Key,
                    vms,
                    limit));
            }
        }

        var cohorts = problem.CohortsWithoutObservations(
            attempt.Allocation,
            out var cohortCount);
        if (cohorts > 0)
        {
            findings.Add(new PlanFinding(
                PlanFindingKind.NoObservations,
                string.Empty,
                cohorts,
                cohortCount));
        }

        var (scenarios, zoneMappingUnknown) = problem.Scenarios(
            attempt.Allocation,
            total);
        if (zoneMappingUnknown)
        {
            findings.Add(new PlanFinding(PlanFindingKind.ZoneMappingUnknown));
        }

        findings.AddRange(notes);
        var outcome = gaps.Count > 0
            ? PlanOutcome.NotQualified
            : belowTarget || overCeiling
                ? PlanOutcome.FeasibleBelowTarget
                : PlanOutcome.FeasibleWithTarget;
        return problem.Build(
            outcome,
            attempt.Allocation,
            total,
            probability,
            maximum,
            upper,
            findings,
            scenarios);
    }

    private static long Hundredths(decimal amount)
    {
        return (long)Math.Round(
            amount * 100,
            MidpointRounding.AwayFromZero);
    }

    private sealed record Attempt(
        long[] Allocation,
        long Placed,
        bool RegionShareLapsed,
        bool SizeShareLapsed,
        bool PackingFallback);

    private sealed record Fill(long[] Allocation, long Total);

    private sealed record Domain(string Label, long Lost, HashSet<int> Members);

    private sealed class Problem
    {
        private static readonly BudgetKind[] GroupLocalKinds =
        [
            BudgetKind.RegionalVCpus,
            BudgetKind.FamilyVCpus,
            BudgetKind.SubnetAddresses,
            BudgetKind.SubnetMaxVms,
        ];

        private static readonly BudgetKind[] GlobalKinds =
        [
            BudgetKind.EgressConcurrentVms,
        ];

        private readonly PlanRequest _request;
        private readonly PlanCandidate[] _candidates;
        private readonly long[] _capacity;
        private readonly BudgetKind[] _kinds;
        private readonly int[][] _useBudget;
        private readonly long[][] _useWeight;
        private readonly long[] _singleCap;
        private readonly int[] _cheapOrder;
        private readonly int[] _groupRank;
        private readonly int[][] _fillOrders;
        private readonly int[] _bestFillOrder;
        private readonly Fill _maximumFill;
        private readonly int[] _groupOf;
        private readonly int[][] _groupMembers;
        private readonly Dictionary<long, Attempt> _attempts = [];
        private readonly Dictionary<long, double> _probabilities = [];

        public Problem(PlanRequest request)
        {
            _request = request;
            _candidates = [.. request.Candidates];
            var budgetIndex = new Dictionary<string, int>(
                StringComparer.Ordinal);
            _capacity = new long[request.Budgets.Count];
            _kinds = new BudgetKind[request.Budgets.Count];
            for (var index = 0; index < request.Budgets.Count; index++)
            {
                budgetIndex[request.Budgets[index].Id] = index;
                _capacity[index] = request.Budgets[index].Capacity;
                _kinds[index] = request.Budgets[index].Kind;
            }

            _useBudget = new int[_candidates.Length][];
            _useWeight = new long[_candidates.Length][];
            _singleCap = new long[_candidates.Length];
            _groupOf = new int[_candidates.Length];
            var groupIndex = new Dictionary<string, int>(
                StringComparer.Ordinal);
            var groups = new List<List<int>>();
            for (var index = 0; index < _candidates.Length; index++)
            {
                var uses = _candidates[index].Uses;
                _useBudget[index] = new int[uses.Count];
                _useWeight[index] = new long[uses.Count];
                var cap = UnconstrainedCapacity;
                for (var use = 0; use < uses.Count; use++)
                {
                    _useBudget[index][use] = budgetIndex[uses[use].BudgetId];
                    _useWeight[index][use] = uses[use].WeightPerVm;
                    cap = Math.Min(
                        cap,
                        _capacity[_useBudget[index][use]]
                            / uses[use].WeightPerVm);
                }

                _singleCap[index] = cap;
                var groupKey = _candidates[index].PlacementKey;
                if (!groupIndex.TryGetValue(groupKey, out var group))
                {
                    group = groups.Count;
                    groupIndex[groupKey] = group;
                    groups.Add([]);
                }

                _groupOf[index] = group;
                groups[group].Add(index);
            }

            _groupMembers = [.. groups.Select(members => members.ToArray())];

            var currencies = _candidates
                .Select(candidate => candidate.Currency)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToArray();
            if (currencies.Length > 1)
            {
                throw new ArgumentException(
                    "All candidates must use the same currency.",
                    nameof(request));
            }

            Currency = currencies.Length == 1 ? currencies[0] : "USD";
            var reliability = _candidates
                .Select(candidate => EffectivePrice(candidate))
                .ToArray();
            _cheapOrder = Enumerable.Range(0, _candidates.Length)
                .Where(index => _singleCap[index] > 0)
                .OrderBy(index => reliability[index])
                .ThenBy(index => _candidates[index].VCpus)
                .ThenBy(index => _candidates[index].Id, StringComparer.Ordinal)
                .ToArray();

            // The place of a group (one size in one subnet, all its zones)
            // in the cheap order. The plan lists its allocations by it.
            _groupRank = new int[_groupMembers.Length];
            Array.Fill(_groupRank, int.MaxValue);
            for (var position = 0; position < _cheapOrder.Length; position++)
            {
                var group = _groupOf[_cheapOrder[position]];
                if (_groupRank[group] == int.MaxValue)
                {
                    _groupRank[group] = position;
                }
            }

            _fillOrders =
            [
                Enumerable.Range(0, _candidates.Length)
                    .Where(index => _singleCap[index] > 0)
                    .OrderBy(index => _candidates[index].VCpus)
                    .ThenBy(index => reliability[index])
                    .ThenBy(index => _candidates[index].Id, StringComparer.Ordinal)
                    .ToArray(),
                Enumerable.Range(0, _candidates.Length)
                    .Where(index => _singleCap[index] > 0)
                    .OrderBy(index => NormalizedConsumption(index))
                    .ThenBy(index => _candidates[index].VCpus)
                    .ThenBy(index => reliability[index])
                    .ThenBy(index => _candidates[index].Id, StringComparer.Ordinal)
                    .ToArray(),
            ];
            _bestFillOrder = _fillOrders[0];
            _maximumFill = FillInOrder(
                _bestFillOrder,
                (long[])_capacity.Clone(),
                _ => false);
            foreach (var order in _fillOrders.Skip(1))
            {
                var fill = FillInOrder(
                    order,
                    (long[])_capacity.Clone(),
                    _ => false);
                if (fill.Total > _maximumFill.Total)
                {
                    _maximumFill = fill;
                    _bestFillOrder = order;
                }
            }
        }

        public string Currency { get; }

        /// <summary>
        /// The best of two filling orders: the fewest vCPUs first, and
        /// the smallest share of the limits first. Both are feasible, so
        /// the better one is a lower bound of the true maximum.
        /// </summary>
        public Fill MaximumFill()
        {
            return _maximumFill;
        }

        public long UpperBound()
        {
            var groups = Enumerable.Range(0, _candidates.Length)
                .GroupBy(
                    index => FormattableString.Invariant(
                        $"{_candidates[index].SubscriptionId}|{_candidates[index].Region}"),
                    StringComparer.Ordinal);
            long sum = 0;
            foreach (var group in groups)
            {
                var indices = group.ToArray();
                var bound = indices.Sum(index => _singleCap[index]);
                foreach (var kind in GroupLocalKinds)
                {
                    bound = Math.Min(bound, KindBound(kind, indices));
                }

                sum += bound;
            }

            var all = Enumerable.Range(0, _candidates.Length).ToArray();
            foreach (var kind in GlobalKinds)
            {
                sum = Math.Min(sum, KindBound(kind, all));
            }

            return sum;
        }

        /// <summary>
        /// The smallest total that meets the target. The allocation changes
        /// with the total, so the probability does not have to grow with
        /// the total. The search therefore tries every total from the
        /// required VMs upward: the first one that meets the target is the
        /// smallest. Beyond <see cref="LinearScanExtraVms"/> extra VMs (only
        /// for very large plans) it takes growing steps and then tries every
        /// total inside the step that first meets the target. The result is
        /// then the best found.
        /// </summary>
        public long? MinimalTotalForTarget(long required, long maximum)
        {
            var target = _request.Settings.Buffer.TargetProbability;
            var linearEnd = Math.Min(maximum, required + LinearScanExtraVms);
            for (var total = required; total <= linearEnd; total++)
            {
                if (Meets(total, target))
                {
                    return total;
                }
            }

            if (linearEnd >= maximum)
            {
                return null;
            }

            var failed = linearEnd;
            var step = Math.Max(1, (linearEnd - required) / 8);
            while (true)
            {
                var current = Math.Min(failed + step, maximum);
                if (Meets(current, target))
                {
                    for (var total = failed + 1; total < current; total++)
                    {
                        if (Meets(total, target))
                        {
                            return total;
                        }
                    }

                    return current;
                }

                if (current >= maximum)
                {
                    return null;
                }

                failed = current;
                step += Math.Max(1, step / 4);
            }
        }

        public long ExtraByPolicy(long required, long calculatedExtra)
        {
            var parameters = _request.Settings.Buffer;
            var floor = Ceiling(required, parameters.FloorBasisPoints);
            var start = parameters.FixedExtraVms
                ?? (parameters.StartBasisPoints is int startBasisPoints
                    ? Ceiling(required, startBasisPoints)
                    : calculatedExtra);
            return parameters.Mode switch
            {
                BufferMode.Adaptive when parameters.StartBasisPoints is not null
                    => Math.Min(start, Math.Max(floor, calculatedExtra)),
                BufferMode.Adaptive => Math.Max(floor, calculatedExtra),
                BufferMode.Calculated => calculatedExtra,
                BufferMode.FixedPercentage => start,
                _ => throw new ArgumentOutOfRangeException(nameof(parameters)),
            };
        }

        public Attempt Allocate(long total)
        {
            if (_attempts.TryGetValue(total, out var cached))
            {
                return cached;
            }

            var settings = _request.Settings;
            var regionCap = ShareCap(total, settings.MaxRegionShare);
            var sizeCap = ShareCap(total, settings.MaxSizeShare);
            Attempt? result = null;
            foreach (var (useRegion, useSize, order, packing) in
                new (bool, bool, int[], bool)[]
                {
                    (true, true, _cheapOrder, false),
                    (false, true, _cheapOrder, false),
                    (true, false, _cheapOrder, false),
                    (false, false, _cheapOrder, false),
                    (false, false, _bestFillOrder, true),
                })
            {
                var attempt = Try(
                    total,
                    order,
                    useRegion ? regionCap : null,
                    useSize ? sizeCap : null);
                if (attempt.Placed == total)
                {
                    result = attempt with
                    {
                        RegionShareLapsed = !useRegion && regionCap is not null,
                        SizeShareLapsed = !useSize && sizeCap is not null,
                        PackingFallback = packing,
                    };
                    break;
                }
            }

            result ??= Try(total, _bestFillOrder, null, null);
            _attempts[total] = result;
            return result;
        }

        public double Probability(long[] allocation, long total)
        {
            var required = _request.RequiredVms;
            var cohorts = new SortedDictionary<string, long>(
                StringComparer.Ordinal);
            var evidence = new Dictionary<string, BufferEvidence>(
                StringComparer.Ordinal);
            for (var index = 0; index < _candidates.Length; index++)
            {
                if (allocation[index] == 0)
                {
                    continue;
                }

                var key = _candidates[index].CohortKey;
                cohorts[key] = cohorts.GetValueOrDefault(key) + allocation[index];
                evidence[key] = _candidates[index].Evidence;
            }

            var extra = total - required;
            var inputs = new List<CohortBufferInput>();
            foreach (var (key, vms) in cohorts)
            {
                var cohortExtra = Math.Min(vms, extra);
                extra -= cohortExtra;
                inputs.Add(new CohortBufferInput(
                    key,
                    vms - cohortExtra,
                    cohortExtra,
                    evidence[key],
                    _request.Settings.Buffer));
            }

            return MultiPoolBufferCalculator.CalculateProbability(inputs);
        }

        /// <summary>
        /// The largest total, at most <paramref name="total"/>, whose cost
        /// stays under the ceiling. The cost does not have to grow with the
        /// total (the allocation changes with it), so every total is tried
        /// from the top. When even the required VMs cost more, it returns
        /// the required VMs and sets <paramref name="overCeiling"/>: the
        /// plan is then over the ceiling and a human decides.
        /// </summary>
        public long CostBound(long total, out bool overCeiling)
        {
            overCeiling = false;
            var ceiling = _request.Settings.CostCeiling;
            if (ceiling is null)
            {
                return total;
            }

            for (var candidate = total;
                candidate >= _request.RequiredVms;
                candidate--)
            {
                if (CostForCeiling(Allocate(candidate).Allocation) <= ceiling)
                {
                    return candidate;
                }
            }

            overCeiling = true;
            return _request.RequiredVms;
        }

        public decimal CeilingCost(long[] allocation)
        {
            return CostForCeiling(allocation);
        }

        /// <summary>
        /// The chosen combinations of region and size without any
        /// observation: the probability uses the prior for them.
        /// </summary>
        public long CohortsWithoutObservations(
            long[] allocation,
            out long cohortCount)
        {
            var evidence = new Dictionary<string, BufferEvidence>(
                StringComparer.Ordinal);
            for (var index = 0; index < _candidates.Length; index++)
            {
                if (allocation[index] > 0)
                {
                    evidence[_candidates[index].CohortKey] =
                        _candidates[index].Evidence;
                }
            }

            cohortCount = evidence.Count;
            var probeWeight = _request.Settings.Buffer.ProbeWeight;
            return evidence.Values.Count(item =>
                item.FirstAttempts + (probeWeight * item.ProbeAttempts) <= 0);
        }

        public List<string> SizesWithoutConservativePrice(long[] allocation)
        {
            return _candidates
                .Where((candidate, index) =>
                    allocation[index] > 0
                    && candidate.ConservativePricePerHour is null)
                .Select(candidate => candidate.VmSizeName)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .OrderBy(name => name, StringComparer.Ordinal)
                .ToList();
        }

        public List<PlanFinding> Gaps(long[] allocation)
        {
            var gaps = new List<PlanFinding>();
            var subnets = new SortedSet<string>(StringComparer.Ordinal);
            var paths = new SortedSet<string>(StringComparer.Ordinal);
            for (var index = 0; index < _candidates.Length; index++)
            {
                if (allocation[index] == 0)
                {
                    continue;
                }

                var candidate = _candidates[index];
                if (candidate.NeedsCanary)
                {
                    subnets.Add(candidate.SubnetId);
                }

                if (!candidate.EgressEnvelopeKnown)
                {
                    paths.Add(candidate.EgressPath);
                }
            }

            gaps.AddRange(subnets.Select(subnet =>
                new PlanFinding(PlanFindingKind.SubnetNotProven, subnet)));
            gaps.AddRange(paths.Select(path =>
                new PlanFinding(PlanFindingKind.EgressEnvelopeMissing, path)));
            gaps.AddRange(_request.AdditionalGaps);
            return gaps;
        }

        public (List<ScenarioResult> Results, bool ZoneMappingUnknown) Scenarios(
            long[] allocation,
            long total)
        {
            var results = new List<ScenarioResult>();
            var zoneMappingUnknown = false;
            foreach (var level in Enum.GetValues<ScenarioLevel>())
            {
                var unknown = false;
                var domains = level == ScenarioLevel.Zone
                    ? ZoneDomains(allocation, out unknown)
                    : SimpleDomains(level, allocation);
                zoneMappingUnknown |= unknown;
                if (domains.Count == 0)
                {
                    continue;
                }

                var worst = domains
                    .OrderByDescending(domain => domain.Lost)
                    .ThenBy(domain => domain.Label, StringComparer.Ordinal)
                    .First();
                var breaching = domains.Count(
                    domain => total - domain.Lost < _request.RequiredVms);
                var headroom = HeadroomOutside(
                    allocation,
                    worst.Members.Contains);
                var remaining = total - worst.Lost;
                results.Add(new ScenarioResult(
                    level,
                    worst.Label,
                    worst.Lost,
                    remaining,
                    breaching,
                    headroom,
                    remaining >= _request.RequiredVms,
                    remaining + headroom >= _request.RequiredVms));
            }

            return (results, zoneMappingUnknown);
        }

        /// <summary>
        /// The domains for the levels region and size in a region. A domain
        /// holds every candidate with its key, used or not, because the
        /// unused candidates fall out with it.
        /// </summary>
        private List<Domain> SimpleDomains(
            ScenarioLevel level,
            long[] allocation)
        {
            var domains = new List<Domain>();
            var groups = Enumerable.Range(0, _candidates.Length)
                .GroupBy(
                    index => DomainKey(level, _candidates[index]),
                    StringComparer.Ordinal);
            foreach (var group in groups)
            {
                var lost = group.Sum(index => allocation[index]);
                if (lost > 0)
                {
                    domains.Add(new Domain(
                        DomainLabel(level, _candidates[group.First()]),
                        lost,
                        [.. group]));
                }
            }

            return domains;
        }

        /// <summary>
        /// The zone domains. Zone numbers can map to different physical
        /// zones per subscription. With VMs of one subscription in a region
        /// every zone is a domain. With VMs of several subscriptions in a
        /// region the zones may coincide, so the worst case is one domain:
        /// the largest zone of every subscription falls out together.
        /// </summary>
        private List<Domain> ZoneDomains(
            long[] allocation,
            out bool mappingUnknown)
        {
            mappingUnknown = false;
            var domains = new List<Domain>();
            var regions = Enumerable.Range(0, _candidates.Length)
                .Where(index => _candidates[index].Zone != RegionalZone)
                .GroupBy(
                    index => _candidates[index].Region,
                    StringComparer.Ordinal)
                .OrderBy(group => group.Key, StringComparer.Ordinal);
            foreach (var region in regions)
            {
                var zones = region
                    .GroupBy(index => (
                        Subscription: _candidates[index].SubscriptionId,
                        Zone: _candidates[index].Zone))
                    .Select(group => (
                        group.Key.Subscription,
                        group.Key.Zone,
                        Members: group.ToArray(),
                        Lost: group.Sum(index => allocation[index])))
                    .Where(zone => zone.Lost > 0)
                    .ToArray();
                if (zones.Length == 0)
                {
                    continue;
                }

                var subscriptions = zones
                    .Select(zone => zone.Subscription)
                    .Distinct(StringComparer.Ordinal)
                    .ToArray();

                // Another subscription may hold zonal candidates in this region
                // without VMs. Its zone numbers can point at the zone that falls
                // out, so its room does not count as room outside the domain.
                var spare = region
                    .Where(index => !subscriptions.Contains(
                        _candidates[index].SubscriptionId))
                    .ToArray();
                if (spare.Length > 0)
                {
                    mappingUnknown = true;
                }

                if (subscriptions.Length == 1)
                {
                    domains.AddRange(zones.Select(zone => new Domain(
                        $"{region.Key}|{zone.Zone}",
                        zone.Lost,
                        [.. zone.Members, .. spare])));
                    continue;
                }

                mappingUnknown = true;
                var largest = subscriptions
                    .Select(subscription => zones
                        .Where(zone => zone.Subscription == subscription)
                        .OrderByDescending(zone => zone.Lost)
                        .ThenBy(zone => zone.Zone, StringComparer.Ordinal)
                        .First())
                    .ToArray();
                domains.Add(new Domain(
                    $"{region.Key}|?",
                    largest.Sum(zone => zone.Lost),
                    [.. largest.SelectMany(zone => zone.Members), .. spare]));
            }

            return domains;
        }

        public CandidatePlan Build(
            PlanOutcome outcome,
            long[] allocation,
            long total,
            double probability,
            long maximum,
            long upper,
            List<PlanFinding> findings,
            IEnumerable<ScenarioResult> scenarios)
        {
            var allocations = new List<CandidateAllocation>();
            decimal expected = 0;
            decimal? conservative = 0;
            var hours = (decimal)_request.Settings.BillableHours;
            var listed = Enumerable.Range(0, _candidates.Length)
                .Where(index => allocation[index] > 0)
                .OrderBy(index => _groupRank[_groupOf[index]])
                .ThenBy(index => index);
            foreach (var index in listed)
            {
                var candidate = _candidates[index];
                allocations.Add(new CandidateAllocation(
                    candidate,
                    allocation[index]));
                expected += allocation[index]
                    * candidate.ExpectedPricePerHour
                    * hours;
                conservative = candidate.ConservativePricePerHour is null
                    ? null
                    : conservative
                        + (allocation[index]
                            * candidate.ConservativePricePerHour
                            * hours);
            }

            return new CandidatePlan(
                outcome,
                _request.RequiredVms,
                total,
                probability,
                _request.Settings.Buffer.TargetProbability,
                allocations,
                expected,
                conservative,
                Currency,
                maximum,
                upper,
                scenarios,
                findings);
        }

        private bool Meets(long total, double target)
        {
            if (!_probabilities.TryGetValue(total, out var probability))
            {
                probability = Probability(Allocate(total).Allocation, total);
                _probabilities[total] = probability;
            }

            return probability >= target;
        }

        private decimal CostForCeiling(long[] allocation)
        {
            var hours = (decimal)_request.Settings.BillableHours;
            var useConservative = _candidates
                .Where((_, index) => allocation[index] > 0)
                .All(candidate => candidate.ConservativePricePerHour is not null);
            decimal sum = 0;
            for (var index = 0; index < _candidates.Length; index++)
            {
                if (allocation[index] == 0)
                {
                    continue;
                }

                var candidate = _candidates[index];
                var price = useConservative
                    ? candidate.ConservativePricePerHour!.Value
                    : candidate.ExpectedPricePerHour;
                sum += allocation[index] * price * hours;
            }

            return sum;
        }

        private Attempt Try(
            long total,
            int[] order,
            long? regionCap,
            long? sizeCap)
        {
            var remaining = (long[])_capacity.Clone();
            var allocation = new long[_candidates.Length];
            var regionPlaced = new Dictionary<string, long>(
                StringComparer.Ordinal);
            var sizePlaced = new Dictionary<string, long>(
                StringComparer.Ordinal);
            var handled = new bool[_groupMembers.Length];
            long placed = 0;
            long rotation = 0;
            foreach (var index in order)
            {
                if (placed >= total)
                {
                    break;
                }

                var group = _groupOf[index];
                if (handled[group])
                {
                    continue;
                }

                handled[group] = true;
                var members = _groupMembers[group];
                var candidate = _candidates[index];
                var take = Math.Min(
                    total - placed,
                    Available(index, remaining));
                if (regionCap is { } regionLimit)
                {
                    take = Math.Min(
                        take,
                        regionLimit
                            - regionPlaced.GetValueOrDefault(candidate.Region));
                }

                if (sizeCap is { } sizeLimit)
                {
                    take = Math.Min(
                        take,
                        sizeLimit
                            - sizePlaced.GetValueOrDefault(candidate.VmSize));
                }

                if (take <= 0)
                {
                    continue;
                }

                // The zones of one size in one subnet cost the same and
                // share every limit, so the VMs go evenly over the zones.
                var each = take / members.Length;
                var surplus = (int)(take % members.Length);
                var start = (int)(rotation % members.Length);
                for (var offset = 0; offset < members.Length; offset++)
                {
                    allocation[members[(start + offset) % members.Length]] =
                        each + (offset < surplus ? 1 : 0);
                }

                rotation += surplus;
                placed += take;
                Consume(index, take, remaining);
                regionPlaced[candidate.Region] =
                    regionPlaced.GetValueOrDefault(candidate.Region) + take;
                sizePlaced[candidate.VmSize] =
                    sizePlaced.GetValueOrDefault(candidate.VmSize) + take;
            }

            return new Attempt(allocation, placed, false, false, false);
        }

        private Fill FillInOrder(
            int[] order,
            long[] remaining,
            Func<int, bool> excluded)
        {
            var allocation = new long[_candidates.Length];
            long total = 0;
            foreach (var index in order)
            {
                if (excluded(index))
                {
                    continue;
                }

                var take = Available(index, remaining);
                if (take <= 0)
                {
                    continue;
                }

                allocation[index] = take;
                total += take;
                Consume(index, take, remaining);
            }

            return new Fill(allocation, total);
        }

        private long HeadroomOutside(
            long[] allocation,
            Func<int, bool> inDomain)
        {
            var remaining = (long[])_capacity.Clone();
            for (var index = 0; index < _candidates.Length; index++)
            {
                if (allocation[index] == 0)
                {
                    continue;
                }

                var sign = inDomain(index) ? 0 : 1;
                Consume(index, allocation[index] * sign, remaining);
            }

            var best = 0L;
            foreach (var order in _fillOrders)
            {
                best = Math.Max(
                    best,
                    FillInOrder(order, (long[])remaining.Clone(), inDomain)
                        .Total);
            }

            return best;
        }

        private double NormalizedConsumption(int index)
        {
            double sum = 0;
            for (var use = 0; use < _useBudget[index].Length; use++)
            {
                sum += (double)_useWeight[index][use]
                    / Math.Max(1, _capacity[_useBudget[index][use]]);
            }

            return sum;
        }

        private long Available(int index, long[] remaining)
        {
            var take = UnconstrainedCapacity;
            for (var use = 0; use < _useBudget[index].Length; use++)
            {
                take = Math.Min(
                    take,
                    remaining[_useBudget[index][use]]
                        / _useWeight[index][use]);
            }

            return take;
        }

        private void Consume(int index, long vms, long[] remaining)
        {
            for (var use = 0; use < _useBudget[index].Length; use++)
            {
                remaining[_useBudget[index][use]] -=
                    vms * _useWeight[index][use];
            }
        }

        private long KindBound(BudgetKind kind, int[] indices)
        {
            long total = 0;
            var members = new SortedDictionary<int, List<int>>();
            foreach (var index in indices)
            {
                var budget = BudgetOfKind(index, kind);
                if (budget is null)
                {
                    total += _singleCap[index];
                    continue;
                }

                if (!members.TryGetValue(budget.Value, out var list))
                {
                    list = [];
                    members[budget.Value] = list;
                }

                list.Add(index);
            }

            foreach (var (budget, list) in members)
            {
                var minimumWeight = list.Min(index => WeightOn(index, budget));
                total += Math.Min(
                    _capacity[budget] / minimumWeight,
                    list.Sum(index => _singleCap[index]));
            }

            return total;
        }

        private int? BudgetOfKind(int index, BudgetKind kind)
        {
            for (var use = 0; use < _useBudget[index].Length; use++)
            {
                if (_kinds[_useBudget[index][use]] == kind)
                {
                    return _useBudget[index][use];
                }
            }

            return null;
        }

        private long WeightOn(int index, int budget)
        {
            for (var use = 0; use < _useBudget[index].Length; use++)
            {
                if (_useBudget[index][use] == budget)
                {
                    return _useWeight[index][use];
                }
            }

            throw new InvalidOperationException("The candidate does not use the budget.");
        }

        private double EffectivePrice(PlanCandidate candidate)
        {
            var posterior = BufferPolicy.PosteriorParameters(
                candidate.Evidence,
                _request.Settings.Buffer);
            var failure = posterior.Alpha / (posterior.Alpha + posterior.Beta);
            return (double)candidate.ExpectedPricePerHour
                / Math.Max(1 - failure, 1e-6);
        }

        private static string DomainKey(
            ScenarioLevel level,
            PlanCandidate candidate)
        {
            return level switch
            {
                ScenarioLevel.Region => candidate.Region,
                ScenarioLevel.SizeInRegion =>
                    $"{candidate.Region}|{candidate.VmSize}",
                _ => throw new ArgumentOutOfRangeException(nameof(level)),
            };
        }

        private static string DomainLabel(
            ScenarioLevel level,
            PlanCandidate candidate)
        {
            return level switch
            {
                ScenarioLevel.Region => candidate.Region,
                ScenarioLevel.SizeInRegion =>
                    $"{candidate.Region}|{candidate.VmSizeName}",
                _ => throw new ArgumentOutOfRangeException(nameof(level)),
            };
        }

        // "At most" a share of the total, rounded up: with a round-down a
        // small plan would need more regions or sizes than it has.
        private static long? ShareCap(long total, double share)
        {
            if (share >= 1)
            {
                return null;
            }

            return (long)Math.Ceiling(share * total);
        }

        private static long Ceiling(long required, long basisPoints)
        {
            var scaled = (decimal)required * basisPoints
                / BufferParameters.BasisPointScale;
            return (long)Math.Ceiling(scaled);
        }

        private const string RegionalZone = "none";
    }
}
