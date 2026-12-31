using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using Rise.Core.Ports;
using Rise.Plan;

namespace Rise.EngineHost;

/// <summary>
/// The run of one exam on real Azure. Paths are relative to the folder of the
/// configuration file.
/// </summary>
public sealed record EngineHostConfig
{
    /// <summary>
    /// Names the run: the computer names are derived from it, so every run that
    /// shares an Entra tenant with an earlier one needs a new value.
    /// </summary>
    public required string ExamId { get; init; }

    public string? DisplayName { get; init; }

    public required string Requirements { get; init; }

    public required string Subnets { get; init; }

    public required string Catalog { get; init; }

    public string? Evidence { get; init; }

    /// <summary>The exam profile that the image applies at its first start (userData).</summary>
    public required string ProfileFile { get; init; }

    public required Guid TenantId { get; init; }

    public required string Owner { get; init; }

    public required string DeleteAfter { get; init; }

    /// <summary>The most VMs this run may create, replacements included.</summary>
    public required int MaxVms { get; init; }

    public int DiskGiB { get; init; } = 128;

    public int DeadlineMinutes { get; init; } = 45;

    /// <summary>Minutes one VM needs from the request until it is ready; the plan judges the deadline with it.</summary>
    public double LeadTimeMinutes { get; init; } = 25;

    /// <summary>
    /// "now" creates the VMs at once; "planned" waits for the planned start, the lead time before the deadline.
    /// </summary>
    public string RolloutStart { get; init; } = "now";

    /// <summary>Start even when the places may not be ready before the deadline.</summary>
    public bool StartWhenLate { get; init; } = true;

    /// <summary>"warn" runs a plan below the target success probability, "block" refuses it.</summary>
    public string BelowTargetAction { get; init; } = "warn";

    /// <summary>The part of the places per tranche; 1 starts all VMs at once.</summary>
    public double BatchSizeFraction { get; init; } = 1;

    /// <summary>
    /// Keep running until every host is ready or removed, reserves included.
    /// Off: stop as soon as enough places are ready.
    /// </summary>
    public bool WaitForReserves { get; init; } = true;

    /// <summary>
    /// A host whose checks fail briefly after it was ready returns to ready when
    /// they pass again. Off: once the checks have failed it is replaced, even if
    /// they pass again.
    /// </summary>
    public bool RecoverDegradedHosts { get; init; } = true;

    /// <summary>
    /// A ready host that AVD reports ready stays ready, even when a VM operation
    /// on it failed or still runs. Off: such a VM is treated as failed.
    /// </summary>
    public bool KeepAvailableHosts { get; init; } = true;

    /// <summary>
    /// A host with user sessions is not removed when its checks keep failing; a
    /// person is asked to sign the users out. Off: it is replaced anyway.
    /// </summary>
    public bool KeepHostsWithSessions { get; init; } = true;

    /// <summary>
    /// Minutes a ready host may fail its health checks before it is replaced.
    /// </summary>
    public int DegradedMinutes { get; init; } = 10;

    /// <summary>
    /// A VM that fails for a reason Azure does not name is replaced elsewhere and
    /// reported. Off: its place waits for a person.
    /// </summary>
    public bool ReplaceUnknownFailures { get; init; } = true;

    public required EngineHostAvdConfig Avd { get; init; }

    /// <summary>
    /// The central Azure Firewall that limits the internet of the exam subnets. Without it RISE limits nothing.
    /// </summary>
    public EngineHostFirewallConfig? Firewall { get; init; }

    /// <summary>Resource group for the VMs per region; default the group of the subnet.</summary>
    public IReadOnlyDictionary<string, string>? VmResourceGroups { get; init; }

    public EngineHostStepsConfig HostSteps { get; init; } = new();

    public EngineHostReadinessConfig AvdReadiness { get; init; } = new();

    public EngineHostWaveStopConfig WaveStop { get; init; } = new();

    public EngineHostLoopConfig Loop { get; init; } = new();

    /// <summary>What --action cleanup removes.</summary>
    public EngineHostCleanupConfig Cleanup { get; init; } = new();

    /// <summary>Most attempts per place over the whole rollout.</summary>
    public decimal RolloutAttemptFactor { get; init; } = 1.25m;

    public int HostReplacementMinutes { get; init; } = 30;
}

public sealed record EngineHostAvdConfig
{
    public required string ResourceGroup { get; init; }

    /// <summary>Where Azure keeps the AVD metadata; the VMs can be in other regions.</summary>
    public required string Location { get; init; }

    /// <summary>Required when the subnets are in more than one subscription.</summary>
    public Guid? SubscriptionId { get; init; }

    public string? HostPool { get; init; }

    public string? ApplicationGroup { get; init; }

    public string? Workspace { get; init; }

    public EngineHostRedirectionConfig Redirection { get; init; } = new();
}

public sealed record EngineHostFirewallConfig
{
    /// <summary>Resource ID of the firewall policy of the hub.</summary>
    public required string PolicyId { get; init; }

