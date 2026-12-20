using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;
using Rise.Simulation;

namespace Rise.Simulation.Tests;

[TestClass]
public sealed class SimulatedAzureTests
{
    [TestMethod]
    public async Task Create_QuotaErrorMatchesCapturedAzureShape()
    {
        var fixture = Fixture(
            new PoolFaultProfile(
                persistentFault:
                    PersistentPoolFault.QuotaExhausted));

        var response = await fixture.Azure.CreateAsync(
            Request(fixture.Pool.Key, 1),
            CancellationToken.None);

        Assert.IsFalse(response.Succeeded);
        Assert.AreEqual("OperationNotAllowed", response.AzureErrorCode);
        Assert.AreEqual(409, response.HttpStatus);
        StringAssert.StartsWith(
            response.AzureErrorMessage,
            "Operation could not be completed as it results in exceeding "
            + "approved Total Regional Cores quota.");
        StringAssert.Contains(
            response.AzureErrorMessage,
            "Current Limit: 20, Current Usage: 0, Additional Required: 96");
        Assert.AreEqual(
            799,
            response.RemainingArmWriteCalls);
        Assert.IsNull(
            fixture.Azure.LastResponseHeaders!
                .RemainingComputeResource);
    }

    [TestMethod]
    public async Task Create_SkuErrorCarriesTargetAndComputeHeaders()
    {
        var fixture = Fixture(
            new PoolFaultProfile(
                persistentFault:
                    PersistentPoolFault.SkuNotAvailable));

        var response = await fixture.Azure.CreateAsync(
            Request(fixture.Pool.Key, 1),
            CancellationToken.None);

        Assert.IsFalse(response.Succeeded);
        Assert.AreEqual("SkuNotAvailable", response.AzureErrorCode);
        Assert.AreEqual(409, response.HttpStatus);
        Assert.AreEqual(
            "The requested VM size for resource 'Following SKUs have failed "
            + "for Capacity Restrictions: Standard_D4s_v5' is currently not "
            + "available in location 'westeurope'. Please try another size or "
            + "deploy to a different location or different zone. See "
            + "https://aka.ms/azureskunotavailable for details.",
            response.AzureErrorMessage);
        Assert.AreEqual("vmSize", fixture.Azure.LastError!.Target);
        Assert.AreEqual(
            "Microsoft.Compute/PutVMSubscriptionMaximum;1499,"
            + "Microsoft.Compute/PutVMResource;11",
            fixture.Azure.LastResponseHeaders!.RemainingComputeResource);
    }

    [TestMethod]
    public async Task Create_PolicyAndAllocationErrorsUseLearnCodes()
    {
        var policy = Fixture(
            new PoolFaultProfile(
                persistentFault:
                    PersistentPoolFault.PolicyDenied));
        var policyResponse = await policy.Azure.CreateAsync(
            Request(policy.Pool.Key, 1),
            CancellationToken.None);
        Assert.AreEqual(403, policyResponse.HttpStatus);
        Assert.AreEqual(
            "RequestDisallowedByPolicy",
            policyResponse.AzureErrorCode);

        var allocation = Fixture(
            new PoolFaultProfile(
                persistentFault:
                    PersistentPoolFault.AllocationFailed));
        var allocationResponse = await allocation.Azure.CreateAsync(
            Request(allocation.Pool.Key, 1),
            CancellationToken.None);
        Assert.AreEqual(409, allocationResponse.HttpStatus);
        Assert.AreEqual(
            "AllocationFailed",
            allocationResponse.AzureErrorCode);
        StringAssert.Contains(
            allocationResponse.AzureErrorMessage,
            "do not have sufficient capacity for the requested VM size "
            + "in this region");

        var zonal = Fixture(
            new PoolFaultProfile(
                persistentFault:
                    PersistentPoolFault.ZonalAllocationFailed));
        var zonalResponse = await zonal.Azure.CreateAsync(
            Request(zonal.Pool.Key, 1),
            CancellationToken.None);
        Assert.AreEqual(409, zonalResponse.HttpStatus);
        Assert.AreEqual(
            "ZonalAllocationFailed",
            zonalResponse.AzureErrorCode);
        StringAssert.Contains(
            zonalResponse.AzureErrorMessage,
            "requested VM size in this zone");
    }

    [TestMethod]
    public async Task Create_LateSuccessIsIdempotentForSameAttempt()
    {
        var fixture = Fixture(
            new PoolFaultProfile(
                timeoutProbability: 1,
                medianLateSuccessSeconds: 30));
        var request = Request(fixture.Pool.Key, 1);

        var timedOut = await fixture.Azure.CreateAsync(
            request,
            CancellationToken.None);
        var repeated = await fixture.Azure.CreateAsync(
            request,
            CancellationToken.None);
        fixture.Clock.Advance(TimeSpan.FromSeconds(31));
        var observations = await fixture.Azure.ObserveAsync(
            new ObserveVmsRequest(
                request.ExamId,
                request.Seat.Pool.SubscriptionId,
                request.Seat.Pool.Region,
                [request.Seat.Resources.VmName]),
            CancellationToken.None);

        Assert.IsFalse(timedOut.Succeeded);
        Assert.IsTrue(repeated.Succeeded);
        Assert.AreEqual(1, observations.Value!.Count);
        Assert.AreEqual(1, fixture.Azure.ExistingVmCount);
        Assert.AreEqual(0, fixture.Azure.DuplicateVmCount);
        Assert.AreEqual(1, fixture.Azure.Attempts.Count);
    }

