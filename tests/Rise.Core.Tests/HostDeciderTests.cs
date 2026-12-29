using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Ports;

namespace Rise.Core.Tests;

[TestClass]
public sealed class HostDeciderTests
{
    private static readonly DateTimeOffset Start = new(2035, 1, 1, 8, 0, 0, TimeSpan.Zero);

    private static readonly HostStepSettings Settings = new("tenant-1");

    // Boot 1 is the first start, boot 2 the one after the restart.
    private const double Boot1 = 0.5;

    private const double Boot2 = 5.5;

    [TestMethod]
    public void Decide_WalksAHealthyHostToReadyOneCallAtATime()
    {
        var seat = Provisioned();
        var decision = Decide(seat, 0);
        Expect(decision, HostStep.LoginExtension, HostCallKind.AddLoginExtension);
        Assert.AreSame(decision.Seat, Decide(decision.Seat, 0.5).Seat);

        decision = Decide(decision.Seat, 1, Extension(LoginExtensionState.Succeeded, 1));
        Expect(decision, HostStep.FirstStart, HostCallKind.StartGuestStep);

        decision = Decide(decision.Seat, 4, FirstStarted(decision.Seat, 4));
        Expect(decision, HostStep.Restart, HostCallKind.Restart);
        Assert.AreEqual(1, decision.Seat.Host!.BootGeneration);
        Assert.AreEqual(At(Boot1), decision.Seat.Host.PreviousBootTimeUtc);

        decision = Decide(decision.Seat, 6, Restarted(VmOperationState.Succeeded, 6));
        Expect(decision, HostStep.Enforcement, HostCallKind.StartGuestStep);

        decision = Decide(decision.Seat, 8, Enforced(decision.Seat, "proven", 8, Boot2));
        Expect(decision, HostStep.Register, HostCallKind.StartGuestStep);
        Assert.AreEqual(SeatState.Registering, decision.Seat.State);
        Assert.AreEqual(At(Boot2), decision.Seat.Host!.BootTimeUtc);

        decision = Decide(decision.Seat, 9, Registered(decision.Seat, 9));
        Expect(decision, HostStep.SessionHost, null);

        decision = Decide(decision.Seat, 12, Avd(decision.Seat, 12, ready: true, drain: false));
        Expect(decision, HostStep.SessionHost, HostCallKind.SetDrainOn);
        Assert.AreEqual("sessionhosts/1", decision.Seat.AvdSessionHostObjectId);

        decision = Decide(decision.Seat, 13, Avd(decision.Seat, 13, ready: false, drain: true));
        Expect(decision, HostStep.Probe, HostCallKind.StartGuestStep);
        Assert.AreEqual(SeatState.Probing, decision.Seat.State);

        decision = Decide(decision.Seat, 14, Probed(decision.Seat, GuestStepStatus.Ok, 14));
        Expect(decision, HostStep.Probe, HostCallKind.SetDrainOff);
        var sent = SeatStateMachine.RecordHostCall(
            decision.Seat, HostCallKind.SetDrainOff, 1, HostCallState.Accepted, At(14));

        var waiting = Decide(sent, 15, Avd(sent, 15, ready: true, drain: true));
        Assert.IsNull(waiting.Call);
        Assert.AreEqual(SeatState.Probing, waiting.Seat.State);

        var ready = Decide(waiting.Seat, 16, Avd(waiting.Seat, 16, ready: true, drain: false));
        Assert.AreEqual(SeatState.Ready, ready.Seat.State);
        Assert.IsNull(ready.Seat.Host);
        Assert.IsNull(ready.Call);
        Assert.IsNull(ready.Failure);
    }