    /// <summary>The egress manifest of the image version (image/egress); "{version}" stands for that version.</summary>
    public required string EgressManifest { get; init; }

    public int PriorityFrom { get; init; } = 1000;

    public int PriorityTo { get; init; } = 1999;

    /// <summary>Rule collections of the policy ("group/collection") that may allow traffic of exam subnets.</summary>
    public IReadOnlyList<string> AcceptedRules { get; init; } = [];

    /// <summary>Service tags that may go around the firewall; default WindowsVirtualDesktop.</summary>
    public IReadOnlyList<string>? AllowedDirectServiceTags { get; init; }

    /// <summary>
    /// What happens when the network of a subnet cannot be closed: "excludeRegion" runs in the other regions,
    /// "refuse" starts nothing.
    /// </summary>
    public string OnOpenSubnet { get; init; } = "excludeRegion";
}

/// <summary>What a student may move between the own device and the exam. Nothing by default.</summary>
public sealed record EngineHostRedirectionConfig
{
    public bool Clipboard { get; init; }

    public bool Drives { get; init; }

    public bool Printers { get; init; }

    public bool Devices { get; init; }

    public bool Camera { get; init; }

    public bool Microphone { get; init; }

    public bool SecurityKeys { get; init; }

    public bool Location { get; init; }

    public AvdExamRedirection ToRedirection() => new(
        Clipboard,
        Drives,
        Printers,
        Devices,
        Camera,
        Microphone,
        SecurityKeys,
        Location);
}

/// <summary>Timeouts in minutes; a missing value keeps the engine default.</summary>
public sealed record EngineHostStepsConfig
{
    public double? LoginExtensionMinutes { get; init; }

    public double? FirstStartMinutes { get; init; }

    public double? RestartMinutes { get; init; }

    public double? EnforcementMinutes { get; init; }

    public double? RegisterMinutes { get; init; }

    public double? SessionHostMinutes { get; init; }

    public double? ProbeMinutes { get; init; }

    public double? HostBudgetMinutes { get; init; }

    public double? FullHealthWaitMinutes { get; init; }

    public int? ProvingTranches { get; init; }

    public double? ProvingReadyFraction { get; init; }

    public bool? AcceptNonFatalFailures { get; init; }
}

public sealed record EngineHostReadinessConfig
{
    /// <summary>Empty means no limit: the engine follows the status that AVD reports.</summary>
    public double? MaximumHeartbeatAgeMinutes { get; init; }

    public bool AcceptNeedsAssistance { get; init; }
}

public sealed record EngineHostWaveStopConfig
{
    public bool Enabled { get; init; } = true;

    public int MinimumHosts { get; init; } = 3;

    public decimal BatchFraction { get; init; } = 0.25m;
}

public sealed record EngineHostLoopConfig
{
    public double IntervalSeconds { get; init; } = 10;

    public int MaxActionsPerTick { get; init; } = 32;

    public int MaxConcurrentCalls { get; init; } = 32;

    /// <summary>The run stops after this many ticks in a row with an error.</summary>
    public int MaxConsecutiveTickErrors { get; init; } = 10;
}

/// <summary>How the cleanup of an exam behaves.</summary>
public sealed record EngineHostCleanupConfig
{
    /// <summary>
    /// Also remove session hosts with user sessions, and VMs whose sessions cannot be seen.
    /// Off: they stay and are reported. --force turns it on for one run.
    /// </summary>
    public bool RemoveHostsWithSessions { get; init; }

    public int Parallelism { get; init; } = 10;

    /// <summary>Most delete passes before the cleanup reports what is left.</summary>
    public int Attempts { get; init; } = 4;

    /// <summary>Wait between two passes, longer when Azure asks.</summary>
    public double RetryDelaySeconds { get; init; } = 60;

    /// <summary>Remove the workspace, application group and host pool once no host or VM is left.</summary>
    public bool RemoveAvdObjects { get; init; } = true;

    /// <summary>Remove the firewall rules of the exam once no VM of it is left.</summary>
    public bool RemoveFirewallRules { get; init; } = true;
}

public static partial class EngineHostConfigReader
{
    public static EngineHostConfig Read(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        var fullPath = Path.GetFullPath(path);
        using var document = JsonDocument.Parse(
            File.ReadAllBytes(fullPath),
            new JsonDocumentOptions
            {
                CommentHandling = JsonCommentHandling.Skip,
                AllowTrailingCommas = true,
            });
        PlanJson.RejectDuplicateProperties(document.RootElement, fullPath);
        var config = document.RootElement.Deserialize<EngineHostConfig>(PlanJson.CreateInputOptions())
            ?? throw new ArgumentException($"The configuration '{fullPath}' is empty.");
        Validate(config);
        var folder = Path.GetDirectoryName(fullPath)!;
        return config with
        {
            Requirements = Resolve(folder, config.Requirements),
            Subnets = Resolve(folder, config.Subnets),
            Catalog = Resolve(folder, config.Catalog),
            Evidence = config.Evidence is null ? null : Resolve(folder, config.Evidence),
            ProfileFile = Resolve(folder, config.ProfileFile),
            Firewall = config.Firewall is null
                ? null
                : config.Firewall with { EgressManifest = Resolve(folder, config.Firewall.EgressManifest) },
        };
    }

