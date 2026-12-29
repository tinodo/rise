using Rise.Core.Ports;

namespace Rise.Core;

// The guest evidence names the call whose Run Command was read.
public sealed record GuestEvidence(int Call, GuestObservation Observation);

// What was read for the current host step. Unreadable means that the read itself failed, which says
// nothing about the host.
public sealed record HostEvidence(
    LoginExtensionObservation? LoginExtension = null,
    VmOperationObservation? Restart = null,
    GuestEvidence? Guest = null,
    AvdObservation? Avd = null,
    bool Unreadable = false)
{
    public static HostEvidence None { get; } = new();
}

public sealed record HostCallRequest(HostCallKind Kind, int Number);

// Store the seat first, then send the call or handle the failure.
public sealed record HostDecision(
    Seat Seat,
    HostCallRequest? Call = null,
    FailureClassification? Failure = null);

public sealed record HostStepSettings
{
    public HostStepSettings(
        string expectedTenantId,
        TimeSpan? loginExtensionTimeout = null,
        TimeSpan? firstStartTimeout = null,
        TimeSpan? restartTimeout = null,
        TimeSpan? enforcementTimeout = null,
        TimeSpan? registerTimeout = null,
        TimeSpan? sessionHostTimeout = null,
        TimeSpan? probeTimeout = null,
        TimeSpan? hostBudget = null,
        TimeSpan? pollInterval = null,
        TimeSpan? registrationSettle = null,
        TimeSpan? evidenceMaximumAge = null,
        TimeSpan? uncertainRestartWait = null,
        TimeSpan? pendingRetryDelay = null,
        int maximumCalls = 3,
        bool acceptNonFatalFailures = true,
        TimeSpan? fullHealthWait = null,
        int provingTranches = 1,
        double provingReadyFraction = 0.5,
        int sessionHostRemovalAttempts = 5)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(expectedTenantId);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maximumCalls);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(sessionHostRemovalAttempts);
        ArgumentOutOfRangeException.ThrowIfNegative(provingTranches);
        if (!(provingReadyFraction > 0 && provingReadyFraction <= 1))
        {
            throw new ArgumentOutOfRangeException(nameof(provingReadyFraction));
        }

        ExpectedTenantId = expectedTenantId.Trim();
        ProvingTranches = provingTranches;
        ProvingReadyFraction = provingReadyFraction;
        LoginExtensionTimeout = Positive(loginExtensionTimeout, TimeSpan.FromMinutes(10), nameof(loginExtensionTimeout));
        FirstStartTimeout = Positive(firstStartTimeout, TimeSpan.FromMinutes(30), nameof(firstStartTimeout));
        // Restarts of 9 and 10 minutes that still finished were measured.
        RestartTimeout = Positive(restartTimeout, TimeSpan.FromMinutes(15), nameof(restartTimeout));
        EnforcementTimeout = Positive(enforcementTimeout, TimeSpan.FromMinutes(15), nameof(enforcementTimeout));
        RegisterTimeout = Positive(registerTimeout, TimeSpan.FromMinutes(10), nameof(registerTimeout));
        SessionHostTimeout = Positive(sessionHostTimeout, TimeSpan.FromMinutes(10), nameof(sessionHostTimeout));
        ProbeTimeout = Positive(probeTimeout, TimeSpan.FromMinutes(10), nameof(probeTimeout));
        HostBudget = Positive(hostBudget, TimeSpan.FromMinutes(60), nameof(hostBudget));
        PollInterval = Positive(pollInterval, TimeSpan.FromSeconds(30), nameof(pollInterval));
        RegistrationSettle = registrationSettle ?? TimeSpan.FromSeconds(150);
        ArgumentOutOfRangeException.ThrowIfLessThan(RegistrationSettle, TimeSpan.Zero, nameof(registrationSettle));
        EvidenceMaximumAge = Positive(evidenceMaximumAge, TimeSpan.FromSeconds(60), nameof(evidenceMaximumAge));
        UncertainRestartWait = Positive(uncertainRestartWait, TimeSpan.FromMinutes(2), nameof(uncertainRestartWait));
        PendingRetryDelay = Positive(pendingRetryDelay, TimeSpan.FromMinutes(2), nameof(pendingRetryDelay));
        MaximumCalls = maximumCalls;
        SessionHostRemovalAttempts = sessionHostRemovalAttempts;
        AcceptNonFatalFailures = acceptNonFatalFailures;
        FullHealthWait = fullHealthWait ?? TimeSpan.FromMinutes(5);
        ArgumentOutOfRangeException.ThrowIfLessThan(FullHealthWait, TimeSpan.Zero, nameof(fullHealthWait));
        if (acceptNonFatalFailures)
        {
            // A wait as long as the step would leave no time to accept the host.
            ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(FullHealthWait, SessionHostTimeout, nameof(fullHealthWait));
        }
    }

    public string ExpectedTenantId { get; }

    public TimeSpan LoginExtensionTimeout { get; }

    public TimeSpan FirstStartTimeout { get; }

    public TimeSpan RestartTimeout { get; }

    public TimeSpan EnforcementTimeout { get; }

    public TimeSpan RegisterTimeout { get; }

    public TimeSpan SessionHostTimeout { get; }

    public TimeSpan ProbeTimeout { get; }

    // From the moment the VM runs until Ready, over all steps.
    public TimeSpan HostBudget { get; }

    public TimeSpan PollInterval { get; }

    // How long after registration a session host is trusted: the agent may still be updating itself.
    public TimeSpan RegistrationSettle { get; }

    public TimeSpan EvidenceMaximumAge { get; }

    public TimeSpan UncertainRestartWait { get; }

    public TimeSpan PendingRetryDelay { get; }

    // Failed calls of one kind within a step before the host is given up.
    public int MaximumCalls { get; }

    // Failed removals of a session host before its VM is deleted anyway; the object then stays in the pool.
    public int SessionHostRemovalAttempts { get; }

    // A host whose only failed health checks are non-fatal (users can still connect) is accepted,
    // and a Ready host in that state is kept instead of replaced.
    public bool AcceptNonFatalFailures { get; }

    // How long a registered host gets to become fully healthy before that lesser state is accepted.
    public TimeSpan FullHealthWait { get; }

    // The first tranches show that image and configuration work before hundreds of VMs follow: the next
    // tranche is released once ProvingReadyFraction of their hosts is Ready, or all of them have ended.
    // Later tranches only wait until the VMs of the previous one exist or failed, so hosts start in parallel.
    public int ProvingTranches { get; }

    // Below 1, one slow or hanging host does not delay the exam; 1 waits for every host.
    public double ProvingReadyFraction { get; }

    public TimeSpan TimeoutFor(HostStep step) => step switch
    {
        HostStep.LoginExtension => LoginExtensionTimeout,
        HostStep.FirstStart => FirstStartTimeout,
        HostStep.Restart => RestartTimeout,
        HostStep.Enforcement => EnforcementTimeout,
        HostStep.Register => RegisterTimeout,
        HostStep.SessionHost => SessionHostTimeout,
        HostStep.Probe => ProbeTimeout,
        _ => throw new ArgumentOutOfRangeException(nameof(step)),
    };

    private static TimeSpan Positive(TimeSpan? value, TimeSpan fallback, string name)
    {
        var result = value ?? fallback;
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(result, TimeSpan.Zero, name);
        return result;
    }
}

