using System.Globalization;
using System.Text.RegularExpressions;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.EngineHost;

/// <summary>The adapters that a run works with.</summary>
public sealed record EnginePorts(
    Rise.Core.Ports.IClock Clock,
    InMemorySeatStore Store,
    IComputeGateway Compute,
    ICapacityProvider Capacity,
    IAvdGateway Avd,
    IProbeGateway Probe,
    IIdentityGateway Identity,
    IEventSink Events,
    HostStepPorts HostSteps,
    Action<PoolKey, string?, string?>? OnVmFailure = null);

/// <summary>What one run reached. Holds no Azure IDs.</summary>
public sealed record EngineHostReport(
    string Outcome,
    int ExitCode,
    long RequiredPlaces,
    long ReadyPlaces,
    long RequiredVms,
    long ReadyVms,
    double? SecondsToReady,
    int Ticks,
    long ExternalCalls,
    IReadOnlyDictionary<string, int> Seats,
    IReadOnlyDictionary<string, int> FailedAttempts,
    IReadOnlyList<string> Notifications,
    IReadOnlyList<string> PlanRisks,
    IReadOnlyDictionary<string, int> Problems);

/// <summary>Plans one exam and runs the engine until the places are ready or the deadline passes.</summary>
public static partial class EngineHostRun
{
    public const int Ready = 0;

    public const int Unexpected = 1;

    public const int NotReady = 2;

    public const int ConfigurationError = 3;

    public const int Cancelled = 130;

    private const int MaximumProblemKinds = 50;

    public static async Task<EngineHostReport> RunAsync(
        EngineHostSetup setup,
        EnginePorts ports,
        Func<TimeSpan, CancellationToken, Task> delay,
        Action<string> log,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(setup);
        ArgumentNullException.ThrowIfNull(ports);
        ArgumentNullException.ThrowIfNull(delay);
        ArgumentNullException.ThrowIfNull(log);
        var run = new Run(setup, ports, delay, log);
        try
        {
            return await run.ExecuteAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            return await run.CancelledReportAsync().ConfigureAwait(false);
        }
    }

    /// <summary>Removes GUIDs (subscription, tenant) and limits the length.</summary>
    public static string Redact(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        var clean = Guids().Replace(text.ReplaceLineEndings(" "), "(id)");
        return clean.Length <= 300 ? clean : clean[..300] + "...";
    }