    [TestMethod]
    public void Decide_AcceptsAHostWithOnlyNonFatalFailuresAfterTheFullHealthWait()
    {
        var seat = Walk(HostStep.SessionHost);

        // The step started at minute 9: settled at 11.5, full health is waited for until 14.
        var early = Decide(seat, 12, Avd(seat, 12, ready: false, drain: false, usable: true));
        Expect(early, HostStep.SessionHost, null);

        var accepted = Decide(early.Seat, 14.5, Avd(early.Seat, 14.5, ready: false, drain: false, usable: true));
        Expect(accepted, HostStep.SessionHost, HostCallKind.SetDrainOn);
        var probing = Decide(
            accepted.Seat, 15, Avd(accepted.Seat, 15, ready: false, drain: true, usable: true));
        Expect(probing, HostStep.Probe, HostCallKind.StartGuestStep);
        var passed = Decide(probing.Seat, 16, Probed(probing.Seat, GuestStepStatus.Ok, 16));
        Expect(passed, HostStep.Probe, HostCallKind.SetDrainOff);
        var sent = SeatStateMachine.RecordHostCall(
            passed.Seat, HostCallKind.SetDrainOff, 1, HostCallState.Accepted, At(16));

        var ready = Decide(sent, 17, Avd(sent, 17, ready: false, drain: false, usable: true));
        Assert.AreEqual(SeatState.Ready, ready.Seat.State);
    }

    [TestMethod]
    public void Decide_WaitsForFullHealthWhenNonFatalFailuresAreNotAccepted()
    {
        var strict = new HostStepSettings("tenant-1", acceptNonFatalFailures: false);
        var seat = Walk(HostStep.SessionHost);

        var waiting = HostDecider.Decide(
            seat, Avd(seat, 14.5, ready: false, drain: false, usable: true), At(14.5), strict);
        Expect(waiting, HostStep.SessionHost, null);

        var late = HostDecider.Decide(
            waiting.Seat, Avd(waiting.Seat, 19, ready: false, drain: false, usable: true), At(19), strict);
        Assert.AreEqual("session-host-unhealthy", late.Failure!.Signal!.Code);

        // Accepting them needs a wait that ends before the step times out.
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(
            () => new HostStepSettings("tenant-1", sessionHostTimeout: TimeSpan.FromMinutes(5)));
    }

    [TestMethod]
    public void Decide_FailsAFirstStartThatIsNotJoinedToOurTenant()
    {
        var seat = Walk(HostStep.FirstStart);

        var other = Decide(seat, 4, FirstStarted(seat, 4, tenantId: "tenant-2"));
        Assert.AreEqual(
            ("tenant-mismatch", LifecycleFailureClass.Wave, FailureReason.JoinFailed),
            Failure(other));

        var unjoined = Decide(seat, 4, FirstStarted(seat, 4, entraJoined: false));
        Assert.AreEqual(
            ("not-entra-joined", LifecycleFailureClass.Host, FailureReason.JoinFailed),
            Failure(unjoined));
    }

    [TestMethod]
    public void Decide_RestartsAnUnprovenBootAndGivesUpAfterTheSecondRestart()
    {
        var seat = Walk(HostStep.Enforcement);

        var again = Decide(seat, 8, Enforced(seat, "never", 8, Boot2));
        Expect(again, HostStep.Restart, HostCallKind.Restart);
        Assert.AreEqual(2, again.Seat.Host!.BootGeneration);
        var checking = Decide(again.Seat, 10, Restarted(VmOperationState.Succeeded, 10));
        Expect(checking, HostStep.Enforcement, HostCallKind.StartGuestStep);

        // A report of the boot before the restart proves nothing, and there is no third restart.
        var stale = Decide(checking.Seat, 12, Enforced(checking.Seat, "proven", 12, Boot2));
        Assert.AreEqual("no-new-boot", stale.Failure!.Signal!.Code);

        var never = Decide(checking.Seat, 12, Enforced(checking.Seat, "never", 12, 9.5));
        Assert.AreEqual(
            ("applocker-not-enforcing", LifecycleFailureClass.Host, FailureReason.EnforcementNotProven),
            Failure(never));
    }