// Decides what happens next for one running host, from the stored seat and what was just read. It calls nothing.
// The exam deadline does not shorten these steps: the ladder stops new attempts near it, and a host that
// becomes ready late can still be used.
public static class HostDecider
{
    public static HostDecision Decide(
        Seat seat,
        HostEvidence evidence,
        DateTimeOffset nowUtc,
        HostStepSettings settings)
    {
        ArgumentNullException.ThrowIfNull(seat);
        ArgumentNullException.ThrowIfNull(evidence);
        ArgumentNullException.ThrowIfNull(settings);
        if (seat.State is not (SeatState.Provisioned or SeatState.Registering or SeatState.Probing))
        {
            return new(seat);
        }

        var turn = new Turn(seat, evidence, nowUtc, settings);
        if (seat.Host is not null)
        {
            return turn.Next();
        }

        return seat.State == SeatState.Provisioned ? turn.Start() : new(seat);
    }

    private sealed class Turn(Seat seat, HostEvidence evidence, DateTimeOffset now, HostStepSettings settings)
    {
        private Seat current = seat;

        private HostProgress Host => current.Host!;

        private bool TimedOut => now >= Host.StepDeadlineUtc;

        private string TimeoutReason =>
            now >= Host.HostStartedAtUtc + settings.HostBudget ? "host-budget-exceeded" : "step-timeout";

