using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed record SimulatedAzureError(
    string Code,
    int Status,
    string Message,
    string? Target = null);

public sealed record SimulatedResponseHeaders(
    int StatusCode,
    long? RemainingSubscriptionReads = null,
    long? RemainingSubscriptionWrites = null,
    long? RemainingSubscriptionDeletes = null,
    string? RemainingComputeResource = null);

public sealed record SimulatedAttemptIdentity(
    int SeatNumber,
    int Attempt,
    string VmName,
    string Pool);

public static class SimulatedAzureErrors
{
    public static SimulatedAzureError QuotaExceeded(string region) =>
        new(
            "OperationNotAllowed",
            409,
            "Operation could not be completed as it results in exceeding approved "
            + "Total Regional Cores quota. Additional details - Deployment Model: "
            + $"Resource Manager, Location: {region}, Current Limit: 20, Current "
            + "Usage: 0, Additional Required: 96, (Minimum) New Limit Required: "
            + "96. Setup Alerts when Quota reaches threshold. Learn more at "
            + "https://aka.ms/quotamonitoringalerting . Submit a request for Quota "
            + "increase at https://aka.ms/ProdportalCRP/#blade/Microsoft_Azure_Capacity"
            + "/UsageAndQuota.ReactView/Parameters/"
            + "%7B%22subscriptionId%22:%2200000000-0000-0000-0000-000000000000%22,"
            + "%22command%22:%22openQuotaApprovalBlade%22,%22quotas%22:[%7B%22location"
            + "%22:%22westeurope%22,%22providerId%22:%22Microsoft.Compute%22,"
            + "%22resourceName%22:%22cores%22,%22quotaRequest%22:%7B%22properties"
            + "%22:%7B%22limit%22:96,%22unit%22:%22Count%22,%22name%22:%7B%22value"
            + "%22:%22cores%22%7D%7D%7D%7D]%7D by specifying parameters listed in "
            + "the ‘Details’ section for deployment to succeed. Please read more "
            + "about quota limits at https://docs.microsoft.com/en-us/azure/"
            + "azure-supportability/regional-quota-requests");

    public static SimulatedAzureError SkuNotAvailable(
        string region,
        string vmSize) =>
        new(
            "SkuNotAvailable",
            409,
            $"The requested VM size for resource 'Following SKUs have failed for "
            + $"Capacity Restrictions: {DisplayVmSize(vmSize)}' is currently not available in "
            + $"location '{region}'. Please try another size or deploy to a "
            + "different location or different zone. See "
            + "https://aka.ms/azureskunotavailable for details.",
            "vmSize");

    private static string DisplayVmSize(string vmSize)
    {
        var parts = vmSize
            .Trim()
            .Split(
                '_',
                StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length >= 2
            && parts[0].Equals(
                "standard",
                StringComparison.OrdinalIgnoreCase))
        {
            parts[0] = "Standard";
            parts[1] = parts[1].Length == 0
                ? parts[1]
                : char.ToUpperInvariant(parts[1][0])
                    + parts[1][1..];
        }

        return string.Join("_", parts);
    }

    public static SimulatedAzureError RequestDisallowedByPolicy(
        string vmName) =>
        new(
            "RequestDisallowedByPolicy",
            403,
            $"Resource '{vmName}' was disallowed by policy. Policy identifiers "
            + "identify the assignment and the allowed-location definition.");

    public static SimulatedAzureError AllocationFailed() =>
        new(
            "AllocationFailed",
            409,
            "Allocation failed. We do not have sufficient capacity for the "
            + "requested VM size in this region. Read more about improving "
            + "likelihood of allocation success at "
            + "https://aka.ms/allocation-guidance");

    public static SimulatedAzureError ZonalAllocationFailed() =>
        new(
            "ZonalAllocationFailed",
            409,
            "Allocation failed. We do not have sufficient capacity for the "
            + "requested VM size in this zone. Read more about improving "
            + "likelihood of allocation success at "
            + "https://aka.ms/allocation-guidance. Please note that allocation "
            + "failures can also arise if a proximity placement group is "
            + "associated with this VMSS.");
}

