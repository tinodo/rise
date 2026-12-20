using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Runner;

public static class RunPlanner
{
    public static IReadOnlyList<PoolKey> BuildPoolKeys(
        RunConfiguration config)
    {
        ArgumentNullException.ThrowIfNull(config);
        return config.Pools
            .OrderBy(pool => pool.Region, StringComparer.Ordinal)
            .SelectMany(pool => pool.Zones
                .OrderBy(zone => zone, StringComparer.Ordinal)
                .Select(zone => new PoolKey(
                    config.SubscriptionId,
                    pool.Region,
                    zone,
                    pool.VmSize)))
            .OrderBy(pool => pool.StableId, StringComparer.Ordinal)
            .ToArray();
    }

    public static IReadOnlyList<PoolCapacityAnswer> DryRunCapacity(
        RunConfiguration config,
        DateTimeOffset assessedAtUtc,
        RunnerFault? fault = null)
    {
        var prices = config.Pools.ToDictionary(
            pool => pool.Region + "|" + pool.VmSize,
            pool => pool.PricePerHourUsd,
            StringComparer.OrdinalIgnoreCase);
        return BuildPoolKeys(config)
            .Select(pool =>
            {
                var vCpus = pool.VmSize.Contains(
                    "B2",
                    StringComparison.OrdinalIgnoreCase)
                    ? 2
                    : 1;
                var freeQuotaVCpus =
                    fault is
                    {
                        Kind: RunnerFaultKind.OverstateQuota
                    }
                    && fault.Region.Equals(
                        pool.Region,
                        StringComparison.OrdinalIgnoreCase)
                        ? fault.Value!.Value
                        : 20;
                return new PoolCapacityAnswer(
                    pool,
                    $"dry-run-linux-{pool.VmSize}",
                    pool.VmSize,
                    freeQuotaVCpus,
                    vCpus,
                    true,
                    false,
                    true,
                    true,
                    true,
                    true,
                    prices[pool.Region + "|" + pool.VmSize],
                    "configuratieprijs voor dry-run",
                    assessedAtUtc,
                    assessedAtUtc,
                    300);
            })
            .ToArray();
    }

    public static ExaminationPlan CreatePlan(
        RunConfiguration config,
        IReadOnlyList<PoolCapacityAnswer> capacity,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(config);
        ArgumentNullException.ThrowIfNull(capacity);
        if (nowUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "Planning time must be UTC.",
                nameof(nowUtc));
        }

        var equivalenceClasses = capacity
            .Select(answer => answer.EquivalenceClass)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(value => value, StringComparer.Ordinal)
            .ToArray();
        var specification = new ExamSpecification(
            config.ExamName,
            config.SeatCount,
            1,
            nowUtc.AddMinutes(config.MaxMinutes),
            config.MaxMinutes * 60L,
            0,
            0,
            "UTC",
            config.Pools
                .Select(pool => pool.Region)
                .Distinct(StringComparer.OrdinalIgnoreCase),
            "proof-only",
            new ExamImageProfile(
                "Canonical Ubuntu 22.04",
                "22.04-lts",
                "echo rise-probe-ok"),
            equivalenceClasses,
            new ExamWorkload(
                1,
                1,
                0,
                1),
            "rise-b2-proof",
            buffer: new BufferParameters(
                BufferMode.FixedPercentage,
                startBasisPoints: 0,
                floorBasisPoints: 0,
                targetProbability: 0.01));
        var parameters = new PlannerParameters(
            maxPoolShare: config.Pools.Count == 1 ? 1 : 0.5,
            minPools: Math.Min(2, config.Pools.Count),
            batchSizeFraction: 1,
            maxHostsPerPool: RunnerSafetyPolicy.MaximumVmsPerRun,
            preBufferSeconds: 0,
            l99Seconds: config.MaxMinutes * 60L,
            headroomSeconds: 0,
            planningTimeUtc: nowUtc,
            buffer: specification.Buffer,
            maxVmsPerExam: RunnerSafetyPolicy.MaximumVmsPerRun,
            maxVmsPerSubscription:
                RunnerSafetyPolicy.MaximumVmsPerRun);
        var plan = Planner.CreatePlan(
            specification,
            capacity,
            parameters: parameters);
        ValidatePlan(plan);
        return plan;
    }

    public static void ValidatePlan(ExaminationPlan plan)
    {
        ArgumentNullException.ThrowIfNull(plan);
        var attemptVms = plan.Pools.Sum(pool => pool.AttemptVms);
        if (attemptVms > RunnerSafetyPolicy.MaximumVmsPerRun)
        {
            throw new RunnerSafetyException(
                "MaximumVmsPerRun",
                $"Planner selecteert {attemptVms} VM's, boven de harde grens van 20.");
        }

        if (plan.Cost.TotalUsd is { } total
            && total > RunnerSafetyPolicy.MaximumEstimatedCostUsd)
        {
            throw new RunnerSafetyException(
                "MaximumEstimatedCost",
                $"Het plan kost geraamd {total:0.0000} USD, boven de harde grens van 5 USD.");
        }

        if (plan.UnassignedPlaces != 0)
        {
            throw new RunnerSafetyException(
                "PlanFeasible",
                $"Het plan laat {plan.UnassignedPlaces} plekken niet toegewezen.");
        }
    }
}
