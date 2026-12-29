using Rise.Core;
using Rise.Core.Ports;

namespace Rise.EngineHost;

/// <summary>
/// The compute port of one run: at most <paramref name="maxVms"/> VM names,
/// writes only in the subscriptions of the configuration, and every failure
/// reported.
/// </summary>
public sealed class EngineHostComputeGateway(
    IComputeGateway inner,
    int maxVms,
    IEnumerable<string> subscriptionIds,
    Action<PoolKey, string?, string?> onFailure) : IComputeGateway
{
    private readonly HashSet<string> names = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> subscriptions = new(subscriptionIds, StringComparer.OrdinalIgnoreCase);

    /// <summary>The VM names that a create was sent for, failed ones included.</summary>
    public int IssuedVms
    {
        get
        {
            lock (names)
            {
                return names.Count;
            }
        }
    }

    public async Task<PortCallResult<ComputeOperationResult>> CreateAsync(
        CreateSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var pool = request.Seat.Pool;
        if (!subscriptions.Contains(pool.SubscriptionId))
        {
            return Refuse<ComputeOperationResult>(
                pool,
                "RiseScopePolicyDenied",
                "The subscription is not part of this run.");
        }

        if (!TryReserve(request.Seat.Resources.VmName))
        {
            return Refuse<ComputeOperationResult>(
                pool,
                "RiseVmLimitPolicyDenied",
                $"The run creates at most {maxVms} VMs.");
        }

        var result = await inner.CreateAsync(request, cancellationToken).ConfigureAwait(false);
        if (!result.Succeeded)
        {
            onFailure(pool, result.AzureErrorCode, result.AzureErrorMessage);
        }

        return result;
    }

    public Task<PortCallResult<IReadOnlyList<VmObservation>>> ObserveAsync(
        ObserveVmsRequest request,
        CancellationToken cancellationToken) =>
        inner.ObserveAsync(request, cancellationToken);

    public async Task<PortCallResult<VmObservation?>> ObserveOperationAsync(
        ObserveOperationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var result = await inner.ObserveOperationAsync(request, cancellationToken).ConfigureAwait(false);
        if (!result.Succeeded)
        {
            onFailure(request.Seat.Pool, result.AzureErrorCode, result.AzureErrorMessage);
        }
        else if (result.Value?.Error is { } error)
        {
            onFailure(request.Seat.Pool, error.Code, error.Message);
        }

        return result;
    }

    public Task<PortCallResult<bool>> DeleteSeatAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        return subscriptions.Contains(request.Seat.Pool.SubscriptionId)
            ? inner.DeleteSeatAsync(request, cancellationToken)
            : Task.FromResult(Refuse<bool>(
                request.Seat.Pool,
                "RiseScopePolicyDenied",
                "The subscription is not part of this run."));
    }

    // The VM resource group can hold the network of the customer, so a run never deletes one.
    public Task<PortCallResult<ComputeOperationResult>> DeleteResourceGroupAsync(
        DeleteResourceGroupRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        return Task.FromResult(Refuse<ComputeOperationResult>(
            request.Pool,
            "RiseScopePolicyDenied",
            "A run does not delete resource groups."));
    }

    private bool TryReserve(string vmName)
    {
        lock (names)
        {
            if (names.Contains(vmName))
            {
                return true;
            }

            if (names.Count >= maxVms)
            {
                return false;
            }

            names.Add(vmName);
            return true;
        }
    }

    private PortCallResult<T> Refuse<T>(PoolKey pool, string code, string message)
    {
        onFailure(pool, code, message);
        return new PortCallResult<T>(false, azureErrorCode: code, azureErrorMessage: message);
    }
}
