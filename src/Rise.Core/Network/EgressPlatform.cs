namespace Rise.Core.Network;

/// <summary>
/// Wat elke AVD-sessiehost met Entra-join nodig heeft, los van het examen, zonder
/// wat Microsoft optioneel noemt. Bronnen:
/// https://learn.microsoft.com/azure/virtual-desktop/required-fqdn-endpoint (2026-11-17)
/// en https://learn.microsoft.com/entra/identity/devices/howto-vm-sign-in-azure-ad-windows
/// (2026-11-18). KMS (TCP 1688) staat er niet in: Azure Firewall Basic filtert TCP
/// niet op naam, dus die adressen komen uit het egress-manifest van het image.
/// </summary>
public static class EgressPlatform
{
    /// <summary>De FQDN-tag van Azure Firewall voor AVD.</summary>
    public const string FqdnTag = "WindowsVirtualDesktop";

    /// <summary>De TURN-relay van RDP Shortpath (UDP).</summary>
    public const string RelayRange = "51.5.0.0/16";

    public const int RelayPort = 3478;

    public static IReadOnlyList<string> HttpsHosts { get; } =
    [
        "login.microsoftonline.com",
        "*.wvd.microsoft.com",
        "catalogartifact.azureedge.net",
        "*.prod.warm.ingest.monitor.core.windows.net",
        "gcs.prod.monitoring.core.windows.net",
        "mrsglobalsteus2prod.blob.core.windows.net",
        "wvdportalstorageblob.blob.core.windows.net",
        "aka.ms",
        "*.service.windows.cloud.microsoft",
        "*.windows.cloud.microsoft",
        "*.windows.static.microsoft",
        "enterpriseregistration.windows.net",
        "pas.windows.net",
    ];

    public static IReadOnlyList<string> HttpHosts { get; } =
    [
        "oneocsp.microsoft.com",
        "www.microsoft.com",
        "*.aikcertaia.microsoft.com",
        "azcsprodeusaikpublish.blob.core.windows.net",
        "*.microsoftaik.azure.net",
        "ctldl.windowsupdate.com",
    ];
}
