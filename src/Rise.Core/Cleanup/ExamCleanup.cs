namespace Rise.Core.Cleanup;

/// <summary>Soort Azure-resource die bij een examen hoort.</summary>
public enum ExamResourceKind
{
    VirtualMachine,
    NetworkInterface,
    OsDisk,
}

/// <summary>Een resource zoals Azure die in een resourcegroep toont.</summary>
public sealed record ListedExamResource(
    ExamResourceKind Kind,
    string Id,
    string Name,
    IReadOnlyDictionary<string, string> Tags,
    string? ComputerName = null,
    string? OsDiskId = null,
    string? AttachedToId = null);

/// <summary>Een session host in de host pool van het examen.</summary>
/// <param name="Id">Volledige ARM-ID.</param>
/// <param name="Sessions">Actieve en verbroken sessies.</param>
public sealed record ListedSessionHost(
    string Id,
    string ComputerName,
    string? VirtualMachineId,
    int Sessions);

/// <summary>Wat er in Azure staat op de plekken waar een examen VM's mag hebben.</summary>
public sealed record ExamInventory(
    IReadOnlyList<ListedExamResource> Resources,
    IReadOnlyList<ListedSessionHost> SessionHosts,
    bool HostPoolFound = true);

/// <summary>Wat van één examen is, en wat zijn naam draagt maar niet zijn tags.</summary>
/// <param name="Untagged">
/// VM's en netwerkkaarten met de naam van het examen zonder de tags; niet aanraken.
/// </param>
public sealed record ExamHoldings(
    IReadOnlyList<ListedExamResource> VirtualMachines,
    IReadOnlyList<ListedExamResource> NetworkInterfaces,
    IReadOnlyList<ListedExamResource> OsDisks,
    IReadOnlyList<ListedSessionHost> SessionHosts,
    IReadOnlyList<ListedExamResource> Untagged)
{
    private const string PurposeTag = "purpose";
    private const string Purpose = "rise-proof";
    private const string ExamTag = "rise-exam";

    public int Count =>
        VirtualMachines.Count + NetworkInterfaces.Count + OsDisks.Count + SessionHosts.Count;

    /// <summary>
    /// Een VM of netwerkkaart is van het examen met beide tags. Een OS-schijf ontstaat zonder
    /// tags en telt mee op naam, of als schijf van zo'n VM. Een session host telt mee als hij
    /// naar zo'n VM wijst of een computernaam van het examen heeft.
    /// </summary>
    public static ExamHoldings Select(
        string examId,
        ExamInventory inventory,
        NamingPolicy? naming = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        ArgumentNullException.ThrowIfNull(inventory);
        var prefix = (naming ?? NamingPolicy.Default).Prefix;
        var codes = Codes(examId);

        bool Named(ListedExamResource resource, string type) =>
            codes.Any(code => resource.Name.StartsWith(
                $"{type}-{prefix}-{code}-", StringComparison.OrdinalIgnoreCase));

        var all = inventory.Resources;
        var machines = all
            .Where(resource => resource.Kind == ExamResourceKind.VirtualMachine
                && Tagged(resource, examId))
            .ToArray();
        var machineIds = machines
            .Select(machine => machine.Id)
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        var machineDisks = machines
            .Select(machine => machine.OsDiskId)
            .OfType<string>()
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        var computerPrefixes = ComputerNamePrefixes(examId);
        return new ExamHoldings(
            machines,
            all.Where(resource => resource.Kind == ExamResourceKind.NetworkInterface
                    && Tagged(resource, examId))
                .ToArray(),
            all.Where(resource => resource.Kind == ExamResourceKind.OsDisk
                    && (Named(resource, "osdisk") || machineDisks.Contains(resource.Id)))
                .ToArray(),
            inventory.SessionHosts
                .Where(host =>
                    host.VirtualMachineId is { } machine && machineIds.Contains(machine)
                    || computerPrefixes.Any(start =>
                        host.ComputerName.StartsWith(start, StringComparison.OrdinalIgnoreCase)))
                .ToArray(),
            all.Where(resource => !Tagged(resource, examId)
                    && (resource.Kind == ExamResourceKind.VirtualMachine && Named(resource, "vm")
                        || resource.Kind == ExamResourceKind.NetworkInterface && Named(resource, "nic")))
                .ToArray());
    }

    /// <summary>Waarmee de computernamen van het examen beginnen, één per rol.</summary>
    public static IReadOnlyList<string> ComputerNamePrefixes(string examId) =>
        Codes(examId).Select(code => $"r{code}").ToArray();

    private static string[] Codes(string examId) =>
        Enum.GetValues<SeatRole>()
            .Select(role => NamingPolicy.StableExamCode(examId, role))
            .ToArray();

    private static bool Tagged(ListedExamResource resource, string examId) =>
        Has(resource, PurposeTag, Purpose) && Has(resource, ExamTag, examId);

    private static bool Has(ListedExamResource resource, string key, string value) =>
        resource.Tags.Any(tag =>
            string.Equals(tag.Key, key, StringComparison.OrdinalIgnoreCase)
            && string.Equals(tag.Value, value, StringComparison.Ordinal));
}