    [GeneratedRegex(
        "[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Guids();

    private sealed class Run(
        EngineHostSetup setup,
        EnginePorts ports,
        Func<TimeSpan, CancellationToken, Task> delay,
        Action<string> log)
    {
        private readonly SortedDictionary<string, int> problems = new(StringComparer.Ordinal);
        private readonly SortedSet<string> notifications = new(StringComparer.Ordinal);
        private readonly List<string> planRisks = [];
        private ExaminationPlan? plan;
        private ReconcileExamState? state;
        private DateTimeOffset startedAt;
        private DateTimeOffset? readyAt;
        private int ticks;
        private long externalCalls;
        private string? lastStatus;

        private EngineHostConfig Config => setup.Config;

        private TimeSpan Interval => TimeSpan.FromSeconds(Config.Loop.IntervalSeconds);

        private long RequiredPlaces => plan?.Specification.RequiredPlaces ?? setup.Input.RequiredVms;

        private long PlacesPerHost => plan?.Specification.PlacesPerHost ?? 1;

        private long ReadyVms => state?.Seats.LongCount(seat => seat.State == SeatState.Ready) ?? 0;

        // Ready reserve hosts are not extra places.
        private long ReadyPlaces => Math.Min(ReadyVms * PlacesPerHost, RequiredPlaces);

        public async Task<EngineHostReport> ExecuteAsync(CancellationToken cancellationToken)
        {
            startedAt = await NowAsync(cancellationToken).ConfigureAwait(false);
            if (setup.Pools.Count == 0)
            {
                planRisks.AddRange(setup.Exclusions
                    .Select(exclusion => $"No usable pool: {exclusion.Reason}")
                    .Distinct(StringComparer.Ordinal)
                    .Order(StringComparer.Ordinal));
                return Report("NotFeasible", NotReady);
            }

            var answers = await CapacityAsync(cancellationToken).ConfigureAwait(false);
            if (answers is null)
            {
                return Report("Aborted", Unexpected);
            }

            var planningTime = await NowAsync(cancellationToken).ConfigureAwait(false);
            plan = EngineHostComposer.CreatePlan(setup, answers, planningTime);
            CollectPlanRisks(plan);
            if (plan.UnassignedPlaces != 0 || plan.LimitViolations.Count != 0)
            {
                return Report("NotFeasible", NotReady);
            }

            log($"Plan: {plan.RequiredVms} VMs for {plan.Specification.RequiredPlaces} places in "
                + string.Join(", ", plan.Pools.Select(pool => $"{pool.Pool.Key.VmSize}/{pool.Pool.Key.Region}").Distinct()));
            if (!Released(plan))
            {
                return Report("NotFeasible", NotReady);
            }

            if (plan.Batches.Min(batch => batch.ReleaseAtUtc) is { } release && release > planningTime)
            {
                log(string.Create(
                    CultureInfo.InvariantCulture,
                    $"Plan: the VMs are requested at the planned start, in {(release - planningTime).TotalMinutes:F0} minutes."));
            }

            state = ReconcileExamState.FromPlan(plan);
            await ports.Store.SeedAsync(state, cancellationToken).ConfigureAwait(false);
            return await TickUntilDoneAsync(plan, cancellationToken).ConfigureAwait(false);
        }

        private bool Released(ExaminationPlan current)
        {
            var late = current.Start.IsLate || current.Start.RiskCode is not null;
            var chance = current.Buffer.MeetsTarget
                ? null
                : string.Create(
                    CultureInfo.InvariantCulture,
                    $"success probability {current.Buffer.SuccessProbability:0.######} is below the target {current.Buffer.TargetProbability:0.######}");
            var time = string.Create(
                CultureInfo.InvariantCulture,
                $"a VM needs about {Config.LeadTimeMinutes} minutes and the deadline is {Config.DeadlineMinutes} minutes away");
            var refusal = late && !Config.StartWhenLate
                ? $"{time} (startWhenLate is off)."
                : chance is not null && current.Parameters.BelowTargetAction == BelowTargetAction.Block
                    ? $"{chance} (belowTargetAction is block)."
                    : null;
            if (refusal is not null)
            {
                planRisks.Add($"NotStarted: {refusal}");
                log($"Plan: not executed: {refusal}");
                return false;
            }

            if (late)
            {
                // The planner calls a late plan "not released"; this says why it runs anyway.
                planRisks.Add($"StartedLate: {time} (startWhenLate is on).");
                log($"Plan: started late: {time}.");
            }

            if (chance is not null)
            {
                log($"Plan: released with a warning: {chance}.");
            }

            return true;
        }

        public async Task<EngineHostReport> CancelledReportAsync()
        {
            if (plan is not null)
            {
                state = await ports.Store.LoadExamAsync(plan.ExamId, CancellationToken.None).ConfigureAwait(false)
                    ?? state;
            }

            return Report("Cancelled", Cancelled);
        }

        private async Task<EngineHostReport> TickUntilDoneAsync(
            ExaminationPlan current,
            CancellationToken cancellationToken)
        {
            var compute = new EngineHostComputeGateway(
                ports.Compute,
                Config.MaxVms,
                setup.Scopes.Select(scope => scope.SubscriptionId),
                (pool, code, message) =>
                {
                    Problem($"VM {pool.VmSize} {pool.Region}: {code}: {message}");
                    ports.OnVmFailure?.Invoke(pool, code, message);
                });
            var runner = new TickRunner(
                ports.Clock,
                ports.Store,
                compute,
                ports.Capacity,
                new EngineHostAvdLog(ports.Avd, startedAt, log),
                ports.Probe,
                ports.Identity,
                ports.Events,
                new TickRunnerOptions(Config.Loop.MaxConcurrentCalls, 25),
                PrimeGovernor(setup.Pools, await NowAsync(cancellationToken).ConfigureAwait(false)),
                ports.HostSteps);
            var parameters = EngineHostComposer.ReconcileParameters(Config);
            var errors = 0;
            while (true)
            {
                try
                {
                    var tick = await runner.RunAsync(
                        new TickRequest(
                            current.ExamId,
                            parameters,
                            rolloutStartedAtUtc: startedAt,
                            examObjects: setup.ExamObjectsRequest),
                        cancellationToken).ConfigureAwait(false);
                    errors = 0;
                    Record(tick);
                }
                catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
                {
                    Problem($"Tick: {exception.GetType().Name}: {exception.Message}");
                    log($"Tick failed: {Redact(exception.Message)}");
                    errors++;
                }

                state = await ports.Store.LoadExamAsync(current.ExamId, cancellationToken).ConfigureAwait(false)
                    ?? state;
                var now = await NowAsync(cancellationToken).ConfigureAwait(false);
                LogStatus(now);
                var enough = ReadyPlaces >= RequiredPlaces;
                if (enough)
                {
                    readyAt ??= now;
                }

                if (errors >= Config.Loop.MaxConsecutiveTickErrors)
                {
                    return Report("Aborted", Unexpected);
                }

                if (enough && Settled())
                {
                    return Report("Ready", Ready);
                }

                if (now >= current.Specification.DeadlineUtc)
                {
                    return enough ? Report("Ready", Ready) : Report("NotReady", NotReady);
                }

                await delay(Interval, cancellationToken).ConfigureAwait(false);
            }
        }

        // Failed, abandoned and releasing hosts still have work: an abandoned host gets its
        // cleanup in a later tick, and stopping before that leaves its VM behind.
        private bool Settled() =>
            state is not null
            && state.Seats.All(seat => seat.CleanupIntents.Count == 0
                && seat.State is not (SeatState.Failed or SeatState.Abandoned or SeatState.Releasing))
            && (!Config.WaitForReserves
                || state.Seats.All(seat => seat.State is SeatState.Ready
                    or SeatState.Released
                    or SeatState.Cancelled));

        private async Task<IReadOnlyList<PoolCapacityAnswer>?> CapacityAsync(CancellationToken cancellationToken)
        {
            for (var attempt = 1; attempt <= Config.Loop.MaxConsecutiveTickErrors; attempt++)
            {
                var wait = Interval;
                try
                {
                    var now = await NowAsync(cancellationToken).ConfigureAwait(false);
                    var answer = await ports.Capacity
                        .GetAsync(new CapacityRequest(Config.ExamId, setup.Pools, now), cancellationToken)
                        .ConfigureAwait(false);
                    if (answer is { Succeeded: true, Value: not null })
                    {
                        return answer.Value;
                    }

                    Problem($"Capacity: {answer.AzureErrorCode}: {answer.AzureErrorMessage}");
                    wait = answer.RetryAfter ?? wait;
                }
                catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
                {
                    Problem($"Capacity: {exception.GetType().Name}: {exception.Message}");
                }

                log($"Capacity could not be read (attempt {attempt}).");
                await delay(wait, cancellationToken).ConfigureAwait(false);
            }

            return null;
        }

        private void CollectPlanRisks(ExaminationPlan current)
        {
            planRisks.AddRange(current.Uncovered.Select(risk => Redact($"{risk.Code}: {risk.Explanation}")));
            planRisks.AddRange(current.LimitViolations.Select(
                limit => $"Limit {limit.Code}: {limit.Actual} over {limit.Maximum}"));
            if (current.UnassignedPlaces == 0)
            {
                return;
            }

            planRisks.Add($"{current.UnassignedPlaces} places cannot be placed.");
            planRisks.AddRange(current.PoolDispositions
                .Where(disposition => !disposition.Eligible)
                .Select(disposition =>
                    $"{disposition.Pool.Key.VmSize} {disposition.Pool.Key.Region} zone {disposition.Pool.Key.Zone}: "
                    + string.Join(", ", disposition.ReasonCodes))
                .Distinct(StringComparer.Ordinal));
        }

        private void Record(TickResult tick)
        {
            ticks++;
            externalCalls += tick.ExternalCalls;
            foreach (var action in tick.Decision.Actions)
            {
                if (action.HumanNotification is { } notification)
                {
                    var text = $"{notification.ReasonCode}: "
                        + string.Join(", ", notification.Options.Select(option => option.Code));
                    if (notifications.Add(text))
                    {
                        log($"A person is needed: {text}");
                    }
                }
            }

            foreach (var execution in tick.Executions.Where(execution => !execution.Succeeded))
            {
                // "engine" marks RISE's own sentence (no text of Azure): the proof may show it publicly.
                Problem($"{execution.Action.Kind}: engine: {execution.Detail}");
            }
        }

        private void Problem(string text)
        {
            var key = Redact(text);
            lock (problems)
            {
                if (!problems.ContainsKey(key) && problems.Count >= MaximumProblemKinds)
                {
                    key = "Other problems";
                }

                problems[key] = problems.GetValueOrDefault(key) + 1;
            }
        }

        private void LogStatus(DateTimeOffset now)
        {
            var status = string.Join(" ", SeatCounts().Select(pair => $"{pair.Key}={pair.Value}"));
            if (status == lastStatus)
            {
                return;
            }

            lastStatus = status;
            log(string.Create(
                CultureInfo.InvariantCulture,
                $"t={(now - startedAt).TotalSeconds:F0}s ready {ReadyPlaces}/{RequiredPlaces} {status}"));
        }

        private SortedDictionary<string, int> SeatCounts()
        {
            var counts = new SortedDictionary<string, int>(StringComparer.Ordinal);
            foreach (var seat in state?.Seats ?? [])
            {
                var key = $"{seat.Role}/{seat.State}";
                counts[key] = counts.GetValueOrDefault(key) + 1;
            }

            return counts;
        }

        private SortedDictionary<string, int> FailedAttempts()
        {
            var reasons = (state?.Seats ?? []).SelectMany(seat => seat.AttemptHistory.Count > 0
                ? seat.AttemptHistory.Select(attempt => attempt.Reason)
                : [seat.FailureReason]);
            var counts = new SortedDictionary<string, int>(StringComparer.Ordinal);
            foreach (var reason in reasons)
            {
                if (reason is { } failure && failure != FailureReason.Cancelled)
                {
                    counts[failure.ToString()] = counts.GetValueOrDefault(failure.ToString()) + 1;
                }
            }

            return counts;
        }

        private async Task<DateTimeOffset> NowAsync(CancellationToken cancellationToken) =>
            await ports.Clock.GetUtcNowAsync(cancellationToken).ConfigureAwait(false);

        private EngineHostReport Report(string outcome, int exitCode)
        {
            var pendingCleanup = state?.Seats.Sum(seat => seat.CleanupIntents.Count) ?? 0;
            if (pendingCleanup > 0)
            {
                Problem($"Cleanup still pending: {pendingCleanup}");
            }

            return new EngineHostReport(
                outcome,
                exitCode,
                RequiredPlaces,
                ReadyPlaces,
                plan?.RequiredVms ?? setup.Input.RequiredVms,
                ReadyVms,
                readyAt is { } at ? (at - startedAt).TotalSeconds : null,
                ticks,
                externalCalls,
                SeatCounts(),
                FailedAttempts(),
                [.. notifications],
                planRisks,
                problems);
        }

        private static GovernorSnapshot PrimeGovernor(IReadOnlyList<PoolKey> pools, DateTimeOffset nowUtc)
        {
            var buckets = new Dictionary<string, GovernorBucketState>(StringComparer.Ordinal);
            foreach (var (subscription, region) in pools.Select(pool => (pool.SubscriptionId, pool.Region)).Distinct())
            {
                foreach (var kind in Enum.GetValues<GovernorCallKind>())
                {
                    var call = new GovernorCall(subscription, region, kind);
                    buckets[call.Bucket.StableId] = new GovernorBucketState(call.Bucket, 1_000_000, nowUtc);
                }
            }

            return new GovernorSnapshot(buckets.Values);
        }
    }
}