    private static string Resolve(string folder, string value)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value);
        return Path.GetFullPath(Path.Combine(folder, value));
    }

    private static void Validate(EngineHostConfig config)
    {
        Require(ExamIdPattern().IsMatch(config.ExamId), "examId holds 1 to 40 ASCII letters, digits or '-'.");
        Require(config.TenantId != Guid.Empty, "tenantId is the ID of the Entra tenant of the VMs.");
        Require(
            DateTimeOffset.TryParse(
                config.DeleteAfter,
                CultureInfo.InvariantCulture,
                DateTimeStyles.RoundtripKind,
                out var deleteAfter)
            && deleteAfter.Offset == TimeSpan.Zero,
            "deleteAfter is a UTC time such as 2027-01-31T18:00:00Z.");
        Require(config.MaxVms > 0, "maxVms is at least 1.");
        Require(config.DiskGiB > 0, "diskGiB is at least 1.");
        Require(config.DeadlineMinutes is > 0 and <= 1_440, "deadlineMinutes is 1 to 1440.");
        Require(config.LeadTimeMinutes is > 0 and <= 1_440, "leadTimeMinutes is more than 0 and at most 1440.");
        Require(
            "now".Equals(config.RolloutStart, StringComparison.OrdinalIgnoreCase)
            || "planned".Equals(config.RolloutStart, StringComparison.OrdinalIgnoreCase),
            "rolloutStart is 'now' or 'planned'.");
        Require(
            "warn".Equals(config.BelowTargetAction, StringComparison.OrdinalIgnoreCase)
            || "block".Equals(config.BelowTargetAction, StringComparison.OrdinalIgnoreCase),
            "belowTargetAction is 'warn' or 'block'.");
        Require(config.BatchSizeFraction is > 0 and <= 1, "batchSizeFraction is more than 0 and at most 1.");
        Require(config.RolloutAttemptFactor >= 1, "rolloutAttemptFactor is at least 1.");
        Require(config.HostReplacementMinutes > 0, "hostReplacementMinutes is at least 1.");
        Require(config.DegradedMinutes > 0, "degradedMinutes is at least 1.");
        Require(config.AvdReadiness.MaximumHeartbeatAgeMinutes is null or > 0, "avdReadiness.maximumHeartbeatAgeMinutes is empty or more than 0.");
        Require(config.Loop.IntervalSeconds > 0, "loop.intervalSeconds is more than 0.");
        Require(config.Loop.MaxActionsPerTick > 0, "loop.maxActionsPerTick is at least 1.");
        Require(config.Loop.MaxConcurrentCalls > 0, "loop.maxConcurrentCalls is at least 1.");
        Require(config.Loop.MaxConsecutiveTickErrors > 0, "loop.maxConsecutiveTickErrors is at least 1.");
        Require(config.Cleanup.Parallelism > 0, "cleanup.parallelism is at least 1.");
        Require(config.Cleanup.Attempts is >= 1 and <= 20, "cleanup.attempts is 1 to 20.");
        Require(config.Cleanup.RetryDelaySeconds is >= 0 and <= 3_600, "cleanup.retryDelaySeconds is 0 to 3600.");
        if (config.Firewall is { } firewall)
        {
            Require(
                FirewallPolicyPattern().IsMatch(firewall.PolicyId),
                "firewall.policyId is the resource ID of a firewall policy.");
            Require(
                !string.IsNullOrWhiteSpace(firewall.EgressManifest),
                "firewall.egressManifest names the egress manifest of the image version.");
            Require(
                firewall.PriorityFrom >= 100
                && firewall.PriorityTo <= 65_000
                && firewall.PriorityFrom <= firewall.PriorityTo,
                "firewall.priorityFrom and firewall.priorityTo are a range within 100 to 65000.");
            Require(
                "excludeRegion".Equals(firewall.OnOpenSubnet, StringComparison.OrdinalIgnoreCase)
                || "refuse".Equals(firewall.OnOpenSubnet, StringComparison.OrdinalIgnoreCase),
                "firewall.onOpenSubnet is 'excludeRegion' or 'refuse'.");
        }
    }

    private static void Require(bool valid, string message)
    {
        if (!valid)
        {
            throw new ArgumentException($"Invalid configuration: {message}");
        }
    }

    [GeneratedRegex("^[A-Za-z0-9-]{1,40}$", RegexOptions.CultureInvariant)]
    private static partial Regex ExamIdPattern();

    [GeneratedRegex(
        @"^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Network/firewallPolicies/[^/]+\z",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex FirewallPolicyPattern();
}