    [TestMethod]
    public void Decide_RepeatsAScriptThatDidNotRunThreeTimesAndNeverRepeatsARegistration()
    {
        var seat = Walk(HostStep.FirstStart);
        for (var number = 2; number <= 3; number++)
        {
            var retry = Decide(seat, number, Read(seat, GuestReadState.NeverStarted, number));
            Assert.AreEqual((HostCallKind.StartGuestStep, number), (retry.Call!.Kind, retry.Call.Number));
            seat = retry.Seat;
        }

        var given = Decide(seat, 4, Read(seat, GuestReadState.NeverStarted, 4));
        Assert.AreEqual("script-never-started", given.Failure!.Signal!.Code);

        var registering = Walk(HostStep.Register);
        var lost = Decide(registering, 9, Read(registering, GuestReadState.NoReport, 9));
        Assert.AreEqual("no-report", lost.Failure!.Signal!.Code);
        Assert.IsNull(lost.Call);
    }

    [TestMethod]
    public void Decide_AsksAPendingStepAgainUntilItsDeadline()
    {
        var seat = Walk(HostStep.Probe);
        var pending = Probed(seat, GuestStepStatus.Pending, 14, "applocker-proof-pending");

        var soon = Decide(seat, 14, pending);
        Assert.IsNull(soon.Call);
        var later = Decide(soon.Seat, 15.5, pending);
        Assert.AreEqual((HostCallKind.StartGuestStep, 2), (later.Call!.Kind, later.Call.Number));

        // Probe deadline: entered at 13 with ten minutes.
        var last = Probed(later.Seat, GuestStepStatus.Pending, 23, "applocker-proof-pending");
        var expired = Decide(later.Seat, 23, last);
        Assert.AreEqual("applocker-proof-pending", expired.Failure!.Signal!.Code);
    }

    [TestMethod]
    public void Decide_RestartsForAPendingRebootAndProbesAgain()
    {
        var seat = Walk(HostStep.Probe);

        var restart = Decide(seat, 14, Probed(seat, GuestStepStatus.Pending, 14, "reboot-pending"));
        Expect(restart, HostStep.Restart, HostCallKind.Restart);
        Assert.AreEqual(SeatState.Probing, restart.Seat.State);

        var probe = Decide(restart.Seat, 16, Restarted(VmOperationState.Succeeded, 16));
        Expect(probe, HostStep.Probe, HostCallKind.StartGuestStep);
    }

    [TestMethod]
    public void Decide_TrustsRegistrationOnlyAfterItSettledAndWithAHeartbeatOfThisBoot()
    {
        var seat = Walk(HostStep.SessionHost);

        var early = Decide(seat, 11, Avd(seat, 11, ready: true, drain: false));
        Assert.IsNull(early.Call);
        Assert.AreEqual("sessionhosts/1", early.Seat.AvdSessionHostObjectId);

        var oldBeat = Decide(early.Seat, 12, Avd(early.Seat, 12, ready: true, drain: false, heartbeat: Boot1));
        Assert.IsNull(oldBeat.Call);

        var expired = Decide(oldBeat.Seat, 19, Avd(oldBeat.Seat, 19, ready: false, drain: false));
        Assert.AreEqual("session-host-unhealthy", expired.Failure!.Signal!.Code);
        Assert.AreEqual("sessionhosts/1", expired.Seat.AvdSessionHostObjectId);
    }

    [TestMethod]
    public void Decide_SendsDrainModeAgainOnlyWhileItCannotHaveTakenEffect()
    {
        var registering = Walk(HostStep.SessionHost);
        var seat = Decide(registering, 12, Avd(registering, 12, ready: true, drain: false)).Seat;
        var unchanged = Avd(seat, 13, ready: true, drain: false);

        var resent = Decide(seat, 13, unchanged);
        Assert.AreEqual((HostCallKind.SetDrainOn, 2), (resent.Call!.Kind, resent.Call.Number));

        var accepted = SeatStateMachine.RecordHostCall(
            seat, HostCallKind.SetDrainOn, 1, HostCallState.Accepted, At(12));
        var waiting = Decide(accepted, 13, unchanged);
        Assert.IsNull(waiting.Call);
        Assert.AreSame(accepted, waiting.Seat);
    }

