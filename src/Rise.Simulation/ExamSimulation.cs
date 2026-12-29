using Rise.Core;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed class ExamSimulation
{
    private static readonly (GovernorCallKind Kind, double Tokens)[] Primed =
    [
        (GovernorCallKind.ArmRead, 200),
        (GovernorCallKind.ArmWrite, 160),
        (GovernorCallKind.ArmDelete, 160),
        (GovernorCallKind.NetworkRead, 8_000),
        (GovernorCallKind.NetworkWriteOrDelete, 800),
        (GovernorCallKind.ComputePutVm, 1_200),
        (GovernorCallKind.ComputeUpdateVm, 1_200),
        (GovernorCallKind.ComputeDeleteVm, 1_200),
        (GovernorCallKind.ComputeHighCostGet, 720),
        (GovernorCallKind.ComputeOperationRead, 12_000),
    ];

    public async Task<SimulationReport> RunAsync(
        SimulationScenario scenario,
        long seed,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(scenario);
        cancellationToken.ThrowIfCancellationRequested();
        var plan = Planner.CreatePlan(
            scenario.Specification,
            scenario.Pools,
            parameters: scenario.PlannerParameters);
        var startedAt = plan.Start.StartUtc
            is { } plannedStart
            && plannedStart >= scenario.PlanningTimeUtc
            && plannedStart <= plan.Specification.DeadlineUtc
            ? plannedStart
            : scenario.PlanningTimeUtc;
        var clock = new VirtualClock(startedAt);
        var state = ReconcileExamState.FromPlan(plan);
        var store = new InMemorySeatStore();
        await store.SeedAsync(state, cancellationToken).ConfigureAwait(false);
        var compute = new SimulatedAzure(
            clock,
            scenario.Pools,
            scenario.Faults,
            seed);
        var avd = new SimulatedAvdGateway(
            clock,
            compute,
            scenario.Faults,
            seed);
        var probe = new SimulatedProbeGateway(
            clock,
            compute,
            scenario.Faults,
            seed,
            stopAtUtc: scenario.Specification.DeadlineUtc);
        var identity = new SimulatedIdentityGateway(
            clock,
            compute,
            scenario.Faults,
            seed);
        var events = new SimulatedEventSink();
        var guests = scenario.ReconcileParameters is { AvdEnabled: true, HostSteps: { } hostSteps }
            ? new SimulatedGuestWorld(
                clock,
                compute,
                hostSteps.ExpectedTenantId,
                scenario.Faults.Guest,
                seed)
            : null;
        var runner = NewRunner(
            clock,
            store,
            compute,
            avd,
            guests,
            probe,
            identity,
            events,
            PrimeGovernor(scenario.Pools, startedAt));
        var risk = plan.IsFeasible
            ? null
            : new ReconcileRiskSignal(
                0,
                0.95,
                plan.Cost.TotalUsd,
                [
                    new(
                        "extend-deadline",
                        "Extend or reschedule the examination",
                        null),
                    new(
                        "accept-shortage",
                        "Accept fewer ready places",
                        null),
                ]);
        var readyPoints = new List<ReadyPoint>();
        var humanNotifications =
            new Dictionary<string, SimulationHumanNotification>(
                StringComparer.Ordinal);
        var readyReachedAt = default(DateTimeOffset?);
        var restarted = false;
        var restartAt = scenario.RestartAfter is { } restart
            ? startedAt.Add(restart)
            : (DateTimeOffset?)null;
        var ready = 0L;
        var placesPerHost = plan.Specification.PlacesPerHost;
        var nextMinute = startedAt;
        var ticks = 0;
        while (clock.UtcNow <= scenario.Specification.DeadlineUtc)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!restarted
                && restartAt is { } due
                && clock.UtcNow >= due)
            {
                runner = NewRunner(
                    clock,
                    store,
                    compute,
                    avd,
                    guests,
                    probe,
                    identity,
                    events,
                    GovernorSnapshot.Empty);
                restarted = true;
            }

            var tick = await runner.RunAsync(
                new TickRequest(
                    plan.ExamId,
                    scenario.ReconcileParameters,
                    risk: risk,
                    rolloutStartedAtUtc: startedAt),
                cancellationToken).ConfigureAwait(false);
            CollectHumanNotifications(tick, humanNotifications);
            state = await store
                .LoadExamAsync(plan.ExamId, cancellationToken)
                .ConfigureAwait(false)
                ?? throw new InvalidOperationException(
                    "The simulation state disappeared.");
            ready = checked(
                state.Seats.LongCount(
                    seat => seat.State == SeatState.Ready)
                * placesPerHost);
            if (ready >= scenario.RequiredPlaces
                && readyReachedAt is null)
            {
                readyReachedAt = clock.UtcNow;
            }

            if (clock.UtcNow >= nextMinute)
            {
                readyPoints.Add(new(clock.UtcNow, ready));
                nextMinute = nextMinute.AddMinutes(1);
            }

            // Host steps keep running after the target is met, so tick to the deadline.
            if (readyReachedAt is not null
                && scenario.ExpectedToMeetDeadline
                && guests is null)
            {
                if (clock.UtcNow
                    < scenario.Specification.DeadlineUtc)
                {
                    while (nextMinute
                        < scenario.Specification.DeadlineUtc)
                    {
                        readyPoints.Add(new(nextMinute, ready));
                        nextMinute = nextMinute.AddMinutes(1);
                    }

                    clock.AdvanceTo(
                        scenario.Specification.DeadlineUtc);
                    var finalTick = await runner.RunAsync(
                        new TickRequest(
                            plan.ExamId,
                            scenario.ReconcileParameters,
                            risk: risk,
                            rolloutStartedAtUtc: startedAt),
                        cancellationToken).ConfigureAwait(false);
                    CollectHumanNotifications(
                        finalTick,
                        humanNotifications);
                    state = await store
                        .LoadExamAsync(
                            plan.ExamId,
                            cancellationToken)
                        .ConfigureAwait(false)
                        ?? throw new InvalidOperationException(
                            "The simulation state disappeared.");
                    ready = checked(
                        state.Seats.LongCount(
                            seat =>
                                seat.State == SeatState.Ready)
                        * placesPerHost);
                    readyPoints.Add(new(clock.UtcNow, ready));
                }

                break;
            }

            if (clock.UtcNow >= scenario.Specification.DeadlineUtc)
            {
                break;
            }

            var next = clock.UtcNow.Add(scenario.TickInterval);
            clock.AdvanceTo(
                next > scenario.Specification.DeadlineUtc
                    ? scenario.Specification.DeadlineUtc
                    : next);
            ticks++;
            if (ticks > 20_000)
            {
                throw new InvalidOperationException(
                    "The virtual simulation exceeded its tick safety bound.");
            }
        }

        var finalState = await store
            .LoadExamAsync(plan.ExamId, cancellationToken)
            .ConfigureAwait(false)
            ?? throw new InvalidOperationException(
                "The simulation state disappeared.");
        var eventList = events.Events;
        var usage = compute.UsageThrough(
            scenario.Specification.DeadlineUtc);
        var readyAtDeadline = checked(
            finalState.Seats.LongCount(
                seat => seat.State == SeatState.Ready)
            * placesPerHost);
        var ladder = eventList
            .Where(@event => @event.LadderStep is > 0)
            .GroupBy(@event => @event.LadderStep!.Value)
            .Select(group => new LadderUse(
                group.Key,
                group
                    .Where(@event => @event.SeatNumber is > 0)
                    .Select(@event => (
                        @event.SeatNumber,
                        @event.LadderStep))
                    .Distinct()
                    .LongCount()))
            .OrderBy(use => use.Step)
            .ToArray();
        var calls = compute.CallsByKind;
        var governorBuckets = runner.GovernorState.Buckets
            .Select(bucket => new GovernorBucketReport(
                bucket.Key.SubscriptionId,
                bucket.Key.Region,
                bucket.Key.Kind,
                bucket.AvailableTokens,
                Primed.Single(
                    item => item.Kind == bucket.Key.Kind).Tokens,
                bucket.UpdatedAtUtc,
                bucket.RetryAfterUtc))
            .ToArray();
        var planWarnings = BuildPlanWarnings(plan);
        return new SimulationReport(
            scenario.Name,
            seed,
            startedAt,
            scenario.Specification.DeadlineUtc,
            scenario.RequiredPlaces,
            readyAtDeadline,
            readyReachedAt,
            readyPoints,
            ladder,
            finalState.Seats.Sum(
                seat => (long)seat.HighestAttemptIssued),
            calls,
            governorBuckets,
            compute.ThrottleCount,
            compute.ExistingVmCount,
            compute.DuplicateVmCount,
            usage.VmHours,
            usage.CostUsd,
            eventList,
            plan.IsFeasible,
            planWarnings,
            finalState.Seats
                .GroupBy(seat => (seat.State, seat.OperationPhase))
                .Select(group => new SimulationStateCount(
                    group.Key.State,
                    group.Key.OperationPhase,
                    group.LongCount()))
                .ToArray(),
            restarted ? restartAt : null,
            finalState.Seats
                .Select(seat => new SimulationSeatIdentity(
                    seat.SeatNumber,
                    seat.Role,
                    seat.State,
                    seat.Attempt,
                    seat.HighestAttemptIssued,
                    seat.Resources.VmName,
                    seat.Pool.StableId))
                .ToArray(),
            compute.Attempts,
            compute.ReadyVmDeleteCount,
            humanNotifications.Values);
    }

    public Task<SimulationBatchReport> RunAsync(
        string scenarioName,
        int seeds,
        CancellationToken cancellationToken = default) =>
        RunBatchAsync(
            SimulationScenarios.Create(scenarioName),
            seeds,
            cancellationToken);

    public async Task<SimulationBatchReport> RunBatchAsync(
        SimulationScenario scenario,
        int seeds,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(scenario);
        if (seeds <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(seeds));
        }

        var reports = new SimulationReport[seeds];
        await Parallel.ForEachAsync(
            Enumerable.Range(0, seeds),
            new ParallelOptions
            {
                CancellationToken = cancellationToken,
                MaxDegreeOfParallelism = Math.Clamp(
                    Environment.ProcessorCount,
                    1,
                    8),
            },
            async (index, token) =>
            {
                reports[index] = await RunAsync(
                    scenario,
                    index + 1L,
                    token).ConfigureAwait(false);
            }).ConfigureAwait(false);

        return new SimulationBatchReport(
            scenario.Name,
            reports);
    }

    private static TickRunner NewRunner(
        VirtualClock clock,
        InMemorySeatStore store,
        SimulatedAzure compute,
        SimulatedAvdGateway avd,
        SimulatedGuestWorld? guests,
        SimulatedProbeGateway probe,
        SimulatedIdentityGateway identity,
        SimulatedEventSink events,
        GovernorSnapshot initialGovernor) =>
        new(
            clock,
            store,
            compute,
            compute,
            guests is null ? avd : guests,
            probe,
            identity,
            events,
            new TickRunnerOptions(
                maxConcurrentCalls: 1,
                tickBudgetSeconds: 25),
            initialGovernor,
            guests is null ? null : new HostStepPorts(guests, guests, guests, guests));

    private static GovernorSnapshot PrimeGovernor(
        IReadOnlyList<PoolCapacityAnswer> pools,
        DateTimeOffset nowUtc)
    {
        var buckets = new Dictionary<string, GovernorBucketState>(
            StringComparer.Ordinal);
        foreach (var pool in pools)
        {
            foreach (var pair in Primed)
            {
                var call = new GovernorCall(
                    pool.Key.SubscriptionId,
                    pool.Key.Region,
                    pair.Kind);
                buckets[call.Bucket.StableId] =
                    new GovernorBucketState(
                        call.Bucket,
                        pair.Tokens,
                        nowUtc);
            }
        }

        return new GovernorSnapshot(buckets.Values);
    }

    private static void CollectHumanNotifications(
        TickResult tick,
        IDictionary<string, SimulationHumanNotification> notifications)
    {
        foreach (var action in tick.Decision.Actions
            .Where(action => action.HumanNotification is not null))
        {
            var notification = new SimulationHumanNotification(
                tick.CompletedAtUtc,
                action.HumanNotification!);
            notifications.TryAdd(
                notification.ReasonCode,
                notification);
        }
    }

    private static IReadOnlyList<string> BuildPlanWarnings(
        ExaminationPlan plan)
    {
        var warnings = new List<string>();
        if (!plan.Buffer.MeetsTarget)
        {
            warnings.Add($"buffer:{plan.Buffer.CauseCode}");
        }

        if (plan.Start.RiskCode is not null)
        {
            warnings.Add($"start:{plan.Start.RiskCode}");
        }

        warnings.AddRange(
            plan.LimitViolations.Select(
                violation => $"limit:{violation.Code}"));
        return warnings
            .OrderBy(item => item, StringComparer.Ordinal)
            .ToArray();
    }
}
