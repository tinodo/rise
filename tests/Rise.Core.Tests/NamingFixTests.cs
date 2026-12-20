using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class NamingFixTests
{
    [TestMethod]
    public void AllocateExamCode_UsesFirstFreeDeterministicDerivation()
    {
        var policy = NamingPolicy.Default;
        var colliding = NamingPolicy.StableExamCode(
            "exam-collision");
        var registry = new ExamCodeRegistry(
        [
            new ExamCodeAssignment(
                "other-exam",
                SeatRole.Exam,
                colliding),
        ]);

        var first = registry.Allocate(
            "exam-collision",
            naming: policy);
        var second = registry.Allocate(
            "exam-collision",
            naming: policy);

        Assert.AreNotEqual(colliding, first.Assignment.Code);
        Assert.AreEqual(first.Assignment, second.Assignment);
        CollectionAssert.AreEqual(
            first.Registry.Assignments.ToArray(),
            second.Registry.Assignments.ToArray());
        Assert.AreEqual(2, first.Registry.Assignments.Count);
    }

    [TestMethod]
    public void ExamCodeRegistry_RejectsDuplicateAssignment()
    {
        var first = ExamCodeRegistry.Empty.Allocate("exam-duplicate");

        Assert.ThrowsExactly<InvalidOperationException>(() =>
            first.Registry.Allocate("exam-duplicate"));
    }

    [TestMethod]
    public void ExamCodeRegistry_RejectsSameCodeForTwoExams()
    {
        var code = NamingPolicy.StableExamCode("exam-one");

        Assert.ThrowsExactly<ArgumentException>(() =>
            new ExamCodeRegistry(
            [
                new ExamCodeAssignment("exam-one", SeatRole.Exam, code),
                new ExamCodeAssignment("exam-two", SeatRole.Exam, code),
            ]));
    }

    [TestMethod]
    public void ForAllocatedCode_UsesReservedCodeWithoutRehashing()
    {
        var registry = ExamCodeRegistry.Empty.Allocate(
            "exam-allocated");
        var names = NamingPolicy.Default.ForAllocatedCode(
            registry.Assignment.Code,
            10_000,
            9);

        StringAssert.Contains(
            names.ComputerName,
            registry.Assignment.Code);
        Assert.AreEqual(15, names.ComputerName.Length);
        Assert.AreEqual(9, names.Attempt);
    }
}