public sealed class SimulatedAzure :
    IComputeGateway,
    ICapacityProvider
{
    private static readonly SimulatedResponseHeaders ArmWriteHeaders =
        new(
            409,
            RemainingSubscriptionWrites: 799);

    private static readonly SimulatedResponseHeaders ComputeWriteHeaders =
        new(
            409,
            RemainingSubscriptionWrites: 799,
            RemainingComputeResource:
                "Microsoft.Compute/PutVMSubscriptionMaximum;1499,"
                + "Microsoft.Compute/PutVMResource;11");

    private readonly VirtualClock clock;
    private readonly long seed;
    private readonly ScenarioFaults faults;
    private readonly IReadOnlyDictionary<string, PoolCapacityAnswer> pools;
    private readonly IReadOnlyDictionary<string, PoolFaultProfile> profiles;
    private readonly Dictionary<string, SimulatedVm> vms =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, SimulatedVm> pending =
        new(StringComparer.Ordinal);
    private readonly List<(SimulatedVm Vm, DateTimeOffset DeletedAtUtc)>
        retired = [];
    private readonly Dictionary<string, OperationReference> operations =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, SimulatedFaultOutcome> outcomes =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, SimulatedAttemptIdentity> attempts =
        new(StringComparer.Ordinal);
    private readonly HashSet<string> physicalVmNamesEver =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> successfulCreates =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> attemptedCreates =
        new(StringComparer.Ordinal);
    private readonly Dictionary<GovernorCallKind, long> callCounts = [];
    private readonly Dictionary<string, SimulationRateBucket> rateBuckets =
        new(StringComparer.Ordinal);
    private readonly Dictionary<RateWindowKey, Queue<DateTimeOffset>>
        networkWindows = [];
    private readonly object sync = new();
    private long maximumExistingVms;

    public SimulatedAzure(
        VirtualClock clock,
        IEnumerable<PoolCapacityAnswer> pools,
        ScenarioFaults? faults = null,
        long seed = 0)
    {
        this.clock = clock
            ?? throw new ArgumentNullException(nameof(clock));
        ArgumentNullException.ThrowIfNull(pools);
        this.faults = faults ?? ScenarioFaults.None;
        this.seed = seed;
        this.pools = pools
            .ToDictionary(
                pool => pool.Key.StableId,
                pool => pool,
                StringComparer.Ordinal);
        profiles = this.pools.ToDictionary(
            pair => pair.Key,
            pair => this.faults.For(pair.Value.Key),
            StringComparer.Ordinal);
    }

    public long ThrottleCount { get; private set; }

    public long NaturalThrottleCount { get; private set; }

    public long ReadyVmDeleteCount { get; private set; }

    public SimulatedAzureError? LastError { get; private set; }

    public SimulatedResponseHeaders? LastResponseHeaders { get; private set; }

    public long ExistingVmCount
    {
        get
        {
            lock (sync)
            {
                return vms.Count;
            }
        }
    }

    public long DuplicateVmCount
    {
        get
        {
            lock (sync)
            {
                var groups = vms.Values
                    .Concat(pending.Values)
                    .GroupBy(vm => (vm.SeatNumber, vm.Attempt));
                return groups.Sum(group =>
                    Math.Max(0, group
                        .Select(vm => vm.VmName)
                        .Distinct(StringComparer.Ordinal)
                        .Count() - 1));
            }
        }
    }

    public long MaximumExistingVmCount => maximumExistingVms;

    public IReadOnlyList<SimulatedAttemptIdentity> Attempts
    {
        get
        {
            lock (sync)
            {
                return attempts.Values
                    .OrderBy(attempt => attempt.SeatNumber)
                    .ThenBy(attempt => attempt.Attempt)
                    .ThenBy(
                        attempt => attempt.VmName,
                        StringComparer.Ordinal)
                    .ToArray();
            }
        }
    }

    public long PhysicalVmCountEver
    {
        get
        {
            lock (sync)
            {
                return physicalVmNamesEver.Count;
            }
        }
    }

    public IReadOnlyList<SimulatedVmSnapshot> ActiveVmSnapshots
    {
        get
        {
            lock (sync)
            {
                PromotePending(clock.UtcNow);
                return vms.Values
                    .Concat(pending.Values)
                    .OrderBy(vm => vm.SeatNumber)
                    .ThenBy(vm => vm.Attempt)
                    .ThenBy(
                        vm => vm.VmName,
                        StringComparer.Ordinal)
                    .Select(vm => new SimulatedVmSnapshot(
                        vm.SeatNumber,
                        vm.Attempt,
                        vm.VmName,
                        vm.Pool.StableId,
                        vms.ContainsKey(vm.VmName)
                            && Observe(
                                vm,
                                clock.UtcNow).IsOperational))
                    .ToArray();
            }
        }
    }

    public IReadOnlyList<CallCount> CallsByKind
    {
        get
        {
            lock (sync)
            {
                return callCounts
                    .OrderBy(pair => pair.Key)
                    .Select(pair => new CallCount(pair.Key, pair.Value))
                    .ToArray();
            }
        }
    }

    public long DistinctAttemptCount
    {
        get
        {
            lock (sync)
            {
                return outcomes.Keys.Count;
            }
        }
    }

    public async Task<PortCallResult<ComputeOperationResult>> CreateAsync(
        CreateSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        lock (sync)
        {
            var pool = request.Seat.Pool;
            var costs = CreateCosts();
            RecordCalls(costs);
            if (!TryConsume(
                costs,
                pool,
                now,
                out var retryAfter,
                out var throttledKind))
            {
                NaturalThrottleCount++;
                ThrottleCount++;
                LastError = new(
                    "SubscriptionRequestsThrottled",
                    429,
                    "The subscription has reached the Azure request limit.");
                LastResponseHeaders = new(429);
                return Throttled<ComputeOperationResult>(
                    retryAfter,
                    throttledKind,
                    costs);
            }

            var name = request.Seat.Resources.VmName;
            var poolId = pool.StableId;
            attempts.TryAdd(
                $"{request.Seat.SeatNumber}:{request.Seat.Attempt}",
                new SimulatedAttemptIdentity(
                    request.Seat.SeatNumber,
                    request.Seat.Attempt,
                    name,
                    poolId));
            if (operations.TryGetValue(name, out var existing))
            {
                LastResponseHeaders = new(
                    202,
                    RemainingSubscriptionWrites: 799);
                return Succeeded(
                    new ComputeOperationResult(
                        existing,
                        ObservationIfMature(name, now)));
            }

            var attempt = attemptedCreates.GetValueOrDefault(poolId) + 1;
            attemptedCreates[poolId] = attempt;
            var profile = profiles.GetValueOrDefault(
                poolId,
                PoolFaultProfile.Healthy);
            if (profile.ThrottleEveryCreate is int every
                && attempt % every == 0)
            {
                ThrottleCount++;
                LastError = new(
                    "SubscriptionRequestsThrottled",
                    429,
                    "The subscription has reached the Azure request limit.");
                LastResponseHeaders = new(429);
                return Throttled<ComputeOperationResult>(
                    profile.ThrottleRetryAfter,
                    GovernorCallKind.ArmWrite,
                    costs);
            }

            var outcome = OutcomeFor(request, profile);
            outcomes[name] = outcome;
            if (outcome.Error is { } error)
            {
                if (error.Code == "OperationTimeout"
                    && outcome.LateSuccessAtUtc is { } readyAt)
                {
                    Schedule(request, readyAt);
                }

                LastError = error;
                LastResponseHeaders =
                    error.Code == "RequestDisallowedByPolicy"
                        ? new(error.Status)
                        : error.Code == "OperationNotAllowed"
                            ? ArmWriteHeaders with
                            {
                                StatusCode = error.Status,
                            }
                            : ComputeWriteHeaders with
                            {
                                StatusCode = error.Status,
                            };
                return Failure<ComputeOperationResult>(
                    error,
                    costs,
                    outcome.RetryAfter);
            }

            if (profile.SuccessfulCreateLimit is { } limit
                && successfulCreates.GetValueOrDefault(poolId) >= limit)
            {
                var quota = SimulatedAzureErrors.QuotaExceeded(pool.Region);
                LastError = quota;
                LastResponseHeaders = ArmWriteHeaders;
                return Failure<ComputeOperationResult>(
                    quota,
                    costs);
            }

            var successful = successfulCreates.GetValueOrDefault(poolId) + 1;
            successfulCreates[poolId] = successful;
            var random = new DeterministicRandom(
                seed,
                $"create-duration:{name}");
            var delay = random.LogNormalDelay(
                profile.MedianCreateSeconds,
                profile.CreateLogSigma);
            var provisioningReadyAt = now.Add(delay);
            var operation = new OperationReference(
                $"simulated-operation/{request.Seat.SeatNumber}/"
                + $"{request.Seat.Attempt}/{name}");
            operations[name] = operation;
            Schedule(request, provisioningReadyAt);
            LastResponseHeaders = new(
                202,
                RemainingSubscriptionWrites: 799,
                RemainingComputeResource:
                ComputeWriteHeaders.RemainingComputeResource);
            return Succeeded(
                new ComputeOperationResult(operation, null));
        }
    }

    public async Task<PortCallResult<IReadOnlyList<VmObservation>>>
        ObserveAsync(
            ObserveVmsRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        lock (sync)
        {
            var costs = ObserveCosts();
            RecordCalls(costs);
            var pool = pools.Values.FirstOrDefault(pool =>
                pool.Key.SubscriptionId == request.SubscriptionId
                && pool.Key.Region == request.Region);
            if (pool is null)
            {
                return Succeeded<IReadOnlyList<VmObservation>>([]);
            }

            if (!TryConsume(
                costs,
                pool.Key,
                now,
                out var retryAfter,
                out var throttledKind))
            {
                NaturalThrottleCount++;
                ThrottleCount++;
                LastResponseHeaders = new(429);
                return Throttled<IReadOnlyList<VmObservation>>(
                    retryAfter,
                    throttledKind,
                    costs);
            }

            PromotePending(now);
            var names = request.VmNames.ToHashSet(
                StringComparer.Ordinal);
            var observations = vms.Values
                .Where(vm => names.Contains(vm.VmName))
                .Select(vm => Observe(vm, now))
                .OrderBy(
                    observation => observation.VmName,
                    StringComparer.Ordinal)
                .ToArray();
            LastResponseHeaders = new(
                200,
                RemainingSubscriptionReads: 1499);
            return new PortCallResult<IReadOnlyList<VmObservation>>(
                true,
                observations,
                httpStatus: 200,
                remainingArmReadCalls: 1499,
                callCosts: costs);
        }
    }

    public async Task<PortCallResult<VmObservation?>>
        ObserveOperationAsync(
            ObserveOperationRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        lock (sync)
        {
            var costs = new[]
            {
                new GovernorCallCost(
                    GovernorCallKind.ComputeOperationRead,
                    1),
            };
            RecordCalls(costs);
            if (!TryConsume(
                costs,
                request.Seat.Pool,
                now,
                out var retryAfter,
                out var throttledKind))
            {
                NaturalThrottleCount++;
                ThrottleCount++;
                LastResponseHeaders = new(429);
                return Throttled<VmObservation?>(
                    retryAfter,
                    throttledKind,
                    costs);
            }

            PromotePending(now);
            var observation = vms.TryGetValue(
                request.Seat.Resources.VmName,
                out var vm)
                ? Observe(vm, now)
                : null;
            LastResponseHeaders = new(200);
            return new PortCallResult<VmObservation?>(
                true,
                observation,
                httpStatus: 200,
                callCosts: costs);
        }
    }

    public async Task<PortCallResult<bool>> DeleteSeatAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        lock (sync)
        {
            var costs = DeleteCosts();
            var pool = request.Resources.Pool ?? request.Seat.Pool;
            RecordCalls(costs);
            if (!TryConsume(
                costs,
                pool,
                now,
                out var retryAfter,
                out var throttledKind))
            {
                NaturalThrottleCount++;
                ThrottleCount++;
                LastResponseHeaders = new(429);
                return Throttled<bool>(
                    retryAfter,
                    throttledKind,
                    costs);
            }

            if (request.Seat.State == SeatState.Ready
                && request.Resources == request.Seat.Resources)
            {
                ReadyVmDeleteCount++;
            }

            if (vms.Remove(
                request.Resources.VmName,
                out var removed))
            {
                retired.Add((removed, now));
            }

            pending.Remove(request.Resources.VmName);
            operations.Remove(request.Resources.VmName);
            LastResponseHeaders = new(
                202,
                RemainingSubscriptionDeletes: 799);
            return new PortCallResult<bool>(
                true,
                true,
                httpStatus: 202,
                remainingArmDeleteCalls: 799,
                callCosts: costs);
        }
    }

    public async Task<PortCallResult<ComputeOperationResult>>
        DeleteResourceGroupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        var now = await clock
            .GetUtcNowAsync(cancellationToken)
            .ConfigureAwait(false);
        lock (sync)
        {
            var costs = new[]
            {
                new GovernorCallCost(GovernorCallKind.ArmDelete, 1),
            };
            RecordCalls(costs);
            if (!TryConsume(
                costs,
                request.Pool,
                now,
                out var retryAfter,
                out var throttledKind))
            {
                NaturalThrottleCount++;
                ThrottleCount++;
                return Throttled<ComputeOperationResult>(
                    retryAfter,
                    throttledKind,
                    costs);
            }

            var names = vms.Values
                .Where(vm => vm.Pool == request.Pool)
                .Select(vm => vm.VmName)
                .Concat(
                    pending.Values
                        .Where(vm => vm.Pool == request.Pool)
                        .Select(vm => vm.VmName))
                .Distinct(StringComparer.Ordinal)
                .ToArray();
            foreach (var name in names)
            {
                if (vms.Remove(name, out var removed))
                {
                    retired.Add((removed, now));
                }

                pending.Remove(name);
                operations.Remove(name);
            }

            return Succeeded(
                new ComputeOperationResult(null, null));
        }
    }

    public Task<PortCallResult<IReadOnlyList<PoolCapacityAnswer>>> GetAsync(
        CapacityRequest request,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var now = clock.UtcNow;
        lock (sync)
        {
            var pool = request.Pools
                .Select(key => pools.GetValueOrDefault(key.StableId))
                .FirstOrDefault(item => item is not null)
                ?? pools.Values.OrderBy(
                    item => item.Key.StableId,
                    StringComparer.Ordinal).First();
            var costs = new[]
            {
                new GovernorCallCost(GovernorCallKind.ArmRead, 1),
            };
            RecordCalls(costs);
            if (!TryConsume(
                costs,
                pool.Key,
                now,
                out var retryAfter,
                out var throttledKind))
            {
                NaturalThrottleCount++;
                ThrottleCount++;
                return Task.FromResult(
                    Throttled<IReadOnlyList<PoolCapacityAnswer>>(
                        retryAfter,
                        throttledKind,
                        costs));
            }

            var values = request.Pools
                .Select(key => pools.GetValueOrDefault(key.StableId))
                .Where(value => value is not null)
                .Select(value => value!)
                .OrderBy(
                    value => value.Key.StableId,
                    StringComparer.Ordinal)
                .ToArray();
            LastResponseHeaders = new(
                200,
                RemainingSubscriptionReads: 1499);
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<PoolCapacityAnswer>>(
                    true,
                    values,
                    httpStatus: 200,
                    remainingArmReadCalls: 1499,
                    callCosts: costs));
        }
    }

    public bool HasOperationalVm(string vmName)
    {
        lock (sync)
        {
            return vms.TryGetValue(vmName, out var vm)
                && Observe(vm, clock.UtcNow).IsOperational;
        }
    }

    internal DateTimeOffset? OperationalSinceUtc(string vmName)
    {
        lock (sync)
        {
            PromotePending(clock.UtcNow);
            return vms.TryGetValue(vmName, out var vm)
                && Observe(vm, clock.UtcNow).IsOperational
                    ? vm.ReadyAtUtc
                    : null;
        }
    }

    public bool HasVm(string vmName)
    {
        lock (sync)
        {
            return vms.ContainsKey(vmName);
        }
    }

    public (decimal VmHours, decimal CostUsd) UsageThrough(
        DateTimeOffset endUtc)
    {
        lock (sync)
        {
            PromotePending(endUtc);
            var vmHours = 0m;
            var cost = 0m;
            foreach (var item in retired)
            {
                var end = item.DeletedAtUtc > endUtc
                    ? endUtc
                    : item.DeletedAtUtc;
                var hours = (decimal)Math.Max(
                    0,
                    (end - item.Vm.ReadyAtUtc).TotalSeconds) / 3600m;
                vmHours += hours;
                cost += hours * pools[item.Vm.Pool.StableId]
                    .PricePerHourUsd;
            }

            foreach (var vm in vms.Values.Concat(pending.Values))
            {
                var start = vm.ReadyAtUtc > endUtc
                    ? endUtc
                    : vm.ReadyAtUtc;
                var hours = (decimal)Math.Max(
                    0,
                    (endUtc - start).TotalSeconds) / 3600m;
                vmHours += hours;
                cost += hours * pools[vm.Pool.StableId]
                    .PricePerHourUsd;
            }

            return (vmHours, cost);
        }
    }

    private SimulatedFaultOutcome OutcomeFor(
        CreateSeatRequest request,
        PoolFaultProfile profile)
    {
        var seat = request.Seat;
        var stable = $"fault:{seat.ExamId}:{seat.SeatNumber}:"
            + $"{seat.Attempt}:{seat.Pool.StableId}";
        var random = new DeterministicRandom(seed, stable);
        var persistent = profile.PersistentFault;
        var error = persistent switch
        {
            PersistentPoolFault.QuotaExhausted =>
                SimulatedAzureErrors.QuotaExceeded(seat.Pool.Region),
            PersistentPoolFault.SkuNotAvailable =>
                SimulatedAzureErrors.SkuNotAvailable(
                    seat.Pool.Region,
                    seat.Pool.VmSize),
            PersistentPoolFault.PolicyDenied =>
                SimulatedAzureErrors.RequestDisallowedByPolicy(
                    seat.Resources.VmName),
            PersistentPoolFault.AllocationFailed =>
                SimulatedAzureErrors.AllocationFailed(),
            PersistentPoolFault.ZonalAllocationFailed =>
                SimulatedAzureErrors.ZonalAllocationFailed(),
            _ => null,
        };
        if (error is not null)
        {
            return new(error, null, null);
        }

        var probability = random.NextDouble();
        if (seat.Attempt == 1
            && probability < profile.TimeoutProbability)
        {
            var retryAfter = TimeSpan.FromSeconds(15);
            var lateAt = clock.UtcNow.Add(
                random.LogNormalDelay(
                    profile.MedianLateSuccessSeconds,
                    profile.LateSuccessLogSigma));
            return new(
                new(
                    "OperationTimeout",
                    504,
                    "The simulated Azure operation timed out while its result "
                    + "remained uncertain."),
                retryAfter,
                lateAt);
        }

        if (seat.Attempt == 1
            && probability
                < profile.TimeoutProbability
                    + profile.FirstAttemptFailureProbability)
        {
            return new(
                SimulatedAzureErrors.AllocationFailed(),
                null,
                null);
        }

        probability = random.NextDouble();
        if (probability < profile.LateSuccessProbability
            && seat.Attempt == 1)
        {
            var lateAt = clock.UtcNow.Add(
                random.LogNormalDelay(
                    profile.MedianLateSuccessSeconds,
                    profile.LateSuccessLogSigma));
            return new(
                new(
                    "OperationTimeout",
                    504,
                    "The simulated Azure operation timed out while its result "
                    + "remained uncertain."),
                TimeSpan.FromSeconds(15),
                lateAt);
        }

        probability = random.NextDouble();
        if (probability < profile.AllocationFailureProbability)
        {
            return new(
                SimulatedAzureErrors.AllocationFailed(),
                null,
                null);
        }

        if (probability
            < profile.AllocationFailureProbability
                + profile.ZonalAllocationFailureProbability)
        {
            return new(
                SimulatedAzureErrors.ZonalAllocationFailed(),
                null,
                null);
        }

        return new(null, null, null);
    }

    private void Schedule(
        CreateSeatRequest request,
        DateTimeOffset readyAtUtc)
    {
        var profile = profiles.GetValueOrDefault(
            request.Seat.Pool.StableId,
            PoolFaultProfile.Healthy);
        var vm = new SimulatedVm(
            request.Seat.SeatNumber,
            request.Seat.Attempt,
            request.Seat.Resources.VmName,
            request.Seat.Pool,
            readyAtUtc,
            profile.DegradeAfterSeconds is { } degrade
                ? readyAtUtc.AddSeconds(degrade)
                : null);
        pending[vm.VmName] = vm;
        physicalVmNamesEver.Add(vm.VmName);
        if (!operations.ContainsKey(vm.VmName))
        {
            operations[vm.VmName] = new OperationReference(
                $"simulated-operation/{vm.SeatNumber}/{vm.Attempt}/{vm.VmName}");
        }
    }

    private void PromotePending(DateTimeOffset now)
    {
        foreach (var pair in pending
            .Where(pair => pair.Value.ReadyAtUtc <= now)
            .OrderBy(pair => pair.Key, StringComparer.Ordinal)
            .ToArray())
        {
            pending.Remove(pair.Key);
            vms[pair.Key] = pair.Value;
            maximumExistingVms = Math.Max(
                maximumExistingVms,
                vms.Count);
        }
    }

    private static VmObservation Observe(
        SimulatedVm vm,
        DateTimeOffset now)
    {
        var degraded = vm.DegradeAtUtc is { } at
            && now >= at;
        return new VmObservation(
            vm.VmName,
            degraded ? "Succeeded" : "Succeeded",
            degraded ? "Stopped" : "Running",
            observedAtUtc: now);
    }

    private VmObservation? ObservationIfMature(
        string vmName,
        DateTimeOffset now)
    {
        PromotePending(now);
        return vms.TryGetValue(vmName, out var vm)
            ? Observe(vm, now)
            : null;
    }

    private static GovernorCallCost[] CreateCosts() =>
    [
        new(GovernorCallKind.ArmWrite, 7),
        new(GovernorCallKind.NetworkWriteOrDelete, 1),
        new(GovernorCallKind.ComputePutVm, 1),
        new(GovernorCallKind.ComputeUpdateVm, 4),
    ];

    private static GovernorCallCost[] ObserveCosts() =>
    [
        new(GovernorCallKind.ArmRead, 1),
        new(GovernorCallKind.ComputeHighCostGet, 1),
    ];

    private static GovernorCallCost[] DeleteCosts() =>
    [
        new(GovernorCallKind.ArmDelete, 1),
        new(GovernorCallKind.NetworkWriteOrDelete, 1),
        new(GovernorCallKind.ComputeDeleteVm, 1),
    ];

    private void RecordCalls(IEnumerable<GovernorCallCost> costs)
    {
        foreach (var cost in costs)
        {
            callCounts[cost.Kind] =
                callCounts.GetValueOrDefault(cost.Kind)
                + cost.Count;
        }
    }

    private bool TryConsume(
        IReadOnlyCollection<GovernorCallCost> costs,
        PoolKey pool,
        DateTimeOffset now,
        out TimeSpan retryAfter,
        out GovernorCallKind throttledKind)
    {
        retryAfter = TimeSpan.Zero;
        throttledKind = default;
        var requested = costs
            .OrderBy(cost => cost.Kind)
            .Select(cost => (
                Cost: cost,
                Limit: SimulationRateLimit.For(cost.Kind),
                BucketKey: RateBucketKey(
                    pool,
                    cost.Kind)))
            .ToArray();
        foreach (var item in requested)
        {
            if (item.Limit.Window is { } window)
            {
                var key = new RateWindowKey(
                    item.BucketKey,
                    item.Cost.Kind);
                if (!networkWindows.TryGetValue(key, out var entries))
                {
                    entries = new();
                    networkWindows[key] = entries;
                }

                while (entries.Count > 0
                    && entries.Peek() <= now - window)
                {
                    entries.Dequeue();
                }

                if (entries.Sum(entry => 1) + item.Cost.Count
                    > item.Limit.Capacity)
                {
                    throttledKind = item.Cost.Kind;
                    var release = entries
                        .Skip(Math.Max(
                            0,
                            entries.Count + item.Cost.Count
                            - item.Limit.Capacity
                            - 1))
                        .FirstOrDefault();
                    retryAfter = release == default
                        ? TimeSpan.FromSeconds(1)
                        : release + window - now;
                    return false;
                }

                continue;
            }

            if (!rateBuckets.TryGetValue(
                item.BucketKey,
                out var bucket))
            {
                bucket = new SimulationRateBucket(
                    item.Limit.Capacity,
                    item.Limit.RefillPerSecond,
                    now);
                rateBuckets[item.BucketKey] = bucket;
            }

            bucket.Refill(
                now,
                item.Limit.Capacity);
            if (bucket.Tokens < item.Cost.Count)
            {
                throttledKind = item.Cost.Kind;
                retryAfter = TimeSpan.FromSeconds(
                    Math.Ceiling(
                        (item.Cost.Count - bucket.Tokens)
                        / item.Limit.RefillPerSecond));
                return false;
            }
        }

        foreach (var item in requested)
        {
            if (item.Limit.Window is { } window)
            {
                var key = new RateWindowKey(
                    item.BucketKey,
                    item.Cost.Kind);
                for (var index = 0; index < item.Cost.Count; index++)
                {
                    networkWindows[key].Enqueue(now);
                }

                continue;
            }

            rateBuckets[item.BucketKey].Consume(item.Cost.Count);
        }

        return true;
    }

    private static string RateBucketKey(
        PoolKey pool,
        GovernorCallKind kind) =>
        string.Join(
            "|",
            pool.SubscriptionId,
            GovernorUsesRegion(kind) ? pool.Region : string.Empty,
            kind);

    private static bool GovernorUsesRegion(
        GovernorCallKind kind) =>
        kind is not GovernorCallKind.ArmRead
            and not GovernorCallKind.ArmWrite
            and not GovernorCallKind.ArmDelete;

    private static PortCallResult<T> Succeeded<T>(T value) =>
        new(
            true,
            value,
            httpStatus: 202);

    private static PortCallResult<T> Failure<T>(
        SimulatedAzureError error,
        IReadOnlyCollection<GovernorCallCost> costs,
        TimeSpan? retryAfter = null) =>
        new(
            false,
            azureErrorCode: error.Code,
            azureErrorMessage: error.Message,
            httpStatus: error.Status,
            retryAfter: retryAfter,
            remainingArmWriteCalls:
                error.Code == "RequestDisallowedByPolicy"
                    ? null
                    : 799,
            callCosts: costs);

    private static PortCallResult<T> Throttled<T>(
        TimeSpan retryAfter,
        GovernorCallKind callKind,
        IReadOnlyCollection<GovernorCallCost> costs) =>
        new(
            false,
            azureErrorCode: "SubscriptionRequestsThrottled",
            azureErrorMessage:
                "The subscription has reached the Azure request limit.",
            httpStatus: 429,
            retryAfter: retryAfter > TimeSpan.Zero
                ? retryAfter
                : TimeSpan.FromSeconds(1),
            callCosts: costs);

    private sealed record SimulatedVm(
        int SeatNumber,
        int Attempt,
        string VmName,
        PoolKey Pool,
        DateTimeOffset ReadyAtUtc,
        DateTimeOffset? DegradeAtUtc);

    private sealed record SimulatedFaultOutcome(
        SimulatedAzureError? Error,
        TimeSpan? RetryAfter,
        DateTimeOffset? LateSuccessAtUtc);

    private readonly record struct RateWindowKey(
        string BucketKey,
        GovernorCallKind Kind);
}

