using System.Text.Json;
using System.Text.RegularExpressions;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Network;
using Rise.Core.Ports;
using Rise.Core.Selection;
using Rise.Plan;

namespace Rise.EngineHost;

/// <summary>What follows from the configuration before Azure is asked anything.</summary>
public sealed record EngineHostSetup(
    EngineHostConfig Config,
    RequirementsPlanInput Input,
    ImageInfo Image,
    IReadOnlyList<AzureDeploymentScope> Scopes,
    IReadOnlyList<PoolKey> Pools,
    IReadOnlyList<CandidateExclusion> Exclusions,
    IReadOnlyDictionary<string, decimal> FallbackPricesPerVmSize,
    string HostPoolResourceId,
    AzureAvdExamObjects ExamObjects,
    AvdExamObjectsRequest ExamObjectsRequest,
    ExamEgressRequest? Egress = null)
{
    /// <summary>Only check the network and make the plan; change nothing.</summary>
    public bool CheckOnly { get; init; }
}

/// <summary>What the central firewall rules of an exam follow from.</summary>
public sealed record EngineHostEgressFiles(EgressManifest Manifest, EgressProfile Profile);

/// <summary>What follows from the configuration for a cleanup.</summary>
public sealed record EngineHostCleanupSetup(
    EngineHostConfig Config,
    IReadOnlyList<ExamCleanupScope> Scopes,
    string HostPoolResourceId,
    AzureAvdExamObjects ExamObjects)
{
    /// <summary>Only list what is left; change nothing.</summary>
    public bool CheckOnly { get; init; }
}

/// <summary>Builds the engine input of one run. Reads and changes nothing in Azure.</summary>
public static partial class EngineHostComposer
{
    public const string EquivalenceClass = "requirements";

    public static EngineHostSetup Compose(
        EngineHostConfig config,
        RequirementsPlanInput input,
        string userDataBase64,
        EngineHostEgressFiles? egress = null)
    {
        ArgumentNullException.ThrowIfNull(config);
        ArgumentNullException.ThrowIfNull(input);
        ArgumentException.ThrowIfNullOrWhiteSpace(userDataBase64);
        var image = input.Images is { Count: 1 } images
            ? images[0]
            : throw Invalid("images.json in the catalog names exactly one gallery image version.");
        var candidates = CandidateBuilder.Build(
            input.Requirements,
            input.Subnets,
            input.Catalogs,
            input.Quotas,
            input.Prices,
            subnetReserveMinimumIps: input.BudgetSettings.SubnetReserveMinimumIps,
            subnetReservePercent: input.BudgetSettings.SubnetReservePercent,
            images: input.Images);
        CheckVmResourceGroups(config, input.Subnets);
        var profile = new AzureExamVmProfile(
            AzureVmImageReference.Gallery(image.Reference),
            image.SupportsScsi,
            image.SupportsNvme,
            userDataBase64);
        var scopes = candidates.Candidates
            .Select(candidate => candidate.Subnet)
            .DistinctBy(subnet => subnet.StableId)
            .GroupBy(subnet => (subnet.SubscriptionId, subnet.Region))
            .Select(group => group.Count() == 1
                ? Scope(config, group.First(), profile)
                : throw Invalid($"give one subnet per subscription and region; '{group.Key.Region}' has {group.Count()}."))
            .OrderBy(scope => scope.StableId, StringComparer.Ordinal)
            .ToArray();
        var pools = candidates.Candidates
            .Select(candidate => new PoolKey(
                candidate.SubscriptionId,
                candidate.Region,
                candidate.Zone,
                candidate.Size.Name))
            .Distinct()
            .OrderBy(pool => pool.StableId, StringComparer.Ordinal)
            .ToArray();
        var fallbackPrices = candidates.Candidates
            .GroupBy(candidate => candidate.Size.Name, StringComparer.OrdinalIgnoreCase)
            .ToDictionary(
                group => group.Key,
                group => group.Max(candidate => candidate.Price.ExpectedPerHour),
                StringComparer.OrdinalIgnoreCase);
        var objects = ExamObjects(config, input.Subnets);
        return new EngineHostSetup(
            config,
            input,
            image,
            scopes,
            pools,
            candidates.Exclusions,
            fallbackPrices,
            objects.HostPoolResourceId,
            objects,
            new AvdExamObjectsRequest(
                config.ExamId,
                config.DisplayName ?? config.ExamId,
                config.Avd.Redirection.ToRedirection()),
            config.Firewall is null ? null : Egress(config, image, egress, scopes));
    }

