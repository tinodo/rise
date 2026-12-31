using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.EngineHost;

/// <summary>The real Azure adapters of one run.</summary>
public static class AzureEnginePorts
{
    public static EngineHostPorts Create(EngineHostSetup setup, string eventsPath)
    {
        ArgumentNullException.ThrowIfNull(setup);
        ArgumentException.ThrowIfNullOrWhiteSpace(eventsPath);
        var subscriptions = setup.Scopes
            .Select(scope => scope.SubscriptionId)
            .Append(setup.HostPoolResourceId.Split('/', StringSplitOptions.RemoveEmptyEntries)[1])
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToArray();
        var subscription = subscriptions[0];
        var token = Environment.GetEnvironmentVariable(RiseArmCredentialFactory.AccessTokenEnvironmentVariable);
        ArmHttpClient Client(string? allowedSubscription) => new(
            RiseArmCredentialFactory.Create(subscription, token),
            allowedSubscriptionId: allowedSubscription,
            refreshCredentialFactory: string.IsNullOrWhiteSpace(token)
                ? () => RiseArmCredentialFactory.Create(subscription, accessToken: null)
                : null);
        var client = Client(subscriptions.Length == 1 ? subscription : null);
        ArmHttpClient? hub = null;
        AzureExamEgressGateway? egress = null;
        if (setup.Config.Firewall is { } firewall)
        {
            // The central firewall is in the hub, often another subscription than the exam VMs.
            hub = Client(null);
            egress = new AzureExamEgressGateway(
                hub,
                new AzureExamEgressSettings(
                    firewall.PolicyId,
                    firewall.PriorityFrom,
                    firewall.PriorityTo,
                    firewall.AcceptedRules,
                    firewall.AllowedDirectServiceTags));
        }

        var profiles = new AzureSkuProfileStore();
        var capacity = new AzureCapacityProvider(
            client,
            setup.Scopes,
            profiles,
            new AzureCapacityProviderOptions(
                fallbackPricesPerVmSize: setup.FallbackPricesPerVmSize,
                equivalenceClass: EngineHostComposer.EquivalenceClass));
        var hostPools = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            [setup.Config.ExamId] = setup.HostPoolResourceId,
        };
        var readiness = setup.Config.AvdReadiness;
        var avd = new AzureAvdGateway(
            client,
            hostPools,
            setup.Scopes,
            new AzureAvdReadinessOptions
            {
                MaximumHeartbeatAge = readiness.MaximumHeartbeatAgeMinutes is { } minutes
                    ? TimeSpan.FromMinutes(minutes)
                    : null,
                AcceptNeedsAssistance = readiness.AcceptNeedsAssistance,
            });
        var hostSteps = new HostStepPorts(
            new AzureVmLifecycleGateway(client, setup.Scopes),
            new AzureGuestGateway(client, setup.Scopes),
            new AzureAvdCommandGateway(client, hostPools),
            new AzureAvdExamObjectsGateway(
                client,
                new Dictionary<string, AzureAvdExamObjects>(StringComparer.Ordinal)
                {
                    [setup.Config.ExamId] = setup.ExamObjects,
                }));
        var ports = new EnginePorts(
            new AsyncSystemClock(),
            new InMemorySeatStore(),
            new AzureComputeGateway(client, setup.Scopes, profiles),
            capacity,
            avd,
            new NoProbeGateway(),
            new DisabledIdentityGateway(),
            new JsonLinesEventSink(eventsPath),
            hostSteps,
            (pool, code, message) => capacity.InvalidateAfterFailure(pool, code, message),
            egress);
        return new EngineHostPorts(ports, new Clients(client, hub));
    }

    private sealed class Clients(params IDisposable?[] items) : IDisposable
    {
        public void Dispose()
        {
            foreach (var item in items)
            {
                item?.Dispose();
            }
        }
    }

    // With host steps the proof of a host comes from the steps, so the engine asks for no probe.
    private sealed class NoProbeGateway : IProbeGateway
    {
        public Task<PortCallResult<IReadOnlyList<ProbeObservation>>> ObserveAsync(
            ProbeObservationRequest request,
            CancellationToken cancellationToken) =>
            Task.FromResult(new PortCallResult<IReadOnlyList<ProbeObservation>>(true, []));
    }
}