        public HostDecision Start()
        {
            current = Enter(HostStep.LoginExtension, now + settings.HostBudget);
            return Plan(HostCallKind.AddLoginExtension);
        }

        public HostDecision Next()
        {
            // While the step cannot be read its deadline does not run; the host budget still does.
            if (evidence.Unreadable)
            {
                var budgetEnd = Host.HostStartedAtUtc + settings.HostBudget;
                var deadline = now + settings.TimeoutFor(Host.Step);
                current = SeatStateMachine.DeferHostStepDeadline(current, deadline < budgetEnd ? deadline : budgetEnd);
            }

            return Host.Step switch
            {
                HostStep.LoginExtension => LoginExtension(),
                HostStep.FirstStart => Guest(GuestStep.FirstStart),
                HostStep.Restart => Restart(),
                HostStep.Enforcement => Guest(GuestStep.Enforcement),
                HostStep.Register => Guest(GuestStep.Register),
                HostStep.SessionHost => SessionHost(),
                HostStep.Probe => Host.LastCall(HostCallKind.SetDrainOff) is { } drain
                    ? DrainOff(drain)
                    : Guest(GuestStep.Probe),
                _ => throw new InvalidOperationException($"Unknown host step {Host.Step}."),
            };
        }

        private HostDecision LoginExtension()
        {
            if (Host.LastCall(HostCallKind.AddLoginExtension) is not { } call)
            {
                return Plan(HostCallKind.AddLoginExtension);
            }

            var state = evidence.LoginExtension is { } seen && IsFresh(seen.ObservedAtUtc, call.IntendedAtUtc)
                ? seen.State
                : (LoginExtensionState?)null;
            switch (state)
            {
                case LoginExtensionState.Succeeded:
                    return Advance(HostStep.FirstStart, HostCallKind.StartGuestStep);
                case LoginExtensionState.Failed:
                    return Fail("extension-failed");
                case LoginExtensionState.NotFound:
                    Record(HostCallKind.AddLoginExtension, HostCallState.Failed);
                    return Retry(HostCallKind.AddLoginExtension, "extension-failed");
                case LoginExtensionState.InProgress:
                    Record(HostCallKind.AddLoginExtension, HostCallState.Accepted);
                    return Wait();
                default:
                    return call.State == HostCallState.Failed
                        ? Retry(HostCallKind.AddLoginExtension, "extension-failed")
                        : Wait();
            }
        }

        private HostDecision Restart()
        {
            if (Host.LastCall(HostCallKind.Restart) is not { } call)
            {
                return Plan(HostCallKind.Restart);
            }

            if (call.State == HostCallState.Failed)
            {
                return Retry(HostCallKind.Restart, "restart-failed");
            }

            var state = evidence.Restart is { } seen && IsFresh(seen.ObservedAtUtc, call.IntendedAtUtc)
                ? seen.State
                : (VmOperationState?)null;
            if (state == VmOperationState.Failed)
            {
                Record(HostCallKind.Restart, HostCallState.Failed);
                return Retry(HostCallKind.Restart, "restart-failed");
            }

            // Without an operation to follow, the boot time in the next report shows whether it restarted.
            var done = state == VmOperationState.Succeeded
                || (state is null && call.State == HostCallState.Accepted && call.OperationReference is null)
                || (state is null && call.State != HostCallState.Accepted
                    && now >= call.IntendedAtUtc + settings.UncertainRestartWait);
            return done
                ? Advance(
                    current.State == SeatState.Provisioned ? HostStep.Enforcement : HostStep.Probe,
                    HostCallKind.StartGuestStep)
                : Wait();
        }