    [TestMethod]
    public void Decide_IgnoresReadsFromBeforeTheCallAndOfAnotherHost()
    {
        var seat = Walk(HostStep.LoginExtension);
        var early = Decide(seat, 1, Extension(LoginExtensionState.Succeeded, -1));
        Assert.AreSame(seat, early.Seat);

        var registered = Walk(HostStep.SessionHost);
        var foreign = Avd(registered, 12, ready: true, drain: false);
        var other = Decide(registered, 12, new HostEvidence(Avd: foreign.Avd! with { VmName = "vm-other" }));
        Assert.AreSame(registered, other.Seat);
    }

    [TestMethod]
    public void Decide_ContinuesAfterARestartWithoutAnOperationToFollow()
    {
        var seat = Walk(HostStep.Restart);

        // The call of minute 4 has no outcome: wait two minutes, then let the boot time decide.
        Assert.IsNull(Decide(seat, 5).Call);
        Expect(Decide(seat, 6), HostStep.Enforcement, HostCallKind.StartGuestStep);

        var done = SeatStateMachine.RecordHostCall(seat, HostCallKind.Restart, 1, HostCallState.Accepted, At(4));
        Expect(Decide(done, 4.5), HostStep.Enforcement, HostCallKind.StartGuestStep);

        var followed = SeatStateMachine.RecordHostCall(
            seat, HostCallKind.Restart, 1, HostCallState.Accepted, At(4), "operations/1");
        Assert.IsNull(Decide(followed, 7).Call);
        var failed = Decide(followed, 7, Restarted(VmOperationState.Failed, 7));
        Assert.AreEqual((HostCallKind.Restart, 2), (failed.Call!.Kind, failed.Call.Number));
    }

    [TestMethod]
    public void Decide_GivesAStepThatCannotBeReadUntilTheHostBudget()
    {
        // The session host step was entered at minute 9 with ten minutes; the host started at minute 0.
        var seat = Walk(HostStep.SessionHost);
        var unreadable = new HostEvidence(Unreadable: true);

        var waiting = Decide(seat, 30, unreadable);
        Assert.IsNull(waiting.Failure);
        Assert.IsNull(waiting.Call);

        // Once it can be read again the step has its time again, and a healthy host goes on.
        Expect(
            Decide(waiting.Seat, 31, Avd(waiting.Seat, 31, ready: true, drain: false)),
            HostStep.SessionHost,
            HostCallKind.SetDrainOn);
        Assert.AreEqual("host-budget-exceeded", Decide(waiting.Seat, 60, unreadable).Failure!.Signal!.Code);
        Assert.AreEqual("session-host-unhealthy", Decide(seat, 30).Failure!.Signal!.Code);
    }

    [TestMethod]
    public void Decide_FailsAHostThatUsesUpItsBudget()
    {
        var seat = Walk(HostStep.Enforcement);

        var late = Decide(seat, 60, Enforced(seat, "proven", 60, Boot2));
        Assert.AreEqual("host-budget-exceeded", late.Failure!.Signal!.Code);
        Assert.IsNull(late.Call);
    }

    // The healthy path up to the decision that entered the given step.
    private static Seat Walk(HostStep step)
    {
        var seat = Decide(Provisioned(), 0).Seat;
        Func<Seat, HostDecision>[] moves =
        [
            current => Decide(current, 1, Extension(LoginExtensionState.Succeeded, 1)),
            current => Decide(current, 4, FirstStarted(current, 4)),
            current => Decide(current, 6, Restarted(VmOperationState.Succeeded, 6)),
            current => Decide(current, 8, Enforced(current, "proven", 8, Boot2)),
            current => Decide(current, 9, Registered(current, 9)),
            current => Decide(
                Decide(current, 12, Avd(current, 12, true, false)).Seat, 13, Avd(current, 13, false, true)),
        ];
        foreach (var move in moves)
        {
            if (seat.Host!.Step == step)
            {
                break;
            }

            seat = move(seat).Seat;
        }

        Assert.AreEqual(step, seat.Host!.Step);
        return seat;
    }