    /// <summary>Reads what the firewall rules need; null without a central firewall.</summary>
    public static EngineHostEgressFiles? ReadEgressFiles(EngineHostConfig config, RequirementsPlanInput? input = null)
    {
        ArgumentNullException.ThrowIfNull(config);
        return config.Firewall is not { } firewall
            ? null
            : new(
                ReadJson(ManifestPath(firewall.EgressManifest, input), EgressCompiler.ParseManifest),
                ReadJson(config.ProfileFile, EgressCompiler.ParseProfile));
    }

    // "{version}" in the path is the image version of the run, so the setting survives a new image.
    private static string ManifestPath(string path, RequirementsPlanInput? input)
    {
        if (!path.Contains("{version}", StringComparison.Ordinal))
        {
            return path;
        }

        var version = input?.Images is { Count: 1 } images
            ? GalleryVersion().Match(images[0].Reference)
            : Match.Empty;
        return version.Success
            ? path.Replace("{version}", version.Groups["version"].Value, StringComparison.Ordinal)
            : throw Invalid("images.json in the catalog names exactly one gallery image version.");
    }

    /// <summary>
    /// Where the resources of an exam can be. Needs no image, profile or capacity, so a cleanup
    /// still works when those changed since the rollout.
    /// </summary>
    public static EngineHostCleanupSetup ComposeCleanup(EngineHostConfig config)
    {
        ArgumentNullException.ThrowIfNull(config);
        var subnets = RequirementsInputReader.ReadSubnets(config.Subnets, config.Catalog);
        if (subnets.Count == 0)
        {
            throw Invalid("subnets.json has no designated subnet, so the cleanup cannot know where to look.");
        }

        CheckVmResourceGroups(config, subnets);
        var scopes = subnets
            .Select(subnet => new ExamCleanupScope(subnet.SubscriptionId, VmResourceGroup(config, subnet)))
            .DistinctBy(scope => $"{scope.SubscriptionId}/{scope.ResourceGroup}".ToUpperInvariant())
            .ToArray();
        var objects = ExamObjects(config, subnets);
        return new EngineHostCleanupSetup(config, scopes, objects.HostPoolResourceId, objects);
    }

    /// <summary>The plan for the capacity answers of this moment; the deadline counts from here.</summary>
    public static ExaminationPlan CreatePlan(
        EngineHostSetup setup,
        IReadOnlyList<PoolCapacityAnswer> answers,
        DateTimeOffset nowUtc)
    {
        ArgumentNullException.ThrowIfNull(setup);
        ArgumentNullException.ThrowIfNull(answers);
        var input = setup.Input;
        var requirements = input.Requirements;
        var version = GalleryVersion().Match(setup.Image.Reference);
        var specification = new ExamSpecification(
            setup.Config.ExamId,
            input.RequiredVms,
            placesPerHost: 1,
            nowUtc.AddMinutes(setup.Config.DeadlineMinutes),
            Math.Max(1, (long)(input.PlannerSettings.BillableHours * 3600)),
            preBufferSeconds: 0,
            postBufferSeconds: 0,
            "UTC",
            setup.Scopes.Select(scope => scope.Region).Distinct(StringComparer.Ordinal),
            "designated-subnets",
            new ExamImageProfile(version.Groups["image"].Value, version.Groups["version"].Value, "engine-steps"),
            [EquivalenceClass],
            new ExamWorkload(
                requirements.MinVCpus,
                (int)Math.Ceiling(requirements.MinMemoryGiB),
                requirements.Gpu.Required ? (int)Math.Ceiling(requirements.Gpu.MinimumGpuCount) : 0,
                setup.Config.DiskGiB),
            "unassigned",
            buffer: input.PlannerSettings.Buffer);
        var parameters = new PlannerParameters(
            maxPoolShare: setup.Pools.Count == 1 ? 1 : 0.5,
            minPools: Math.Min(2, setup.Pools.Count),
            batchSizeFraction: setup.Config.BatchSizeFraction,
            planningTimeUtc: nowUtc,
            l99Seconds: (long)Math.Ceiling(setup.Config.LeadTimeMinutes * 60),
            belowTargetAction: "block".Equals(setup.Config.BelowTargetAction, StringComparison.OrdinalIgnoreCase)
                ? BelowTargetAction.Block
                : BelowTargetAction.Warn,
            maxVmsPerExam: setup.Config.MaxVms,
            maxRegionShare: input.PlannerSettings.MaxRegionShare,
            maxSizeShare: input.PlannerSettings.MaxSizeShare);
        var plan = Planner.CreatePlan(specification, answers, null, parameters);
        return "planned".Equals(setup.Config.RolloutStart, StringComparison.OrdinalIgnoreCase)
            ? plan
            : WithoutReleaseTimes(plan);
    }