internal sealed class SimulationRateBucket
{
    public SimulationRateBucket(
        double tokens,
        double refillPerSecond,
        DateTimeOffset updatedAtUtc)
    {
        Tokens = tokens;
        RefillPerSecond = refillPerSecond;
        UpdatedAtUtc = updatedAtUtc;
    }

    public double Tokens { get; private set; }

    public double RefillPerSecond { get; }

    public DateTimeOffset UpdatedAtUtc { get; private set; }

    public void Refill(DateTimeOffset nowUtc, double capacity)
    {
        if (nowUtc <= UpdatedAtUtc)
        {
            return;
        }

        Tokens = Math.Min(
            capacity,
            Tokens
                + (nowUtc - UpdatedAtUtc).TotalSeconds
                    * RefillPerSecond);
        UpdatedAtUtc = nowUtc;
    }

    public void Consume(int count)
    {
        Tokens = Math.Max(0, Tokens - count);
    }
}

internal sealed record SimulationRateLimit(
    int Capacity,
    double RefillPerSecond,
    TimeSpan? Window = null)
{
    public static SimulationRateLimit For(GovernorCallKind kind) =>
        kind switch
        {
            GovernorCallKind.ArmRead =>
                new(250, 25),
            GovernorCallKind.ArmWrite =>
                new(200, 10),
            GovernorCallKind.ArmDelete =>
                new(200, 10),
            GovernorCallKind.NetworkRead =>
                new(10_000, 10_000d / 300, TimeSpan.FromSeconds(300)),
            GovernorCallKind.NetworkWriteOrDelete =>
                new(1_000, 1_000d / 300, TimeSpan.FromSeconds(300)),
            GovernorCallKind.ComputePutVm =>
                new(1_500, 500d / 60),
            GovernorCallKind.ComputeUpdateVm =>
                new(1_500, 500d / 60),
            GovernorCallKind.ComputeDeleteVm =>
                new(1_500, 500d / 60),
            GovernorCallKind.ComputeHighCostGet =>
                new(900, 300d / 60),
            GovernorCallKind.ComputeOperationRead =>
                new(15_000, 5_000d / 60),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };
}
