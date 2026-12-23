namespace Rise.Core.Selection;

/// <summary>
/// What the collector reads, with GET requests only, about a designated
/// subnet and its virtual network: the state of the subnet, its
/// delegations, the custom DNS servers and the peerings that are not
/// connected or not in sync. This is a read of the control plane. It says
/// nothing about routes, DNS answers or firewall rules: only a canary
/// proves those.
/// </summary>
public sealed record SubnetIntake
{
    /// <summary>The provisioning state of a subnet that is ready.</summary>
    public const string Succeeded = "Succeeded";

    /// <summary>
    /// The state that the collector writes when Azure gives none. It is not
    /// Succeeded, so the subnet does not take part.
    /// </summary>
    public const string UnknownState = "Unknown";

    /// <summary>
    /// The name that stands for a delegation without a service name. The
    /// delegation still counts.
    /// </summary>
    public const string UnknownService = "unknown";

    public SubnetIntake(
        string provisioningState,
        IEnumerable<string>? delegations = null,
        int customDnsServers = 0,
        int peeringsNotInSync = 0)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(provisioningState);
        ArgumentOutOfRangeException.ThrowIfNegative(customDnsServers);
        ArgumentOutOfRangeException.ThrowIfNegative(peeringsNotInSync);
        ProvisioningState = provisioningState.Trim();
        Delegations = RecordLists.Copy(
            (delegations ?? [])
                .Select(service => string.IsNullOrWhiteSpace(service)
                    ? UnknownService
                    : service.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .Order(StringComparer.OrdinalIgnoreCase));
        CustomDnsServers = customDnsServers;
        PeeringsNotInSync = peeringsNotInSync;
    }

    /// <summary>The provisioning state of the subnet in Azure.</summary>
    public string ProvisioningState { get; }

    /// <summary>The services that the subnet is delegated to.</summary>
    public IReadOnlyList<string> Delegations { get; }

    /// <summary>
    /// The number of custom DNS servers of the virtual network. The
    /// addresses are not kept: they belong to the customer.
    /// </summary>
    public int CustomDnsServers { get; }

    /// <summary>
    /// The number of peerings of the virtual network that are not
    /// connected or not fully in sync.
    /// </summary>
    public int PeeringsNotInSync { get; }

    public bool IsSucceeded =>
        string.Equals(
            ProvisioningState,
            Succeeded,
            StringComparison.OrdinalIgnoreCase);

    /// <summary>
    /// A delegated subnet is for the service that it is delegated to. Whether
    /// a VM may use it depends on the service and no single source says so,
    /// so RISE does not place VMs there.
    /// </summary>
    public bool IsDelegated => Delegations.Count > 0;

    /// <summary>True when the intake stops the subnet from taking part.</summary>
    public bool Blocks => !IsSucceeded || IsDelegated;
}
