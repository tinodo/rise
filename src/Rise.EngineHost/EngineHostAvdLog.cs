using System.Globalization;
using Rise.Core.Ports;

namespace Rise.EngineHost;

/// <summary>Logs every change in the AVD state of a VM, so a lost health check can be explained.</summary>
internal sealed class EngineHostAvdLog(IAvdGateway inner, DateTimeOffset startedAt, Action<string> log) : IAvdGateway
{
    private readonly Dictionary<string, string> states = new(StringComparer.Ordinal);

    public async Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        AvdObservationRequest request,
        CancellationToken cancellationToken)
    {
        var result = await inner.ObserveAsync(request, cancellationToken).ConfigureAwait(false);
        foreach (var observation in result.Value ?? [])
        {
            if (observation.Status is null)
            {
                continue;
            }

            var state = $"status={observation.Status} ready={(observation.SessionHostReady ? "yes" : "no")}"
                + (observation.FailedHealthChecks is null ? string.Empty : $" failed={observation.FailedHealthChecks}");
            lock (states)
            {
                if (states.GetValueOrDefault(observation.VmName) == state)
                {
                    continue;
                }

                states[observation.VmName] = state;
                log(string.Create(
                    CultureInfo.InvariantCulture,
                    $"t={(observation.ObservedAtUtc - startedAt).TotalSeconds:F0}s avd {observation.VmName} {state}"));
            }
        }

        return result;
    }
}