    private static HostDecision Decide(Seat seat, double minute, HostEvidence? evidence = null) =>
        HostDecider.Decide(seat, evidence ?? HostEvidence.None, At(minute), Settings);

    private static void Expect(HostDecision decision, HostStep step, HostCallKind? call)
    {
        Assert.IsNull(decision.Failure);
        Assert.AreEqual(step, decision.Seat.Host!.Step);
        Assert.AreEqual(call, decision.Call?.Kind);
    }

    private static (string? Code, LifecycleFailureClass? Class, FailureReason? Reason) Failure(HostDecision decision) =>
        (decision.Failure!.Signal!.Code, decision.Failure.LifecycleClass, decision.Failure.Reason);

    private static HostEvidence Extension(LoginExtensionState state, double minute) =>
        new(LoginExtension: new(state, At(minute)));

    private static HostEvidence Restarted(VmOperationState state, double minute) =>
        new(Restart: new(state, At(minute)));

    private static HostEvidence Read(Seat seat, GuestReadState state, double minute, GuestReport? report = null) =>
        new(Guest: new(
            seat.Host!.LastCall(HostCallKind.StartGuestStep)!.Number,
            new GuestObservation(state, At(minute), report)));

    private static HostEvidence FirstStarted(
        Seat seat,
        double minute,
        string tenantId = "tenant-1",
        bool entraJoined = true) =>
        Read(seat, GuestReadState.Reported, minute, new GuestReport(
            GuestStep.FirstStart,
            GuestStepStatus.Ok,
            0,
            string.Empty,
            At(Boot1),
            new FirstStartFacts("success", entraJoined, tenantId, "device-1", true)));

    private static HostEvidence Enforced(Seat seat, string proof, double minute, double boot) =>
        Read(seat, GuestReadState.Reported, minute, new GuestReport(
            GuestStep.Enforcement,
            proof == "proven" ? GuestStepStatus.Ok : GuestStepStatus.Failed,
            proof == "proven" ? 0 : 1,
            proof == "proven" ? string.Empty : "applocker-not-enforcing",
            At(boot),
            new EnforcementFacts(proof, null, null)));

    private static HostEvidence Registered(Seat seat, double minute) =>
        Read(seat, GuestReadState.Reported, minute, new GuestReport(
            GuestStep.Register,
            GuestStepStatus.Ok,
            0,
            string.Empty,
            At(Boot2),
            new RegisterFacts(true)));

    private static HostEvidence Probed(Seat seat, GuestStepStatus status, double minute, string reason = "") =>
        Read(seat, GuestReadState.Reported, minute, new GuestReport(
            GuestStep.Probe,
            status,
            status == GuestStepStatus.Ok ? 0 : 3,
            reason,
            At(Boot2),
            new ProbeFacts(
                status == GuestStepStatus.Ok,
                "2026.12.10",
                "26100",
                "exam",
                reason.Length == 0 ? [] : [reason])));

    private static HostEvidence Avd(
        Seat seat,
        double minute,
        bool ready,
        bool drain,
        double? heartbeat = null,
        bool usable = false) =>
        new(Avd: new AvdObservation(
            seat.Resources.VmName,
            ready,
            true,
            At(minute),
            "sessionhosts/1",
            drain,
            At(heartbeat ?? minute),
            usable));

    private static Seat Provisioned()
    {
        var planned = Seat.Planned(
            "exam-test",
            1,
            SeatRole.Exam,
            new PoolKey("sub-a", "westeurope", "1", "Standard_D4s_v5"));
        var creating = SeatStateMachine.Transition(planned, SeatState.Creating, At(0));
        return SeatStateMachine.Transition(creating, SeatState.Provisioned, At(0));
    }

    private static DateTimeOffset At(double minute) => Start.AddMinutes(minute);
}