        private HostDecision Guest(GuestStep step)
        {
            if (Host.LastCall(HostCallKind.StartGuestStep) is not { } call)
            {
                return Plan(HostCallKind.StartGuestStep);
            }

            var seen = evidence.Guest is { } guest
                && guest.Call == call.Number
                && IsFresh(guest.Observation.ObservedAtUtc, call.IntendedAtUtc)
                    ? guest.Observation
                    : null;
            switch (seen?.State)
            {
                case GuestReadState.NotFound or GuestReadState.NeverStarted:
                    Record(HostCallKind.StartGuestStep, HostCallState.Failed);
                    return Retry(HostCallKind.StartGuestStep, "script-never-started");
                case GuestReadState.NoReport:
                    Record(HostCallKind.StartGuestStep, HostCallState.Failed);
                    // A registration that may have run is not repeated on the same host.
                    return step == GuestStep.Register
                        ? Fail("no-report")
                        : Retry(HostCallKind.StartGuestStep, "no-report");
                case GuestReadState.InvalidReport:
                    return Fail("invalid-report");
                case GuestReadState.Reported:
                    if (seen.Report is not { } report || report.Step != step)
                    {
                        return Fail("invalid-report");
                    }

                    Record(HostCallKind.StartGuestStep, HostCallState.Accepted);
                    return step switch
                    {
                        GuestStep.FirstStart => FirstStartReport(report),
                        GuestStep.Enforcement => EnforcementReport(report),
                        GuestStep.Register => RegisterReport(report),
                        _ => ProbeReport(report),
                    };
                case GuestReadState.Running:
                    Record(HostCallKind.StartGuestStep, HostCallState.Accepted);
                    return Wait();
                default:
                    return call.State == HostCallState.Failed
                        ? Retry(HostCallKind.StartGuestStep, "script-never-started")
                        : Wait();
            }
        }

        private HostDecision FirstStartReport(GuestReport report)
        {
            if (report.Status == GuestStepStatus.Pending)
            {
                return AskAgain();
            }

            if (report.Status == GuestStepStatus.Failed)
            {
                return Fail(ReasonOf(report, "first-start-failed"));
            }

            if (report.Facts is not FirstStartFacts facts || report.BootTime is not { } bootTime)
            {
                return Fail("invalid-report");
            }

            if (facts.FirstBoot != "success")
            {
                return Fail("first-start-failed");
            }

            if (!facts.EntraJoined)
            {
                return Fail("not-entra-joined");
            }

            if (!string.Equals(facts.TenantId, settings.ExpectedTenantId, StringComparison.OrdinalIgnoreCase))
            {
                return Fail("tenant-mismatch");
            }

            // Always restart once: a part of the image policy starts to apply only after it.
            RecordBoot(bootTime);
            return Advance(HostStep.Restart, HostCallKind.Restart);
        }

        private HostDecision EnforcementReport(GuestReport report)
        {
            if (!TakeBoot(report))
            {
                return RestartOrFail("no-new-boot");
            }

            var proof = (report.Facts as EnforcementFacts)?.Proof;
            switch (report.Status)
            {
                case GuestStepStatus.Pending:
                    return AskAgain();
                case GuestStepStatus.Ok:
                    if (proof != "proven" || report.BootTime is null)
                    {
                        return Fail("invalid-report");
                    }

                    return Advance(HostStep.Register, HostCallKind.StartGuestStep);
                default:
                    return proof switch
                    {
                        "never" => RestartOrFail("applocker-not-enforcing"),
                        "error" => RestartOrFail("applocker-proof-error"),
                        _ => Fail(ReasonOf(report, "enforcement-failed")),
                    };
            }
        }

