using System.Security.Cryptography;
using System.Text;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed class ExamFuzzer
{
    public async Task<FuzzBatchReport> RunAsync(
        long seeds,
        long seedStart = 1,
        bool verifyDeterminism = true,
        CancellationToken cancellationToken = default)
    {
        if (seeds <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(seeds));
        }

        if (checked(seedStart + seeds - 1) <= 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(seedStart));
        }

        var runs = new FuzzSeedReport[(int)seeds];
        await Parallel.ForEachAsync(
            Enumerable.Range(0, checked((int)seeds)),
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
                var seed = checked(seedStart + index);
                var scenario = FuzzScenarioFactory.Create(seed);
                runs[index] = await RunSeedAsync(
                    scenario,
                    seed,
                    verifyDeterminism,
                    token).ConfigureAwait(false);
            }).ConfigureAwait(false);
        return new FuzzBatchReport(
            seedStart,
            seeds,
            runs);
    }

    public async Task<FuzzSeedReport> RunSeedAsync(
        FuzzGeneratedScenario generated,
        long seed,
        bool verifyDeterminism = true,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(generated);
        var first = await RunSingleAsync(
            generated,
            seed,
            cancellationToken).ConfigureAwait(false);
        if (!verifyDeterminism)
        {
            return first;
        }

        var second = await RunSingleAsync(
            generated,
            seed,
            cancellationToken).ConfigureAwait(false);
        var violations = first.Violations.ToList();
        if (!string.Equals(
            first.TraceHash,
            second.TraceHash,
            StringComparison.Ordinal))
        {
            violations.Add(new(
                FuzzInvariant.DeterministicTrace,
                $"Hash changed: {first.TraceHash} != {second.TraceHash}.",
                first.Scenario.Scenario.PlanningTimeUtc));
        }

        return new FuzzSeedReport(
            first.Seed,
            first.Scenario,
            first.TraceHash,
            violations,
            first.Trace,
            first.ReadyAtEnd,
            first.ActiveVmCount,
            first.DistinctAttemptCount,
            first.CrashCount,
            first.Injected429Count,
            first.Natural429Count,
            true);
    }

    private static async Task<FuzzSeedReport> RunSingleAsync(
        FuzzGeneratedScenario generated,
        long seed,
        CancellationToken cancellationToken)
    {
        var scenario = generated.Scenario;
        var trace = new FuzzTraceRecorder();
        var violations = new List<FuzzViolation>();
        var plan = Planner.CreatePlan(
            scenario.Specification,
            scenario.Pools,
            parameters: scenario.PlannerParameters);
        var startedAt = plan.Start.StartUtc is { } start
            && start >= scenario.PlanningTimeUtc
            ? start
            : scenario.PlanningTimeUtc;
        var clock = new VirtualClock(startedAt);
        var store = new InMemorySeatStore();
        await store
            .SeedAsync(
                ReconcileExamState.FromPlan(plan),
                cancellationToken)
            .ConfigureAwait(false);
        var azure = new SimulatedAzure(
            clock,
            scenario.Pools,
            ScenarioFaults.None,
            seed);
        var avd = new SimulatedAvdGateway(
            clock,
            azure,
            ScenarioFaults.None,
            seed);
        var probe = new SimulatedProbeGateway(
            clock,
            azure,
            ScenarioFaults.None,
            seed,
            TimeSpan.FromMilliseconds(250));
        var identity = new SimulatedIdentityGateway(
            clock,
            azure,
            ScenarioFaults.None,
            seed);
        var sink = new SimulatedEventSink();
        var crashes = new FuzzCrashInjector(
            seed,
            trace,
            generated.Faults.CrashBudget);
        var faults = new FuzzFaultController(
            seed,
            generated.Faults,
            clock,
            trace);
        var ports = new PortSet(
            new FuzzClock(clock, crashes),
            new FuzzSeatStore(store, crashes, faults),
            new FuzzComputeGateway(
                azure,
                crashes,
                faults,
                scenario.Pools),
            new FuzzCapacityProvider(
                azure,
                crashes,
                faults,
                scenario.Pools),
            new FuzzAvdGateway(avd, crashes, faults),
            new FuzzProbeGateway(probe, crashes, faults),
            new FuzzIdentityGateway(
                identity,
                crashes,
                faults),
            new FuzzEventSink(sink, crashes));
        var runner = NewRunner(
            ports,
            PrimeGovernor(scenario.Pools, startedAt),
            scenario.ReconcileParameters.TickBudget);
        var tracker = new InvariantTracker(
            plan,
            violations,
            trace);
        var random = new DeterministicRandom(
            seed,
            "fuzz-clock-jumps");
        var human = new HumanNotificationTracker();
        var tick = 0;
        var unexpectedException = false;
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
                        plan.Cost.TotalUsd),
                    new(
                        "accept-shortage",
                        "Accept fewer ready places",
                        0m),
                ]);

        for (var index = 0;
            index < generated.MainTicks;
            index++)
        {
            tick++;
            faults.Tick = tick;
            crashes.Tick = tick;
            var outages = faults.ActiveRegionOutages();
            var duplicate = index % 11 == 0
                && generated.CrashProbability > 0;
            var request = new TickRequest(
                plan.ExamId,
                scenario.ReconcileParameters,
                outages,
                risk,
                startedAt);
            await RunOneOrTwoAsync(
                duplicate,
                request,
                () => runner,
                updated =>
                {
                    runner = updated;
                },
                ports,
                azure,
                store,
                tracker,
                violations,
                trace,
                tick,
                clock,
                scenario,
                human,
                cancellationToken).ConfigureAwait(false);
            if (violations.Any(
                violation =>
                    violation.Invariant
                        == FuzzInvariant.NoUnexpectedException))
            {
                unexpectedException = true;
            }

            if (!unexpectedException)
            {
                var jumpSeconds = (int)(
                    random.NextUInt64() % 301);
                trace.Add(
                    tick,
                    clock.UtcNow,
                    "clock",
                    $"advance {jumpSeconds}s");
                clock.Advance(
                    TimeSpan.FromSeconds(jumpSeconds));
            }
        }

        faults.EnterQuietPeriod();
        crashes.Enabled = false;
        if (!unexpectedException)
        {
            for (var index = 0;
                index < generated.QuietTicks;
                index++)
            {
                tick++;
                faults.Tick = tick;
                crashes.Tick = tick;
                var request = new TickRequest(
                    plan.ExamId,
                    scenario.ReconcileParameters,
                    risk: risk,
                    rolloutStartedAtUtc: startedAt);
                await RunOneOrTwoAsync(
                    false,
                    request,
                    () => runner,
                    updated =>
                    {
                        runner = updated;
                    },
                    ports,
                    azure,
                    store,
                    tracker,
                    violations,
                    trace,
                    tick,
                    clock,
                    scenario,
                    human,
                    cancellationToken).ConfigureAwait(false);
                var state = await store
                    .LoadExamAsync(
                        plan.ExamId,
                        cancellationToken)
                    .ConfigureAwait(false);
                if (IsQuiescent(
                    state,
                    human.Seats,
                    human.Global,
                    azure))
                {
                    break;
                }

                clock.Advance(TimeSpan.FromMinutes(1));
            }
        }

        CollectHumanEvents(sink, human);
        var finalState = await store
            .LoadExamAsync(
                plan.ExamId,
                cancellationToken)
            .ConfigureAwait(false);
        if (finalState is null)
        {
            violations.Add(new(
                FuzzInvariant.QuiescentCompletion,
                "Exam state disappeared.",
                clock.UtcNow));
        }
        else
        {
            tracker.CheckFinal(
                finalState,
                azure,
                human.Seats,
                human.Global,
                clock.UtcNow);
        }

        if (faults.CreateAfterDefinitiveRejection > 0)
        {
            violations.Add(new(
                FuzzInvariant.DefinitivePoolRejection,
                $"{faults.CreateAfterDefinitiveRejection} create calls "
                + "occurred after a confirmed definitive pool refusal.",
                clock.UtcNow));
        }

        if (azure.NaturalThrottleCount > 0)
        {
            violations.Add(new(
                FuzzInvariant.GovernorPrevents429,
                $"{azure.NaturalThrottleCount} simulator 429s occurred at "
                + "the 100% service limit despite the 80% governor.",
                clock.UtcNow));
        }

        var ready = finalState?.Seats.LongCount(
            seat => seat.State == SeatState.Ready
            && seat.Role == SeatRole.Exam) ?? 0;
        var traceEntries = trace.Snapshot();
        return new FuzzSeedReport(
            seed,
            generated,
            Hash(traceEntries, finalState, azure),
            violations,
            traceEntries,
            ready,
            azure.ActiveVmSnapshots.Count,
            azure.DistinctAttemptCount,
            crashes.CrashCount,
            faults.Injected429Count,
            azure.NaturalThrottleCount,
            false);
    }

    private static async Task RunOneOrTwoAsync(
        bool duplicate,
        TickRequest request,
        Func<TickRunner> runner,
        Action<TickRunner> replace,
        PortSet ports,
        SimulatedAzure azure,
        InMemorySeatStore store,
        InvariantTracker tracker,
        List<FuzzViolation> violations,
        FuzzTraceRecorder trace,
        int tick,
        VirtualClock clock,
        SimulationScenario scenario,
        HumanNotificationTracker human,
        CancellationToken cancellationToken)
    {
        await RunTickSafelyAsync(
            request,
            runner,
            replace,
            ports,
            azure,
            store,
            tracker,
            violations,
            trace,
            tick,
            clock,
            scenario,
            human,
            cancellationToken).ConfigureAwait(false);
        if (duplicate)
        {
            trace.Add(
                tick,
                clock.UtcNow,
                "duplicate",
                "repeat the same tick at the same virtual time");
            await RunTickSafelyAsync(
                request,
                runner,
                replace,
                ports,
                azure,
                store,
                tracker,
                violations,
                trace,
                tick,
                clock,
                scenario,
                human,
                cancellationToken).ConfigureAwait(false);
        }
    }

    private static async Task RunTickSafelyAsync(
        TickRequest request,
        Func<TickRunner> runner,
        Action<TickRunner> replace,
        PortSet ports,
        SimulatedAzure azure,
        InMemorySeatStore store,
        InvariantTracker tracker,
        List<FuzzViolation> violations,
        FuzzTraceRecorder trace,
        int tick,
        VirtualClock clock,
        SimulationScenario scenario,
        HumanNotificationTracker human,
        CancellationToken cancellationToken)
    {
        try
        {
            var result = await runner()
                .RunAsync(request, cancellationToken)
                .ConfigureAwait(false);
            trace.Add(
                tick,
                result.CompletedAtUtc,
                "tick",
                $"actions={result.Decision.Actions.Count}; "
                + $"external={result.ExternalCalls}; "
                + $"elapsed={result.Elapsed.TotalSeconds:F3}s");
            foreach (var action in result.Decision.Actions)
            {
                trace.Add(
                    tick,
                    result.CompletedAtUtc,
                    "action",
                    $"{action.Kind}:seat={action.SeatNumber?.ToString() ?? "*"}:"
                    + $"step={action.LadderStep?.ToString() ?? "-"}:"
                    + action.RuleOrParameter);
                if (action.HumanNotification is not null)
                {
                    if (action.SeatNumber is int seat)
                    {
                        human.Seats.Add(seat);
                    }
                    else
                    {
                        human.Global = true;
                    }
                }
            }
            if (result.Elapsed
                > scenario.ReconcileParameters.TickBudget
                    + TimeSpan.FromSeconds(1))
            {
                violations.Add(new(
                    FuzzInvariant.TickBudget,
                    $"Tick elapsed {result.Elapsed.TotalSeconds:F3}s; "
                    + $"budget "
                    + $"{scenario.ReconcileParameters.TickBudget.TotalSeconds:F3}s "
                    + "+1s.",
                    result.StartedAtUtc));
            }

            var state = await store
                .LoadExamAsync(
                    request.ExamId,
                    cancellationToken)
                .ConfigureAwait(false);
            tracker.CheckTick(
                state,
                azure,
                result.CompletedAtUtc);
        }
        catch (SimulatedCrash crash)
        {
            trace.Add(
                tick,
                clock.UtcNow,
                "restart",
                crash.Point);
            replace(NewRunner(
                ports,
                GovernorSnapshot.Empty,
                scenario.ReconcileParameters.TickBudget));
            var state = await store
                .LoadExamAsync(
                    request.ExamId,
                    cancellationToken)
                .ConfigureAwait(false);
            tracker.CheckTick(state, azure, clock.UtcNow);
        }
        catch (Exception exception)
        {
            trace.Add(
                tick,
                clock.UtcNow,
                "unexpected",
                exception.GetType().Name
                + ": "
                + exception.Message);
            violations.Add(new(
                FuzzInvariant.NoUnexpectedException,
                $"{exception.GetType().Name}: {exception.Message}",
                clock.UtcNow));
        }
    }

    private static TickRunner NewRunner(
        PortSet ports,
        GovernorSnapshot governor,
        TimeSpan tickBudget) =>
        new(
            ports.Clock,
            ports.Store,
            ports.Compute,
            ports.Capacity,
            ports.Avd,
            ports.Probe,
            ports.Identity,
            ports.Events,
            new TickRunnerOptions(
                maxConcurrentCalls: 1,
                tickBudgetSeconds:
                    tickBudget.TotalSeconds),
            governor);

    private static GovernorSnapshot PrimeGovernor(
        IReadOnlyList<PoolCapacityAnswer> pools,
        DateTimeOffset now)
    {
        var values = new[]
        {
            (GovernorCallKind.ArmRead, 200d),
            (GovernorCallKind.ArmWrite, 160d),
            (GovernorCallKind.ArmDelete, 160d),
            (GovernorCallKind.NetworkRead, 8_000d),
            (
                GovernorCallKind.NetworkWriteOrDelete,
                800d),
            (GovernorCallKind.ComputePutVm, 1_200d),
            (GovernorCallKind.ComputeUpdateVm, 1_200d),
            (GovernorCallKind.ComputeDeleteVm, 1_200d),
            (GovernorCallKind.ComputeHighCostGet, 720d),
            (
                GovernorCallKind.ComputeOperationRead,
                12_000d),
        };
        var buckets = pools
            .SelectMany(pool => values.Select(value =>
            {
                var call = new GovernorCall(
                    pool.Key.SubscriptionId,
                    pool.Key.Region,
                    value.Item1);
                return new GovernorBucketState(
                    call.Bucket,
                    value.Item2,
                    now);
            }))
            .GroupBy(bucket => bucket.Key)
            .Select(group => group.First())
            .ToArray();
        return new GovernorSnapshot(buckets);
    }

    private static bool IsQuiescent(
        ReconcileExamState? state,
        IReadOnlySet<int> humanSeats,
        bool globalHumanNotification,
        SimulatedAzure azure) =>
        state is not null
        && state.Seats.All(seat =>
            seat.Role == SeatRole.Buffer
                && seat.State == SeatState.Planned
            || seat.State == SeatState.Ready
            || seat.State == SeatState.Released
            || (
                seat.State is SeatState.Failed
                or SeatState.Abandoned
                or SeatState.Releasing)
                && (globalHumanNotification
                    || humanSeats.Contains(
                        seat.SeatNumber)))
        && azure.ActiveVmSnapshots.All(vm =>
        {
            var owner = state.Seats.FirstOrDefault(seat =>
                seat.SeatNumber == vm.SeatNumber);
            return owner is not null
                && owner.State == SeatState.Ready
                && owner.Resources.VmName == vm.VmName;
        });

    private static void CollectHumanEvents(
        SimulatedEventSink sink,
        HumanNotificationTracker human)
    {
        foreach (var @event in sink.Events.Where(item =>
            item.Action == ReconcileActionKind.NotifyHuman))
        {
            if (@event.SeatNumber is int seat)
            {
                human.Seats.Add(seat);
            }
            else
            {
                human.Global = true;
            }
        }
    }

    private static string Hash(
        IReadOnlyList<FuzzTraceEntry> trace,
        ReconcileExamState? state,
        SimulatedAzure azure)
    {
        var builder = new StringBuilder();
        foreach (var entry in trace)
        {
            builder.Append(entry.Tick)
                .Append('|')
                .Append(entry.AtUtc.UtcTicks)
                .Append('|')
                .Append(entry.Category)
                .Append('|')
                .Append(entry.Detail)
                .Append('\n');
        }

        foreach (var seat in state?.Seats
            ?? Array.Empty<Seat>())
        {
            builder.Append("seat|")
                .Append(seat.SeatNumber)
                .Append('|')
                .Append(seat.State)
                .Append('|')
                .Append(seat.HighestAttemptIssued)
                .Append('|')
                .Append(seat.Resources.VmName)
                .Append('\n');
        }

        foreach (var vm in azure.ActiveVmSnapshots)
        {
            builder.Append("vm|")
                .Append(vm.SeatNumber)
                .Append('|')
                .Append(vm.Attempt)
                .Append('|')
                .Append(vm.VmName)
                .Append('\n');
        }

        return Convert.ToHexString(
            SHA256.HashData(
                Encoding.UTF8.GetBytes(
                    builder.ToString())));
    }

    private sealed record PortSet(
        Rise.Core.Ports.IClock Clock,
        ISeatStore Store,
        IComputeGateway Compute,
        ICapacityProvider Capacity,
        IAvdGateway Avd,
        IProbeGateway Probe,
        IIdentityGateway Identity,
        IEventSink Events);

    private sealed class HumanNotificationTracker
    {
        public HashSet<int> Seats { get; } = [];

        public bool Global { get; set; }
    }
}
