using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.EngineHost;

/// <summary>The real Azure adapters of one run or cleanup.</summary>
public static class AzureEnginePorts
{
    public static EngineHostPorts Create(EngineHostSetup setup, string eventsPath)
    {
        ArgumentNullException.ThrowIfNull(setup);
        ArgumentException.ThrowIfNullOrWhiteSpace(eventsPath);
        var clients = new ArmClients(
            setup.Scopes.Select(scope => scope.SubscriptionId),
            setup.HostPoolResourceId,
            setup.Config.Firewall);
        var client = clients.Exam;
        var profiles = new AzureSkuProfileStore();
        var capacity = new AzureCapacityProvider(
            client,
            setup.Scopes,
            profiles,
            new AzureCapacityProviderOptions(
                fallbackPricesPerVmSize: setup.FallbackPricesPerVmSize,
                equivalenceClass: EngineHostComposer.EquivalenceClass));
        var hostPools = HostPools(setup.Config.ExamId, setup.HostPoolResourceId);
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
            ExamObjectsGateway(client, setup.Config.ExamId, setup.ExamObjects));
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
            clients.Egress);
        return new EngineHostPorts(ports, clients);
    }

    public static EngineHostCleanupPorts CreateCleanup(EngineHostCleanupSetup setup)
    {
        ArgumentNullException.ThrowIfNull(setup);
        var clients = new ArmClients(
            setup.Scopes.Select(scope => scope.SubscriptionId),
            setup.HostPoolResourceId,
            setup.Config.Firewall);
        var client = clients.Exam;
        var hostPools = HostPools(setup.Config.ExamId, setup.HostPoolResourceId);
        var ports = new CleanupPorts(
            new AzureExamCleanupGateway(client, setup.Scopes, hostPools),
            new AzureAvdCommandGateway(client, hostPools),
            ExamObjectsGateway(client, setup.Config.ExamId, setup.ExamObjects),
            clients.Egress);
        return new EngineHostCleanupPorts(ports, clients);
    }

    private static Dictionary<string, string> HostPools(string examId, string hostPoolResourceId) =>
        new(StringComparer.Ordinal) { [examId] = hostPoolResourceId };

    private static AzureAvdExamObjectsGateway ExamObjectsGateway(
        ArmHttpClient client,
        string examId,
        AzureAvdExamObjects objects) =>
        new(client, new Dictionary<string, AzureAvdExamObjects>(StringComparer.Ordinal) { [examId] = objects });

    // The client for the exam subscriptions and, for the central firewall, one for the hub.
    private sealed class ArmClients : IDisposable
    {
        private readonly ArmHttpClient? hub;

        public ArmClients(
            IEnumerable<string> examSubscriptions,
            string hostPoolResourceId,
            EngineHostFirewallConfig? firewall)
        {
            var subscriptions = examSubscriptions
                .Append(hostPoolResourceId.Split('/', StringSplitOptions.RemoveEmptyEntries)[1])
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
            Exam = Client(subscriptions.Length == 1 ? subscription : null);
            if (firewall is not null)
            {
                // The central firewall is in the hub, often another subscription than the exam VMs.
                hub = Client(null);
                Egress = new AzureExamEgressGateway(
                    hub,
                    new AzureExamEgressSettings(
                        firewall.PolicyId,
                        firewall.PriorityFrom,
                        firewall.PriorityTo,
                        firewall.AcceptedRules,
                        firewall.AllowedDirectServiceTags));
            }
        }

        public ArmHttpClient Exam { get; }

        public AzureExamEgressGateway? Egress { get; }

        public void Dispose()
        {
            Exam.Dispose();
            hub?.Dispose();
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