        private HostDecision RegisterReport(GuestReport report)
        {
            if (report.Status == GuestStepStatus.Ok && report.Facts is RegisterFacts { Registered: true })
            {
                return Advance(HostStep.SessionHost, null);
            }

            return report.Status == GuestStepStatus.Pending
                ? AskAgain()
                : Fail(ReasonOf(report, "registration-failed"));
        }

        private HostDecision SessionHost()
        {
            var seen = ReadAvd(Host.StepStartedAtUtc);
            if (Host.LastCall(HostCallKind.SetDrainOn) is { } drain)
            {
                var drained = seen is { DrainConfirmed: true } && seen.ObservedAtUtc >= drain.IntendedAtUtc
                    ? seen.DrainModeEnabled
                    : null;
                return drained == true
                    ? Advance(HostStep.Probe, HostCallKind.StartGuestStep)
                    : AwaitDrain(drain, unchanged: drained == false);
            }

            // The heartbeat must be of this boot.
            var healthy = seen is not null
                && (seen.SessionHostReady
                    || Accepts(seen) && now >= Host.StepStartedAtUtc + settings.FullHealthWait);
            var registered = healthy
                && current.AvdSessionHostObjectId is not null
                && seen!.ObservedAtUtc >= Host.StepStartedAtUtc + settings.RegistrationSettle
                && seen.LastHeartbeatUtc > Host.BootTimeUtc;
            if (!registered)
            {
                return Wait("session-host-unhealthy");
            }

            return seen is { DrainConfirmed: true, DrainModeEnabled: true }
                ? Advance(HostStep.Probe, HostCallKind.StartGuestStep)
                : Plan(HostCallKind.SetDrainOn);
        }

        private HostDecision ProbeReport(GuestReport report)
        {
            if (!TakeBoot(report))
            {
                return RestartOrFail("no-new-boot");
            }

            var facts = report.Facts as ProbeFacts;
            if (report.Status == GuestStepStatus.Ok)
            {
                return facts is { Ready: true } && report.BootTime is not null
                    ? Plan(HostCallKind.SetDrainOff)
                    : Fail("invalid-report");
            }

            if (facts?.Reasons.Contains("reboot-pending", StringComparer.Ordinal) == true
                && Host.BootGeneration < HostProgress.MaximumRestarts)
            {
                return Advance(HostStep.Restart, HostCallKind.Restart);
            }

            var reason = ReasonOf(report, "probe-failed");
            return report.Status == GuestStepStatus.Pending ? AskAgain(reason) : Fail(reason);
        }

        // The probe passed: the host is Ready once AVD confirms that it takes sessions.
        private HostDecision DrainOff(HostCall call)
        {
            var seen = ReadAvd(call.IntendedAtUtc);
            var drained = seen is { DrainConfirmed: true } ? seen.DrainModeEnabled : null;
            if (drained == false
                && (seen!.SessionHostReady || Accepts(seen))
                && now - seen.ObservedAtUtc <= settings.EvidenceMaximumAge)
            {
                return new(SeatStateMachine.Transition(current, SeatState.Ready, now));
            }

            return AwaitDrain(call, unchanged: drained == true);
        }

        private bool Accepts(AvdObservation seen) =>
            settings.AcceptNonFatalFailures && seen.SessionHostUsable;

        // Send the drain mode again only when the call cannot have taken effect.
        private HostDecision AwaitDrain(HostCall call, bool unchanged)
        {
            if (unchanged && call.State is HostCallState.Intended or HostCallState.Uncertain)
            {
                Record(call.Kind, HostCallState.Failed);
                return Retry(call.Kind, "drain-failed");
            }

            return call.State == HostCallState.Failed
                ? Retry(call.Kind, "drain-failed")
                : Wait("session-host-unhealthy");
        }

