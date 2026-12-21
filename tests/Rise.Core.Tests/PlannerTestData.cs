namespace Rise.Core.Tests;

internal static class PlannerTestData
{
    public static ExamSpecification Exam(
        long places = 1_000,
        int placesPerHost = 1,
        string[]? regions = null)
    {
        return new ExamSpecification(
            "exam-test",
            places,
            placesPerHost,
            new DateTimeOffset(2035, 1, 15, 9, 0, 0, TimeSpan.Zero),
            7_200,
            1_800,
            1_200,
            "Europe/Amsterdam",
            regions ?? ["westeurope", "swedencentral"],
            "EU",
            new ExamImageProfile(
                "rise-exam-windows",
                "1.0.0",
                "C:\\RISE\\probe.ps1"),
            ["E5"],
            new ExamWorkload(4, 16, 0, 128),
            "00000000-0000-0000-0000-000000000001",
            [new SeatGroup("all", places)]);
    }

    public static PoolCapacityAnswer Pool(
        string subscriptionId,
        string region,
        string zone,
        long maximumHosts,
        decimal price = 0.23m,
        int vCpusPerVm = 4,
        bool hasEntitlement = true,
        bool restricted = false,
        bool policyAllowed = true,
        bool imageReplicaReady = true,
        bool subnetProven = true,
        bool residencyAllowed = true,
        string vmSize = "Standard_D4s_v5",
        string equivalenceClass = "E5",
        string vmFamily = "Dsv5",
        long validitySeconds = 86_400,
        DateTimeOffset? assessedAtUtc = null)
    {
        return new PoolCapacityAnswer(
            new PoolKey(
                subscriptionId,
                region,
                zone,
                vmSize),
            equivalenceClass,
            vmFamily,
            maximumHosts * vCpusPerVm,
            vCpusPerVm,
            hasEntitlement,
            restricted,
            policyAllowed,
            imageReplicaReady,
            subnetProven,
            residencyAllowed,
            price,
            "test retail",
            new DateTimeOffset(2034, 12, 1, 0, 0, 0, TimeSpan.Zero),
            assessedAtUtc ?? new DateTimeOffset(
                2034,
                12,
                1,
                0,
                0,
                0,
                TimeSpan.Zero),
            validitySeconds);
    }
}
