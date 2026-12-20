using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class ClopperPearsonTests
{
    [TestMethod]
    [DataRow(300L, 0L, 0.00993608194445771)]
    [DataRow(100L, 0L, 0.029513049607039925)]
    [DataRow(1_000L, 0L, 0.002991249545095295)]
    [DataRow(1_000L, 10L, 0.016903175120561373)]
    [DataRow(300L, 3L, 0.02564139308261009)]
    public void ClopperPearsonUpper_ReferenceCases_Match(
        long attempts,
        long failures,
        double expected)
    {
        var actual = BufferPolicy.ClopperPearsonUpper(attempts, failures);

        Assert.AreEqual(expected, actual, 1e-12);
    }

    [TestMethod]
    public void ClopperPearsonUpper_NoObservations_ReturnsOne()
    {
        Assert.AreEqual(1, BufferPolicy.ClopperPearsonUpper(0, 0));
    }
}
