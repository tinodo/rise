using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Ports;

namespace Rise.Core.Tests;

public sealed partial class TickRunnerTests
{
    [TestMethod]
    public void F5_StalledUncertainAttemptDoesNotHideActiveCleanup()
    {
        var fixture = Fixture(1);
        var first = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var firstCreating = SeatStateMachine.Transition(
            first,
            SeatState.Creating,
            fixture.Now);
        var firstFailed = SeatStateMachine.Transition(
            firstCreating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.OperationTimeout,
            failureClassification:
                FailureClassifier.Classify(
                    "OperationTimeout"));
        var second = SeatStateMachine.BeginNextAttempt(
            firstFailed,
            firstFailed.Pool,
            1,
            fixture.Now);
        var secondCreating = SeatStateMachine.Transition(
            second,
            SeatState.Creating,
            fixture.Now);
        var secondFailed = SeatStateMachine.Transition(
            secondCreating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.OperationTimeout,
            failureClassification:
                FailureClassifier.Classify(
                    "OperationTimeout"));
        var abandoned = SeatStateMachine.Transition(
            secondFailed,
            SeatState.Abandoned,
            fixture.Now);
        var releasing = SeatStateMachine.Transition(
            abandoned,
            SeatState.Releasing,
            fixture.Now);
        releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
            releasing,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [releasing]),
            [],
            PrimeGovernor(),
            fixture.Now,
            Parameters());

        var delete = result.Actions.Single(action =>
            action.Kind == ReconcileActionKind.DeleteCleanup);
        Assert.AreEqual(
            2,
            delete.Resources!.Attempt);
        Assert.AreEqual(
            CleanupPhase.UncertainOutcome,
            result.Seats.Single()
                .CleanupIntents.Single(intent =>
                    intent.Resources.Attempt == 1)
                .Phase);
        Assert.AreEqual(
            CleanupPhase.VmDeleteSubmitted,
            result.Seats.Single()
                .CleanupIntents.Single(intent =>
                    intent.Resources.Attempt == 2)
                .Phase);
    }

    [TestMethod]
    public void F5_UncertainAttemptAloneIsNotDeletionProof()
    {
        var fixture = Fixture(1);
        var first = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            first,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.OperationTimeout,
            failureClassification:
                FailureClassifier.Classify(
                    "OperationTimeout"));
        var next = SeatStateMachine.BeginNextAttempt(
            failed,
            failed.Pool,
            1,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [next]),
            [],
            PrimeGovernor(),
            fixture.Now,
            Parameters());

        Assert.IsFalse(result.Actions.Any(
            action =>
                action.Kind
                    == ReconcileActionKind.DeleteCleanup));
        Assert.AreEqual(
            CleanupPhase.UncertainOutcome,
            result.Seats.Single()
                .CleanupIntents.Single()
                .Phase);
    }
}
