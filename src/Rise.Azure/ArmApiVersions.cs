namespace Rise.Azure;

public static class ArmApiVersions
{
    // Microsoft Learn, 20 December 2026: Microsoft.Compute/virtualMachines.
    public const string Compute = "2026-04-01";

    // az provider show, 31 December 2026: Microsoft.Compute/disks has its own
    // versions and does not register the virtual machine version above.
    public const string Disks = "2025-01-02";

    // Microsoft Learn, 20 December 2026: Microsoft.Network/networkInterfaces
    // and Microsoft.Network/virtualNetworks.
    public const string Network = "2026-05-01";

    // Microsoft Learn, 20 December 2026: Microsoft.Resources/resourceGroups.
    public const string Resources = "2025-04-01";

    // Microsoft Learn, 20 December 2026: Compute Resource SKUs list.
    public const string ComputeSkus = "2021-07-01";

    // Microsoft Learn, 20 December 2026: Compute Usage list.
    public const string ComputeUsages = "2026-04-01";

    // Microsoft Learn, 20 December 2026:
    // Microsoft.Authorization/policyAssignments.
    public const string PolicyAssignments = "2026-07-01";

    // Microsoft Learn, 20 December 2026:
    // Resource Management Subscriptions Get.
    public const string Subscriptions = "2022-12-01";

    // az provider show, 24 December 2026: the newest stable
    // Microsoft.DesktopVirtualization version, also used by deploy/proofs.
    public const string DesktopVirtualization = "2026-04-16";
}