    [TestMethod]
    public async Task Create_ExceedingAzureLimitReturns429()
    {
        var fixture = Fixture(PoolFaultProfile.Healthy);

        PortCallResult<ComputeOperationResult>? response = null;
        for (var number = 1; number <= 29; number++)
        {
            response = await fixture.Azure.CreateAsync(
                Request(fixture.Pool.Key, number),
                CancellationToken.None);
        }

        Assert.IsFalse(response!.Succeeded);
        Assert.AreEqual(429, response.HttpStatus);
        Assert.AreEqual(
            "SubscriptionRequestsThrottled",
            response.AzureErrorCode);
        Assert.IsTrue(response.RetryAfter > TimeSpan.Zero);
        Assert.AreEqual(1, fixture.Azure.NaturalThrottleCount);
    }

    [TestMethod]
    public async Task Observe_VmCanDegradeOnlyOnVirtualClock()
    {
        var fixture = Fixture(
            new PoolFaultProfile(
                medianCreateSeconds: 1,
                createLogSigma: 0,
                degradeAfterSeconds: 30));
        var request = Request(fixture.Pool.Key, 1);
        await fixture.Azure.CreateAsync(
            request,
            CancellationToken.None);
        fixture.Clock.Advance(TimeSpan.FromSeconds(20));
        var observationRequest = new ObserveVmsRequest(
            request.ExamId,
            request.Seat.Pool.SubscriptionId,
            request.Seat.Pool.Region,
            [request.Seat.Resources.VmName]);

        var healthy = await fixture.Azure.ObserveAsync(
            observationRequest,
            CancellationToken.None);
        fixture.Clock.Advance(TimeSpan.FromSeconds(11));
        var degraded = await fixture.Azure.ObserveAsync(
            observationRequest,
            CancellationToken.None);

        Assert.IsTrue(healthy.Value!.Single().IsOperational);
        Assert.IsFalse(degraded.Value!.Single().IsOperational);
    }

    [TestMethod]
    public async Task Create_QuotaCanExhaustAfterSuccessfulLimit()
    {
        var fixture = Fixture(
            new PoolFaultProfile(successfulCreateLimit: 1));

        var first = await fixture.Azure.CreateAsync(
            Request(fixture.Pool.Key, 1),
            CancellationToken.None);
        var second = await fixture.Azure.CreateAsync(
            Request(fixture.Pool.Key, 2),
            CancellationToken.None);

        Assert.IsTrue(first.Succeeded);
        Assert.IsFalse(second.Succeeded);
        Assert.AreEqual(
            "OperationNotAllowed",
            second.AzureErrorCode);
    }

    [TestMethod]
    public async Task ReadinessGateways_ObserveVirtualVm()
    {
        var fixture = Fixture(PoolFaultProfile.Healthy);
        var request = Request(fixture.Pool.Key, 1);
        await fixture.Azure.CreateAsync(request, CancellationToken.None);
        fixture.Clock.Advance(TimeSpan.FromMinutes(2));
        await fixture.Azure.ObserveAsync(
            new ObserveVmsRequest(
                request.ExamId,
                fixture.Pool.Key.SubscriptionId,
                fixture.Pool.Key.Region,
                [request.Seat.Resources.VmName]),
            CancellationToken.None);
        var avd = new SimulatedAvdGateway(
            fixture.Clock,
            fixture.Azure,
            fixture.Faults);
        var probe = new SimulatedProbeGateway(
            fixture.Clock,
            fixture.Azure,
            fixture.Faults);
        var identity = new SimulatedIdentityGateway(
            fixture.Clock,
            fixture.Azure,
            fixture.Faults);

        var avdResponse = await avd.ObserveAsync(
            new AvdObservationRequest(
                request.ExamId,
                [request.Seat]),
            CancellationToken.None);
        var probeResponse = await probe.ObserveAsync(
            new ProbeObservationRequest(
                request.ExamId,
                [request.Seat]),
            CancellationToken.None);
        var identityResponse = await identity.ObserveAsync(
            new ObserveIdentityRequest(
                request.ExamId,
                [request.Seat.Resources]),
            CancellationToken.None);

        Assert.IsTrue(avdResponse.Value!.Single().SessionHostReady);
        Assert.IsTrue(probeResponse.Value!.Single().Succeeded);
        Assert.IsTrue(
            identityResponse.Value!.Single().GroupMembershipConfirmed);
    }

    private static FixtureResult Fixture(PoolFaultProfile profile)
    {
        var pool = Pool();
        var faults = new ScenarioFaults(
            [(pool.Key, profile)]);
        var clock = new VirtualClock(Now);
        return new(
            pool,
            clock,
            faults,
            new SimulatedAzure(
                clock,
                [pool],
                faults,
                123));
    }

    private static CreateSeatRequest Request(
        PoolKey pool,
        int seatNumber) =>
        new(
            "exam-fault",
            Seat.Planned(
                "exam-fault",
                seatNumber,
                SeatRole.Exam,
                pool));

    private static PoolCapacityAnswer Pool() =>
        new(
            new PoolKey(
                "sub-test",
                "westeurope",
                "1",
                "Standard_D4s_v5"),
            "E5",
            "Dsv5",
            4_000,
            4,
            true,
            false,
            true,
            true,
            true,
            true,
            0.23m,
            "simulated",
            Now,
            Now,
            86_400);

    private static readonly DateTimeOffset Now =
        new(2035, 1, 1, 0, 0, 0, TimeSpan.Zero);

    private sealed record FixtureResult(
        PoolCapacityAnswer Pool,
        VirtualClock Clock,
        ScenarioFaults Faults,
        SimulatedAzure Azure);
}
