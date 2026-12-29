using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Simulation;

// The hosts of one exam as the engine sees them through the lifecycle, guest and AVD ports.
// Timings follow engine design §2 (runs 18-20); one seed gives one outcome.
public sealed class SimulatedGuestWorld
    : IVmLifecycleGateway, IGuestGateway, IAvdGateway, IAvdCommandGateway, IAvdExamObjectsGateway
{
    private const double ExtensionSeconds = 120;
    private const double FirstStartSeconds = 420;
    private const double FirstStartTailProbability = 0.005;
    private const double RestartSeconds = 20;
    private const double HungRestartSeconds = 613;
    private const double SlowCanaryProbability = 0.1;
    private const double HealthSeconds = 152;
    // Assumed, not measured.
    private const double ProbeSeconds = 30;
    private const string SessionHostPrefix = "sim-session-host/";

    private readonly object sync = new();
    private readonly VirtualClock clock;
    private readonly SimulatedAzure compute;
    private readonly string tenantId;
    private readonly GuestFaultProfile faults;
    private readonly long seed;
    private readonly DateTimeOffset startedAtUtc;
    private readonly Dictionary<string, Host> hosts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> restarts = new(StringComparer.Ordinal);
    private AvdRegistrationToken? token;
    private int tokenNumber;

    public SimulatedGuestWorld(
        VirtualClock clock,
        SimulatedAzure compute,
        string tenantId,
        GuestFaultProfile? faults = null,
        long seed = 0)
    {
        this.clock = clock ?? throw new ArgumentNullException(nameof(clock));
        this.compute = compute ?? throw new ArgumentNullException(nameof(compute));
        ArgumentException.ThrowIfNullOrWhiteSpace(tenantId);
        this.tenantId = tenantId;
        this.faults = faults ?? new GuestFaultProfile();
        this.faults.Validate();
        this.seed = seed;
        startedAtUtc = clock.UtcNow;
    }

    public Task<PortCallResult<LoginExtensionObservation>> AddLoginExtensionAsync(
        LoginExtensionRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var host = HostFor(request.Seat);
            if (VmReady(host) is not null)
            {
                host.ExtensionDoneAtUtc ??=
                    clock.UtcNow + Duration(host, "extension", ExtensionSeconds, 0.15);
            }

            return Respond(Lost(host, "extension"), Extension(host));
        }
    }

    public Task<PortCallResult<LoginExtensionObservation>> ReadLoginExtensionAsync(
        LoginExtensionRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            return Respond(false, Extension(HostFor(request.Seat)));
        }
    }

    public Task<PortCallResult<RestartVmResult>> RestartAsync(
        RestartVmRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var host = HostFor(request.Seat);
            _ = BootTime(host);
            var number = ++host.Restarts;
            var hangs = Chance(host, $"restart-hang-{number}", faults.RestartHangProbability);
            var done = clock.UtcNow + (hangs
                ? TimeSpan.FromSeconds(HungRestartSeconds)
                : Duration(host, $"restart-{number}", RestartSeconds, 0.15));
            host.PendingBootAtUtc = done;
            var operation = $"restart/{host.VmName}/{number}";
            restarts[operation] = done;
            return Respond(
                Lost(host, $"restart-{number}"),
                new RestartVmResult(new OperationReference(operation)));
        }
    }

    public Task<PortCallResult<VmOperationObservation>> ObserveRestartAsync(
        OperationReference operation,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(operation);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var now = clock.UtcNow;
            var state = restarts.TryGetValue(operation.Value, out var done) && done <= now
                ? VmOperationState.Succeeded
                : VmOperationState.InProgress;
            return Respond(false, new VmOperationObservation(state, now));
        }
    }

    public Task<PortCallResult<GuestStartOutcome>> StartAsync(
        GuestStartRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var key = request.Key;
        lock (sync)
        {
            var host = HostFor(key.Seat);
            if (VmReady(host) is not { } vmReady)
            {
                return Task.FromResult(new PortCallResult<GuestStartOutcome>(
                    false,
                    azureErrorCode: "OperationNotAllowed",
                    httpStatus: 409));
            }

            var command = (key.Step, key.BootGeneration, key.Call);
            var lost = Lost(host, $"start-{key.Step}-{key.BootGeneration}-{key.Call}");
            if (host.Commands.ContainsKey(command))
            {
                return Respond(lost, GuestStartOutcome.AlreadyExists);
            }

            var boot = BootTime(host)!.Value;
            host.Commands[command] = key.Step switch
            {
                GuestStep.FirstStart => FirstStart(host, vmReady, boot),
                GuestStep.Enforcement => Enforcement(host, key, boot),
                GuestStep.Register => Register(host, request, boot),
                GuestStep.Probe => Probe(host, key, boot),
                _ => throw new ArgumentOutOfRangeException(nameof(request)),
            };
            return Respond(lost, GuestStartOutcome.Submitted);
        }
    }

    public Task<PortCallResult<GuestObservation>> ReadAsync(
        GuestStepRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var now = clock.UtcNow;
            var host = HostFor(request.Seat);
            var observation =
                !host.Commands.TryGetValue(
                    (request.Step, request.BootGeneration, request.Call),
                    out var run)
                    ? new GuestObservation(GuestReadState.NotFound, now)
                    : run.DoneAtUtc <= now
                        ? new GuestObservation(GuestReadState.Reported, now, run.Report)
                        : new GuestObservation(GuestReadState.Running, now);
            return Respond(false, observation);
        }
    }

    public Task<PortCallResult<bool>> RemoveAsync(
        GuestStepRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            HostFor(request.Seat).Commands.Remove(
                (request.Step, request.BootGeneration, request.Call));
            return Respond(false, true);
        }
    }

    public Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        AvdObservationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var now = clock.UtcNow;
            if (faults.ObservationOutageAfter is { } after
                && now >= startedAtUtc + after
                && now < startedAtUtc + after + faults.ObservationOutageDuration)
            {
                return Task.FromResult(new PortCallResult<IReadOnlyList<AvdObservation>>(
                    false,
                    httpStatus: 503));
            }

            var observations = request.Seats
                .Select(seat => hosts.GetValueOrDefault(seat.Resources.VmName))
                .OfType<Host>()
                .Where(host => !host.Removed && host.RegisteredAtUtc <= now)
                .Select(host => Observe(host, now))
                .OrderBy(observation => observation.VmName, StringComparer.Ordinal)
                .ToArray();
            return Respond<IReadOnlyList<AvdObservation>>(false, observations);
        }
    }

    public Task<PortCallResult<AvdDrainState>> SetDrainAsync(
        AvdDrainRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (HostBySessionHost(request.SessionHostObjectId) is not { } host)
            {
                return Task.FromResult(new PortCallResult<AvdDrainState>(
                    false,
                    azureErrorCode: "SessionHostNotFound",
                    httpStatus: 404));
            }

            host.DrainModeEnabled = request.DrainModeEnabled;
            return Respond(
                Lost(host, $"drain-{request.DrainModeEnabled}"),
                new AvdDrainState(
                    request.SessionHostObjectId,
                    host.DrainModeEnabled,
                    clock.UtcNow));
        }
    }

    public Task<PortCallResult<bool>> RemoveSessionHostAsync(
        AvdSessionHostRemovalRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (HostBySessionHost(request.SessionHostObjectId) is { } host)
            {
                host.Removed = true;
            }

            return Respond(false, true);
        }
    }

    public Task<PortCallResult<AvdRegistrationToken>> IssueRegistrationTokenAsync(
        AvdRegistrationTokenRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var validity = request.Validity < TimeSpan.FromHours(1)
                ? TimeSpan.FromHours(1)
                : request.Validity;
            token = new AvdRegistrationToken(
                $"sim-token-{++tokenNumber}",
                clock.UtcNow + validity);
            return Respond(false, token);
        }
    }

    public Task<PortCallResult<bool>> RevokeRegistrationTokenAsync(
        string examId,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            token = null;
            return Respond(false, true);
        }
    }

    public Task<PortCallResult<bool>> EnsureAsync(
        AvdExamObjectsRequest request,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Respond(false, true);
    }

    public Task<PortCallResult<bool>> DeleteAsync(
        AvdExamObjectsRemovalRequest request,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Respond(false, true);
    }

    private GuestRun FirstStart(Host host, DateTimeOffset vmReady, DateTimeOffset boot)
    {
        if (host.Attempt == 1 && host.SeatNumber <= faults.HangingFirstStarts)
        {
            return GuestRun.Never;
        }

        var earliest = clock.UtcNow.AddSeconds(5);
        if (faults.ImageFailureReason is { } reason)
        {
            return new(
                Later(vmReady.AddSeconds(60), earliest),
                Report(
                    GuestStep.FirstStart,
                    GuestStepStatus.Failed,
                    reason,
                    boot,
                    new FirstStartFacts("failed", false, string.Empty, string.Empty, false)));
        }

        var duration = Chance(host, "first-start-tail", FirstStartTailProbability)
            ? TimeSpan.FromSeconds(Uniform(host, "tail", FirstStartSeconds, 1_800))
            : Duration(host, "first-start", FirstStartSeconds, 0.012);
        return new(
            Later(vmReady + duration, earliest),
            Report(
                GuestStep.FirstStart,
                GuestStepStatus.Ok,
                string.Empty,
                boot,
                new FirstStartFacts("success", true, tenantId, $"sim-device-{host.VmName}", true)));
    }

    private GuestRun Enforcement(Host host, GuestStepRequest key, DateTimeOffset boot)
    {
        if (host.Attempt == 1 && host.SeatNumber <= faults.StuckRunCommands)
        {
            return GuestRun.Never;
        }

        var slow = Chance(host, $"canary-slow-{key.BootGeneration}", SlowCanaryProbability);
        var canary = Uniform(host, $"canary-{key.BootGeneration}", slow ? 344 : 56, slow ? 412 : 64)
            * Factor(host);
        return new(
            Later(boot.AddSeconds(canary), clock.UtcNow.AddSeconds(5)),
            Report(
                GuestStep.Enforcement,
                GuestStepStatus.Ok,
                string.Empty,
                boot,
                new EnforcementFacts("proven", (int)canary, null)));
    }

    private GuestRun Register(Host host, GuestStartRequest request, DateTimeOffset boot)
    {
        var now = clock.UtcNow;
        var validToken = token is not null
            && request.RegistrationToken?.Value == token.Value
            && token.ExpiresAtUtc > now;

        // The image script gives up after five minutes without a confirmed registration.
        if (!validToken
            || Chance(host, "registration-refused", faults.RegistrationRefusedProbability))
        {
            return new(
                now.AddSeconds(300),
                Report(
                    GuestStep.Register,
                    GuestStepStatus.Failed,
                    "registration-not-confirmed",
                    boot,
                    new RegisterFacts(false)));
        }

        var seconds = Chance(host, "late-registration", faults.LateRegistrationProbability)
            ? Uniform(host, "late", 660, 900)
            : Uniform(host, "register", 38, 51) * Factor(host);
        var done = now.AddSeconds(seconds);
        host.RegisteredAtUtc = done;
        return new(
            done,
            Report(
                GuestStep.Register,
                GuestStepStatus.Ok,
                string.Empty,
                boot,
                new RegisterFacts(true)));
    }

    private GuestRun Probe(Host host, GuestStepRequest key, DateTimeOffset boot) =>
        new(
            clock.UtcNow + Duration(host, $"probe-{key.BootGeneration}-{key.Call}", ProbeSeconds, 0.15),
            Report(
                GuestStep.Probe,
                GuestStepStatus.Ok,
                string.Empty,
                boot,
                new ProbeFacts(true, "1.0.0", "26100", "exam", [])));

    private AvdObservation Observe(Host host, DateTimeOffset now)
    {
        var alive = compute.HasOperationalVm(host.VmName)
            && !Chance(host, "no-heartbeat", faults.MissingHeartbeatProbability);
        var healthy = alive
            && now >= host.RegisteredAtUtc!.Value.AddSeconds(HealthSeconds * Factor(host));
        return new(
            host.VmName,
            healthy,
            true,
            now,
            SessionHostPrefix + host.VmName,
            host.DrainModeEnabled,
            alive ? now : null,
            healthy);
    }

    private LoginExtensionObservation Extension(Host host)
    {
        var now = clock.UtcNow;
        var state = host.ExtensionDoneAtUtc is not { } done
            ? LoginExtensionState.NotFound
            : now < done
                ? LoginExtensionState.InProgress
                : Chance(host, "extension-failed", faults.ExtensionFailureProbability)
                    ? LoginExtensionState.Failed
                    : LoginExtensionState.Succeeded;
        return new(
            state,
            now,
            state == LoginExtensionState.Failed ? "simulated extension failure" : null);
    }

    private DateTimeOffset? VmReady(Host host) => compute.OperationalSinceUtc(host.VmName);

    private DateTimeOffset? BootTime(Host host)
    {
        if (host.PendingBootAtUtc is { } pending && pending <= clock.UtcNow)
        {
            host.BootAtUtc = pending;
            host.PendingBootAtUtc = null;
        }

        // Windows is up shortly before Azure reports the VM as running.
        host.BootAtUtc ??= VmReady(host)?.AddSeconds(-30);
        return host.BootAtUtc;
    }

    private Host HostFor(Seat seat)
    {
        var name = seat.Resources.VmName;
        if (!hosts.TryGetValue(name, out var host))
        {
            host = new Host(name, seat.SeatNumber, seat.Attempt);
            hosts[name] = host;
        }

        return host;
    }

    private Host? HostBySessionHost(string objectId) =>
        objectId.StartsWith(SessionHostPrefix, StringComparison.Ordinal)
            ? hosts.GetValueOrDefault(objectId[SessionHostPrefix.Length..])
            : null;

    private double Factor(Host host) =>
        Chance(host, "slow", faults.SlowHostProbability) ? faults.SlowHostFactor : 1;

    private TimeSpan Duration(Host host, string what, double medianSeconds, double sigma) =>
        Draw(host, what).LogNormalDelay(medianSeconds * Factor(host), sigma);

    private double Uniform(Host host, string what, double from, double to) =>
        from + (Draw(host, what).NextDouble() * (to - from));

    private bool Chance(Host host, string what, double probability) =>
        probability > 0 && Draw(host, what).NextDouble() < probability;

    private bool Lost(Host host, string request) =>
        Chance(host, $"lost-{request}", faults.LostResponseProbability);

    private DeterministicRandom Draw(Host host, string what) =>
        new(seed, $"guest:{host.VmName}:{what}");

    private static DateTimeOffset Later(DateTimeOffset first, DateTimeOffset second) =>
        first > second ? first : second;

    private static GuestReport Report(
        GuestStep step,
        GuestStepStatus status,
        string reason,
        DateTimeOffset boot,
        GuestFacts facts) =>
        new(step, status, status == GuestStepStatus.Ok ? 0 : 1, reason, boot, facts);

    // A lost response: Azure did the work and the caller gets no status.
    private static Task<PortCallResult<T>> Respond<T>(bool lost, T value) =>
        Task.FromResult(lost
            ? new PortCallResult<T>(false)
            : new PortCallResult<T>(true, value, httpStatus: 200));

    private sealed class Host(string vmName, int seatNumber, int attempt)
    {
        public string VmName { get; } = vmName;

        public int SeatNumber { get; } = seatNumber;

        public int Attempt { get; } = attempt;

        public Dictionary<(GuestStep Step, int BootGeneration, int Call), GuestRun> Commands { get; } = [];

        public DateTimeOffset? ExtensionDoneAtUtc { get; set; }

        public DateTimeOffset? BootAtUtc { get; set; }

        public DateTimeOffset? PendingBootAtUtc { get; set; }

        public DateTimeOffset? RegisteredAtUtc { get; set; }

        public int Restarts { get; set; }

        public bool DrainModeEnabled { get; set; }

        public bool Removed { get; set; }
    }

    private sealed record GuestRun(DateTimeOffset? DoneAtUtc, GuestReport? Report)
    {
        public static GuestRun Never { get; } = new(null, null);
    }
}