    // The engine waits for the release time of a batch; without one it creates the VMs at once.
    private static ExaminationPlan WithoutReleaseTimes(ExaminationPlan plan) => new(
        plan.ExamId,
        plan.Specification,
        plan.Parameters,
        plan.RequiredVms,
        plan.UnassignedPlaces,
        plan.Pools,
        plan.PoolDispositions,
        plan.Batches.Select(batch => batch with { ReleaseAtUtc = null }),
        plan.Buffer,
        plan.Spread,
        plan.Start,
        plan.Cost,
        plan.FailureDomains,
        plan.Uncovered,
        plan.LimitViolations,
        plan.Decisions);

    public static ReconcileParameters ReconcileParameters(EngineHostConfig config)
    {
        ArgumentNullException.ThrowIfNull(config);
        var steps = config.HostSteps;
        return new ReconcileParameters(
            maxActionsPerTick: config.Loop.MaxActionsPerTick,
            rolloutAttemptFactor: config.RolloutAttemptFactor,
            degradedWindowSeconds: config.DegradedMinutes * 60L,
            hostReplacementSeconds: config.HostReplacementMinutes * 60L)
        {
            HostSteps = new HostStepSettings(
                config.TenantId.ToString("D"),
                loginExtensionTimeout: Minutes(steps.LoginExtensionMinutes),
                firstStartTimeout: Minutes(steps.FirstStartMinutes),
                restartTimeout: Minutes(steps.RestartMinutes),
                enforcementTimeout: Minutes(steps.EnforcementMinutes),
                registerTimeout: Minutes(steps.RegisterMinutes),
                sessionHostTimeout: Minutes(steps.SessionHostMinutes),
                probeTimeout: Minutes(steps.ProbeMinutes),
                hostBudget: Minutes(steps.HostBudgetMinutes),
                acceptNonFatalFailures: steps.AcceptNonFatalFailures ?? true,
                fullHealthWait: Minutes(steps.FullHealthWaitMinutes),
                provingTranches: steps.ProvingTranches ?? 1,
                provingReadyFraction: steps.ProvingReadyFraction ?? 0.5),
            WaveStop = new WaveStopSettings(
                config.WaveStop.Enabled,
                config.WaveStop.MinimumHosts,
                config.WaveStop.BatchFraction),
            RecoverDegradedHosts = config.RecoverDegradedHosts,
            KeepAvailableHosts = config.KeepAvailableHosts,
            KeepHostsWithSessions = config.KeepHostsWithSessions,
            ReplaceUnknownFailures = config.ReplaceUnknownFailures,
        };
    }

