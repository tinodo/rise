using System.Globalization;
using Rise.Core.Ports;

namespace Rise.EngineHost;

/// <summary>
/// Logs every change in the AVD state of a VM, with the age of its last
/// heartbeat, so a lost health check can be explained.
/// </summary>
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

            var age = observation.LastHeartbeatUtc is { } beat
                ? (observation.ObservedAtUtc - beat).TotalSeconds
                : (double?)null;
            var state = $"status={observation.Status} ready={(observation.SessionHostReady ? "yes" : "no")}";
            var heartbeat = age is { } seconds
                ? string.Create(CultureInfo.InvariantCulture, $"{seconds:F0}s")
                : "none";
            var failed = observation.FailedHealthChecks is null
                ? string.Empty
                : $" failed={observation.FailedHealthChecks}";
            // The age is grouped, so a heartbeat that keeps coming writes no new line.
            var key = $"{state}{failed} {AgeClass(age)}";
            lock (states)
            {
                if (states.GetValueOrDefault(observation.VmName) == key)
                {
                    continue;
                }

                states[observation.VmName] = key;
                log(string.Create(
                    CultureInfo.InvariantCulture,
                    $"t={(observation.ObservedAtUtc - startedAt).TotalSeconds:F0}s avd {observation.VmName} {state} heartbeat={heartbeat}{failed}"));
            }
        }

        return result;
    }

    private static int AgeClass(double? seconds) => seconds switch
    {
        null => 0,
        <= 120 => 1,
        <= 600 => 2,
        _ => 3,
    };
}
