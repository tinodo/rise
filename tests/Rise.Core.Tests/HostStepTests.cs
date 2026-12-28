using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class HostStepTests
{
    private static readonly DateTimeOffset Start = new(2035, 1, 1, 8, 0, 0, TimeSpan.Zero);

    [TestMethod]
    public void EnterHostStep_WalksFromProvisionedToReadyAndFollowsTheStepWithTheState()
    {
        var seat = Enter(Provisioned(), HostStep.LoginExtension, 1);
        seat = Enter(seat, HostStep.FirstStart, 3);
        seat = Enter(seat, HostStep.Restart, 8);
        seat = Enter(seat, HostStep.Enforcement, 10);
        Assert.AreEqual(SeatState.Provisioned, seat.State);
        Assert.AreEqual(1, seat.Host!.BootGeneration);

        seat = Enter(seat, HostStep.Register, 12);
        Assert.AreEqual(SeatState.Registering, seat.State);
        Assert.AreEqual(At(12), seat.StateEnteredAtUtc);

        seat = Enter(seat, HostStep.SessionHost, 14);
        Assert.AreEqual(At(12), seat.StateEnteredAtUtc);

        seat = Enter(seat, HostStep.Probe, 17);
        Assert.AreEqual(SeatState.Probing, seat.State);
        Assert.AreEqual(At(1), seat.Host!.HostStartedAtUtc);
        Assert.AreEqual(At(17), seat.Host.StepStartedAtUtc);
        Assert.AreEqual(At(27), seat.Host.StepDeadlineUtc);

        var ready = SeatStateMachine.Transition(seat, SeatState.Ready, At(18));
        Assert.IsNull(ready.Host);
    }

    [TestMethod]
    public void EnterHostStep_RefusesSkippedStepsAndSkippingThroughTheOldTransitions()
    {
        var seat = Provisioned();
        Assert.ThrowsExactly<InvalidOperationException>(() => Enter(seat, HostStep.FirstStart, 1));

        seat = Enter(seat, HostStep.LoginExtension, 1);
        Assert.ThrowsExactly<InvalidOperationException>(() => Enter(seat, HostStep.Register, 2));
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.Transition(seat, SeatState.Registering, At(2)));

        seat = Enter(Enter(Enter(seat, HostStep.FirstStart, 2), HostStep.Restart, 3), HostStep.Enforcement, 4);
        seat = Enter(seat, HostStep.Register, 5);
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.Transition(seat, SeatState.Probing, At(6)));
    }

    [TestMethod]
    public void EnterHostStep_AllowsTwoRestartsAndForgetsTheOldBoot()
    {
        var seat = Enter(Enter(Provisioned(), HostStep.LoginExtension, 1), HostStep.FirstStart, 2);
        seat = SeatStateMachine.RecordHostBoot(seat, At(1));
        seat = Enter(seat, HostStep.Restart, 3);
        Assert.IsNull(seat.Host!.BootTimeUtc);
        Assert.AreEqual(At(1), seat.Host.PreviousBootTimeUtc);

        seat = Enter(seat, HostStep.Enforcement, 4);
        var waiting = seat;
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.RecordHostBoot(waiting, At(1).AddSeconds(3)));
        seat = SeatStateMachine.RecordHostBoot(seat, At(3));
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.RecordHostBoot(seat, At(2)));

        seat = Enter(Enter(seat, HostStep.Restart, 5), HostStep.Enforcement, 6);
        Assert.AreEqual(2, seat.Host!.BootGeneration);
        Assert.ThrowsExactly<InvalidOperationException>(() => Enter(seat, HostStep.Restart, 7));
    }

    [TestMethod]
    public void HostCalls_AreStoredBeforeTheyLeaveAndAreNotRepeatedWithoutAnOutcome()
    {
        var seat = Enter(Enter(Provisioned(), HostStep.LoginExtension, 1), HostStep.FirstStart, 2);
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.PlanHostCall(seat, HostCallKind.Restart, At(3), At(4)));

        var planned = SeatStateMachine.PlanHostCall(seat, HostCallKind.StartGuestStep, At(3), At(4));
        Assert.AreEqual(seat.Version + 1, planned.Version);
        Assert.AreEqual(seat.StateEnteredAtUtc, planned.StateEnteredAtUtc);
        Assert.AreEqual(At(4), planned.NextActionAt);
        var call = planned.Host!.Calls.Single();
        Assert.AreEqual((1, HostCallState.Intended), (call.Number, call.State));

        var uncertain = SeatStateMachine.RecordHostCall(
            planned, HostCallKind.StartGuestStep, 1, HostCallState.Uncertain, At(5));
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.PlanHostCall(uncertain, HostCallKind.StartGuestStep, At(5), At(6)));

        var failed = SeatStateMachine.RecordHostCall(
            uncertain, HostCallKind.StartGuestStep, 1, HostCallState.Failed, At(5));
        Assert.ThrowsExactly<InvalidOperationException>(
            () => SeatStateMachine.RecordHostCall(failed, HostCallKind.StartGuestStep, 1, HostCallState.Accepted, At(6)));
        var again = SeatStateMachine.PlanHostCall(failed, HostCallKind.StartGuestStep, At(6), At(7));
        Assert.AreEqual(2, again.Host!.LastCall(HostCallKind.StartGuestStep)!.Number);

        var next = Enter(again, HostStep.Restart, 8);
        Assert.AreEqual(0, next.Host!.Calls.Count);
        var restart = SeatStateMachine.PlanHostCall(next, HostCallKind.Restart, At(9), At(10));
        Assert.AreEqual(At(9), restart.Host!.RestartRequestedAtUtc);
        var accepted = SeatStateMachine.RecordHostCall(
            restart, HostCallKind.Restart, 1, HostCallState.Accepted, At(10), "operations/1");
        Assert.AreEqual("operations/1", accepted.Host!.Calls.Single().OperationReference);
    }

    [TestMethod]
    public void HostProgress_DisappearsWithTheAttempt()
    {
        var seat = Enter(Provisioned(), HostStep.LoginExtension, 1);
        var failed = SeatStateMachine.Transition(seat, SeatState.Failed, At(2), FailureReason.JoinFailed);
        Assert.IsNull(failed.Host);

        var next = SeatStateMachine.BeginNextAttempt(failed, failed.Pool, failed.LadderStep, At(3));
        Assert.IsNull(next.Host);
    }

    private static Seat Enter(Seat seat, HostStep step, int minute) =>
        SeatStateMachine.EnterHostStep(seat, step, At(minute), At(minute + 10), At(minute));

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

    private static DateTimeOffset At(int minute) => Start.AddMinutes(minute);
}