    /// <summary>The exam profile as the userData of the VMs: compact UTF-8 JSON in base64.</summary>
    public static string ReadUserData(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        using var document = JsonDocument.Parse(File.ReadAllBytes(path));
        PlanJson.RejectDuplicateProperties(document.RootElement, path);
        return Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(document.RootElement));
    }

    private static TimeSpan? Minutes(double? value) =>
        value is { } minutes ? TimeSpan.FromMinutes(minutes) : null;

    private static T ReadJson<T>(string path, Func<JsonElement, T> parse)
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(path));
        PlanJson.RejectDuplicateProperties(document.RootElement, path);
        return parse(document.RootElement);
    }

    // One set of rules for every subnet the run may use, so a replacement VM can go to another region.
    private static ExamEgressRequest Egress(
        EngineHostConfig config,
        ImageInfo image,
        EngineHostEgressFiles? files,
        IReadOnlyList<AzureDeploymentScope> scopes)
    {
        if (files is null)
        {
            throw Invalid("the egress manifest and the profile are needed for the firewall rules.");
        }

        var version = GalleryVersion().Match(image.Reference).Groups["version"].Value;
        if (!version.Equals(files.Manifest.ImageVersion, StringComparison.OrdinalIgnoreCase))
        {
            throw Invalid($"the egress manifest is for image version '{files.Manifest.ImageVersion}', the run uses '{version}'.");
        }

        var compilation = EgressCompiler.Compile(files.Manifest, files.Profile);
        if (compilation.Problems.Count > 0)
        {
            throw Invalid(string.Join(" ", compilation.Problems));
        }

        return new ExamEgressRequest(
            config.ExamId,
            compilation.Rules,
            [.. scopes.Select(scope => new ExamEgressSubnet(scope.Region, scope.SubnetResourceId))]);
    }

    private static void CheckVmResourceGroups(EngineHostConfig config, IReadOnlyList<DesignatedSubnet> subnets)
    {
        foreach (var region in config.VmResourceGroups?.Keys ?? [])
        {
            if (!subnets.Any(subnet => subnet.Region.Equals(region, StringComparison.OrdinalIgnoreCase)))
            {
                throw Invalid($"vmResourceGroups names '{region}', which has no designated subnet.");
            }
        }
    }

    private static string VmResourceGroup(EngineHostConfig config, DesignatedSubnet subnet) =>
        config.VmResourceGroups?
            .FirstOrDefault(pair => pair.Key.Equals(subnet.Region, StringComparison.OrdinalIgnoreCase))
            .Value ?? subnet.ResourceGroup;

    private static AzureDeploymentScope Scope(
        EngineHostConfig config,
        DesignatedSubnet subnet,
        AzureExamVmProfile profile) =>
        new(
            subnet.SubscriptionId,
            subnet.Region,
            VmResourceGroup(config, subnet),
            $"/subscriptions/{subnet.SubscriptionId}/resourceGroups/{subnet.ResourceGroup}"
                + $"/providers/Microsoft.Network/virtualNetworks/{subnet.VirtualNetwork}/subnets/{subnet.Subnet}",
            config.ExamId,
            config.DeleteAfter,
            config.Owner)
        {
            ExamVm = profile,
        };

    private static AzureAvdExamObjects ExamObjects(
        EngineHostConfig config,
        IReadOnlyList<DesignatedSubnet> subnets)
    {
        var avd = config.Avd;
        var subscriptions = subnets.Select(subnet => subnet.SubscriptionId).Distinct().ToArray();
        var subscription = avd.SubscriptionId?.ToString("D")
            ?? (subscriptions.Length == 1
                ? subscriptions[0]
                : throw Invalid("avd.subscriptionId is required when the subnets are in several subscriptions."));
        var provider = $"/subscriptions/{subscription}/resourceGroups/{avd.ResourceGroup}"
            + "/providers/Microsoft.DesktopVirtualization";
        return new AzureAvdExamObjects(
            $"{provider}/hostPools/{avd.HostPool ?? $"hp-{config.ExamId}"}",
            $"{provider}/applicationGroups/{avd.ApplicationGroup ?? $"ag-{config.ExamId}"}",
            $"{provider}/workspaces/{avd.Workspace ?? $"ws-{config.ExamId}"}",
            avd.Location,
            new Dictionary<string, string>(StringComparer.Ordinal)
            {
                ["purpose"] = "rise-proof",
                ["owner"] = config.Owner,
                ["delete-after"] = config.DeleteAfter,
            });
    }

    private static ArgumentException Invalid(string message) =>
        new($"Invalid configuration: {message}");

    [GeneratedRegex("/images/(?<image>[^/]+)/versions/(?<version>[^/]+)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex GalleryVersion();
}