        // The object ID is kept as soon as it is seen, so that a failed host can be removed from the pool.
        private AvdObservation? ReadAvd(DateTimeOffset since)
        {
            if (evidence.Avd is not { } seen
                || !IsFresh(seen.ObservedAtUtc, since)
                || !string.Equals(seen.VmName, current.Resources.VmName, StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }

            if (!string.IsNullOrWhiteSpace(seen.SessionHostObjectId))
            {
                current = SeatStateMachine.WithRuntimeReferences(
                    current,
                    now,
                    avdSessionHostObjectId: seen.SessionHostObjectId);
            }

            return seen;
        }

        private HostDecision AskAgain(string? deadlineReason = null)
        {
            if (TimedOut)
            {
                return Fail(deadlineReason ?? TimeoutReason);
            }

            var last = Host.LastCall(HostCallKind.StartGuestStep)!;
            return now >= last.IntendedAtUtc + settings.PendingRetryDelay
                ? Plan(HostCallKind.StartGuestStep)
                : new(current);
        }

        private HostDecision RestartOrFail(string reason) =>
            Host.BootGeneration < HostProgress.MaximumRestarts
                ? Advance(HostStep.Restart, HostCallKind.Restart)
                : Fail(reason);

        private HostDecision Advance(HostStep step, HostCallKind? call)
        {
            var budgetEnd = Host.HostStartedAtUtc + settings.HostBudget;
            if (now >= budgetEnd)
            {
                return Fail("host-budget-exceeded");
            }

            current = Enter(step, budgetEnd);
            return call is { } kind ? Plan(kind) : new(current);
        }

        private Seat Enter(HostStep step, DateTimeOffset budgetEnd)
        {
            var deadline = now + settings.TimeoutFor(step);
            return SeatStateMachine.EnterHostStep(
                current,
                step,
                now,
                deadline < budgetEnd ? deadline : budgetEnd,
                now + settings.PollInterval);
        }

        private HostDecision Plan(HostCallKind kind)
        {
            if (TimedOut)
            {
                return Fail(TimeoutReason);
            }

            current = SeatStateMachine.PlanHostCall(current, kind, now, now + settings.PollInterval);
            return new(current, new HostCallRequest(kind, Host.LastCall(kind)!.Number));
        }

        private HostDecision Retry(HostCallKind kind, string exhaustedReason) =>
            Host.Calls.Count(call => call.Kind == kind && call.State == HostCallState.Failed) >= settings.MaximumCalls
                ? Fail(exhaustedReason)
                : Plan(kind);

        private void Record(HostCallKind kind, HostCallState state)
        {
            var call = Host.LastCall(kind);
            var allowed = call?.State switch
            {
                HostCallState.Intended or HostCallState.Uncertain => true,
                HostCallState.Accepted => state == HostCallState.Failed,
                _ => false,
            };
            if (allowed)
            {
                current = SeatStateMachine.RecordHostCall(
                    current,
                    kind,
                    call!.Number,
                    state,
                    now + settings.PollInterval);
            }
        }

        // False for a report of the boot before the last restart. The boot is kept before any new restart,
        // so that a later report of it proves nothing.
        private bool TakeBoot(GuestReport report)
        {
            if (report.BootTime is not { } bootTime)
            {
                return true;
            }

            if (!Host.IsNewBoot(bootTime.ToUniversalTime()))
            {
                return false;
            }

            RecordBoot(bootTime);
            return true;
        }

        private void RecordBoot(DateTimeOffset bootTime)
        {
            var utc = bootTime.ToUniversalTime();
            if (Host.IsNewBoot(utc) && !Host.IsSameBoot(utc) && (Host.BootTimeUtc is not { } known || utc > known))
            {
                current = SeatStateMachine.RecordHostBoot(current, utc);
            }
        }

        private HostDecision Wait(string? deadlineReason = null) =>
            TimedOut
                ? Fail(evidence.Unreadable ? TimeoutReason : deadlineReason ?? TimeoutReason)
                : new(current);

        private HostDecision Fail(string reason) =>
            new(current, Failure: FailureClassifier.ClassifyHostStep(Host.Step, reason));

        private bool IsFresh(DateTimeOffset observedAt, DateTimeOffset since) =>
            observedAt >= since && observedAt <= now;

        private static string ReasonOf(GuestReport report, string fallback) =>
            string.IsNullOrEmpty(report.Reason) ? fallback : report.Reason;
    }
}
