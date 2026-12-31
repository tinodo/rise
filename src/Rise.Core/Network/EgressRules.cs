namespace Rise.Core.Network;

/// <summary>Een protocol met een poort van een regel op naam: Https of Http.</summary>
public sealed record EgressProtocol(string Type, int Port);

/// <summary>Een regel op naam: naar FQDN's of FQDN-tags van Azure Firewall.</summary>
public sealed record EgressApplicationRule(
    string Name,
    IReadOnlyList<string> TargetFqdns,
    IReadOnlyList<string> FqdnTags,
    IReadOnlyList<EgressProtocol> Protocols);

/// <summary>Een regel op adres: TCP of UDP naar IPv4-adressen of -bereiken.</summary>
public sealed record EgressNetworkRule(
    string Name,
    string Protocol,
    IReadOnlyList<string> DestinationAddresses,
    IReadOnlyList<int> Ports);

/// <summary>Alles wat een examen naar buiten mag. Wat er niet in staat, is geweigerd.</summary>
public sealed record EgressRules(
    IReadOnlyList<EgressApplicationRule> Application,
    IReadOnlyList<EgressNetworkRule> Network);

/// <summary>Een eindpunt uit het egress-manifest van een image of uit een examenprofiel.</summary>
public sealed record EgressEndpoint(
    string Name,
    string Host,
    string Protocol,
    IReadOnlyList<int> Ports,
    string? Pack = null);

/// <summary>De eindpunten die bij een imageversie horen (image/egress).</summary>
public sealed record EgressManifest(string ImageVersion, IReadOnlyList<EgressEndpoint> Endpoints);

/// <summary>Het netwerkdeel van een examenprofiel.</summary>
public sealed record EgressProfile(
    IReadOnlyList<string> Packs,
    IReadOnlyList<string> Sites,
    IReadOnlyList<EgressEndpoint> Endpoints);

/// <summary>De samengestelde regels. Met problemen worden ze niet toegepast.</summary>
public sealed record EgressCompilation(EgressRules Rules, IReadOnlyList<string> Problems);
