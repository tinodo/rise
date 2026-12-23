using System.Text.Json;
using Rise.Core;
using Rise.Core.Distribution;
using Rise.Core.Selection;

namespace Rise.Plan;

/// <summary>
/// Everything the selection and the planner need, read from files.
/// </summary>
public sealed record RequirementsPlanInput(
    long RequiredVms,
    WorkloadRequirements Requirements,
    PlannerSettings PlannerSettings,
    BudgetSettings BudgetSettings,
    IReadOnlyList<DesignatedSubnet> Subnets,
    IReadOnlyList<RegionSkuCatalog> Catalogs,
    IReadOnlyList<QuotaSnapshot> Quotas,
    IReadOnlyList<PriceBook> Prices,
    EvidenceBook Evidence,
    IReadOnlyList<ImageInfo>? Images = null);

/// <summary>
/// Reads the requirements, the designated subnets and the Azure data
/// that a read-only collector saved. A human gives requirements and
/// subnets, never a VM size, a region or a zone.
/// </summary>
public static class RequirementsInputReader
{
    /// <summary>
    /// The collector creates this file when it starts and removes it when
    /// it is done. A folder with the file holds a run that was not finished.
    /// </summary>
    public const string IncompleteMarker = "incomplete.txt";

    /// <summary>
    /// The file in the catalog folder with the region and the addresses of
    /// the designated subnets, as Azure gives them.
    /// </summary>
    public const string SubnetFactsFile = "subnets.json";

    /// <summary>
    /// The file in the catalog folder with the features of the designated
    /// images, as Azure gives them. Without it no image is designated and
    /// SCSI is all that a VM can use.
    /// </summary>
    public const string ImageFactsFile = "images.json";

    private static readonly string[] ForbiddenRequirementFields =
    [
        "vmSize",
        "vmSizes",
        "sku",
        "skus",
        "size",
        "sizes",
        "region",
        "regions",
        "allowedRegions",
        "location",
        "locations",
        "zone",
        "zones",
    ];

    public static RequirementsPlanInput Read(
        string requirementsPath,
        string subnetsPath,
        string catalogDirectory,
        string? evidencePath,
        bool sensitivityMode = false)
    {
        var file = ReadRequirementsFile(requirementsPath);
        var images = ReadImages(catalogDirectory);
        var requirements = BuildRequirements(file, requirementsPath, images);
        var settings = file.Settings;
        var buffer = PlanInputReader.ReadBuffer(
            settings?.Buffer,
            requirementsPath,
            "settings.buffer",
            sensitivityMode);
        var planner = new PlannerSettings(
            PositiveDouble(
                file.BillableHours,
                "billableHours",
                requirementsPath),
            buffer,
            settings?.MaxRegionShare ?? 0.5,
            settings?.MaxSizeShare ?? 0.4,
            settings?.CostCeiling,
            settings?.ProvenScaleVms ?? 0,
            settings?.MaxVmsPerRegionAndImage ?? 1_000);
        var budgets = new BudgetSettings(
            settings?.SubnetReserveMinimumIps ?? 10,
            settings?.SubnetReservePercent ?? 0.05);
        var subnets = ReadSubnets(subnetsPath, catalogDirectory);
        var data = ReadCatalogDirectory(catalogDirectory, subnets);
        var evidence = evidencePath is null
            ? EvidenceBook.Empty
            : ReadEvidence(evidencePath);
        return new RequirementsPlanInput(
            PlanInputReader.RequiredPositive(
                file.RequiredVms,
                "requiredVms",
                requirementsPath),
            requirements,
            planner,
            budgets,
            subnets,
            data.Catalogs,
            data.Quotas,
            data.Prices,
            evidence,
            images);
    }

    /// <summary>
    /// Reads the features of the designated images from
    /// <c>images.json</c> in the catalog folder, which the collector writes
    /// (<c>tools\Collect-AzureCatalog.ps1 -ImageReference</c>). A person
    /// does not say whether an image supports NVMe: the image does. The
    /// order of the file is the order of preference: when more than one
    /// image fits a size, the first one is used. The list is empty when the
    /// file is absent.
    /// </summary>
    public static IReadOnlyList<ImageInfo> ReadImages(string catalogDirectory)
    {
        RequireCatalogDirectory(catalogDirectory);
        var path = Path.Combine(catalogDirectory, ImageFactsFile);
        if (!File.Exists(path))
        {
            return [];
        }

        var options = PlanJson.CreateInputOptions();
        var elements = PlanInputReader.ReadDocumentArray(path, "images");
        var result = new List<ImageInfo>();
        for (var index = 0; index < elements.Count; index++)
        {
            var prefix = $"images[{index}]";
            var input = elements[index].Deserialize<ImageFactInput>(options)
                ?? throw PlanInputReader.InputError(
                    path,
                    $"'{prefix}' mag niet null zijn");
            var reference = PlanInputReader.Required(
                input.Reference,
                $"{prefix}.reference",
                path);
            var features = (input.Features ?? [])
                .Select(feature => (feature.Name ?? string.Empty, feature.Value ?? string.Empty))
                .ToArray();
            try
            {
                var (scsi, nvme) = ImageFeatureParser.DiskControllers(features);
                result.Add(new ImageInfo(reference, scsi, nvme, input.Regions));
            }
            catch (ArgumentException exception)
            {
                throw PlanInputReader.InputError(
                    path,
                    $"{prefix}: {exception.Message}");
            }
        }

        return result;
    }

    /// <summary>
    /// Reads the subnets that a person designates. The file names the
    /// subnet and what only a person knows: the egress path, its envelope
    /// and the proof. The region and the addresses in use are facts of
    /// Azure: they come from <c>subnets.json</c> in the catalog folder,
    /// which the collector writes. A person does not type them.
    /// </summary>
    public static IReadOnlyList<DesignatedSubnet> ReadSubnets(
        string path,
        string catalogDirectory)
    {
        var elements = PlanInputReader.ReadDocumentArray(path, "subnets");
        var options = PlanJson.CreateInputOptions();
        var facts = ReadSubnetFacts(catalogDirectory);
        var result = new List<DesignatedSubnet>();
        for (var index = 0; index < elements.Count; index++)
        {
            var prefix = $"subnets[{index}]";
            foreach (var property in elements[index].EnumerateObject())
            {
                if (property.Name.Equals("region", StringComparison.OrdinalIgnoreCase)
                    || property.Name.Equals("addresses", StringComparison.OrdinalIgnoreCase))
                {
                    throw PlanInputReader.InputError(
                        path,
                        $"het veld '{prefix}.{property.Name}' hoort hier niet: de regio en de "
                        + "adressen volgen uit het virtuele netwerk in Azure. Het verzamelscript "
                        + "haalt ze op (tools\\Collect-AzureCatalog.ps1 -SubnetFile).");
                }
            }

            var input = elements[index].Deserialize<SubnetInput>(options)
                ?? throw PlanInputReader.InputError(
                    path,
                    $"'{prefix}' mag niet null zijn");
            var resourceId = PlanInputReader.Required(
                input.ResourceId,
                $"{prefix}.resourceId",
                path);
            if (!facts.TryGetValue(resourceId.Trim().ToLowerInvariant(), out var fact))
            {
                throw PlanInputReader.InputError(
                    path,
                    $"voor het subnet '{prefix}' ontbreken de gegevens uit Azure (regio en adressen) "
                    + $"in '{Path.Combine(catalogDirectory, SubnetFactsFile)}'. Haal ze op met "
                    + "tools\\Collect-AzureCatalog.ps1 -SubnetFile.");
            }

            var envelope = input.Envelope is null
                ? null
                : new EgressEnvelope(
                    input.Envelope.MaxConcurrentVms,
                    input.Envelope.MaxNewVmsPerMinute,
                    input.Envelope.MaxRegistrationsPerMinute);
            result.Add(new DesignatedSubnet(
                resourceId,
                fact.Region,
                input.EgressPath ?? string.Empty,
                envelope,
                input.MaxVms,
                ParseProof(input.Proof, path, prefix),
                fact.Limit,
                fact.Current,
                PlanInputReader.RequiredNonNegative(
                    input.ReservedAddresses ?? 0,
                    $"{prefix}.reservedAddresses",
                    path),
                fact.Intake));
        }

        if (result.Count == 0)
        {
            throw PlanInputReader.InputError(
                path,
                "geef minstens één subnet op: een mens wijst de subnetten aan, "
                + "en die bepalen de regio's");
        }

        return result;
    }

    private static Dictionary<string, SubnetFact> ReadSubnetFacts(
        string catalogDirectory)
    {
        RequireCatalogDirectory(catalogDirectory);
        var path = Path.Combine(catalogDirectory, SubnetFactsFile);
        if (!File.Exists(path))
        {
            throw new ArgumentException(
                $"Het bestand '{path}' ontbreekt. Het bevat de regio en de adressen van de "
                + "aangewezen subnetten, zoals Azure ze geeft. Haal het op met "
                + "tools\\Collect-AzureCatalog.ps1 -SubnetFile.");
        }

        var facts = new Dictionary<string, SubnetFact>(StringComparer.Ordinal);
        foreach (var element in PlanInputReader.ReadDocumentArray(path, "subnets"))
        {
            var input = element.Deserialize<SubnetFactInput>(
                PlanJson.CreateInputOptions())
                ?? throw PlanInputReader.InputError(
                    path,
                    "een subnet mag niet null zijn");
            var id = PlanInputReader.Required(input.ResourceId, "resourceId", path);
            facts[id.Trim().ToLowerInvariant()] = new SubnetFact(
                PlanInputReader.Required(input.Region, "region", path)
                    .Replace(" ", string.Empty, StringComparison.Ordinal)
                    .ToLowerInvariant(),
                PlanInputReader.RequiredNonNegative(
                    input.Addresses?.Limit,
                    "addresses.limit",
                    path),
                PlanInputReader.RequiredNonNegative(
                    input.Addresses?.Current,
                    "addresses.current",
                    path),
                ReadIntake(input.Intake, path));
        }

        return facts;
    }

    /// <summary>
    /// The intake of a subnet, as the collector wrote it: what it read
    /// about the subnet and its virtual network. A catalog without the
    /// whole object has no intake; the report says so. An intake with a
    /// field missing is refused: a missing list of delegations must not
    /// look like a subnet without delegations.
    /// </summary>
    private static SubnetIntake? ReadIntake(
        IntakeFactInput? input,
        string path)
    {
        if (input is null)
        {
            return null;
        }

        return new SubnetIntake(
            PlanInputReader.Required(
                input.ProvisioningState,
                "intake.provisioningState",
                path),
            (input.Delegations
                ?? throw MissingIntakeField("intake.delegations", path))
                .Select(service => service ?? string.Empty),
            IntakeCount(input.CustomDnsServers, "intake.customDnsServers", path),
            IntakeCount(input.PeeringsNotInSync, "intake.peeringsNotInSync", path));
    }

    private static int IntakeCount(long? value, string field, string path)
    {
        var count = PlanInputReader.RequiredNonNegative(
            value ?? throw MissingIntakeField(field, path),
            field,
            path);
        return count > int.MaxValue
            ? throw PlanInputReader.InputError(
                path,
                $"veld '{field}' is te groot")
            : (int)count;
    }

    private static ArgumentException MissingIntakeField(string field, string path)
    {
        return PlanInputReader.InputError(
            path,
            $"verplicht veld '{field}' ontbreekt. Haal de catalogus opnieuw op met "
            + "tools\\Collect-AzureCatalog.ps1.");
    }

    private static void RequireCatalogDirectory(string directory)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        if (!Directory.Exists(directory))
        {
            throw new ArgumentException(
                $"De catalogusmap '{directory}' bestaat niet. Haal de Azure-gegevens "
                + "eerst op met tools\\Collect-AzureCatalog.ps1.");
        }

        if (File.Exists(Path.Combine(directory, IncompleteMarker)))
        {
            throw new ArgumentException(
                $"De catalogusmap '{directory}' is niet compleet: een eerdere run van "
                + "tools\\Collect-AzureCatalog.ps1 is niet afgemaakt. Voer het script opnieuw uit.");
        }
    }

    private sealed record SubnetFact(
        string Region,
        long Limit,
        long Current,
        SubnetIntake? Intake);

    public static EvidenceBook ReadEvidence(string path)
    {
        var elements = PlanInputReader.ReadDocumentArray(path, "evidence");
        var options = PlanJson.CreateInputOptions();
        var entries = new List<(string, string, BufferEvidence)>();
        for (var index = 0; index < elements.Count; index++)
        {
            var prefix = $"evidence[{index}]";
            var input = elements[index].Deserialize<EvidenceInput>(options)
                ?? throw PlanInputReader.InputError(
                    path,
                    $"'{prefix}' mag niet null zijn");
            entries.Add((
                PlanInputReader.Required(input.Region, $"{prefix}.region", path),
                PlanInputReader.Required(input.VmSize, $"{prefix}.vmSize", path),
                new BufferEvidence(
                    PlanInputReader.RequiredNonNegative(
                        input.FirstAttempts ?? 0,
                        $"{prefix}.firstAttempts",
                        path),
                    PlanInputReader.RequiredNonNegative(
                        input.FirstFailures ?? 0,
                        $"{prefix}.firstFailures",
                        path),
                    PlanInputReader.RequiredNonNegative(
                        input.ProbeAttempts ?? 0,
                        $"{prefix}.probeAttempts",
                        path),
                    PlanInputReader.RequiredNonNegative(
                        input.ProbeFailures ?? 0,
                        $"{prefix}.probeFailures",
                        path))));
        }

        return new EvidenceBook(entries);
    }

    /// <summary>
    /// Reads <c>{dir}\{subscriptionId}\{region}\skus.json</c>,
    /// <c>usages.json</c> and <c>{dir}\prices\{region}.json</c> for every
    /// subscription and region that a designated subnet needs.
    /// </summary>
    public static (
        IReadOnlyList<RegionSkuCatalog> Catalogs,
        IReadOnlyList<QuotaSnapshot> Quotas,
        IReadOnlyList<PriceBook> Prices) ReadCatalogDirectory(
        string directory,
        IEnumerable<DesignatedSubnet> subnets)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        RequireCatalogDirectory(directory);
        var manifest = ReadManifest(directory);
        var catalogs = new List<RegionSkuCatalog>();
        var quotas = new List<QuotaSnapshot>();
        var prices = new List<PriceBook>();
        var keys = subnets
            .Select(subnet => (subnet.SubscriptionId, subnet.Region))
            .Distinct()
            .OrderBy(key => key.SubscriptionId, StringComparer.Ordinal)
            .ThenBy(key => key.Region, StringComparer.Ordinal);
        foreach (var (subscriptionId, region) in keys)
        {
            RequireCollected(manifest, subscriptionId, region);
            var folder = Path.Combine(directory, subscriptionId, region);
            var skus = ReadText(Path.Combine(folder, "skus.json"));
            var usages = ReadText(Path.Combine(folder, "usages.json"));
            catalogs.Add(SkuCatalogParser.Parse(
                subscriptionId,
                region,
                skus.Text,
                skus.RetrievedAtUtc));
            quotas.Add(UsagesParser.Parse(
                subscriptionId,
                region,
                usages.Text,
                usages.RetrievedAtUtc));
        }

        foreach (var region in subnets
            .Select(subnet => subnet.Region)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(region => region, StringComparer.Ordinal))
        {
            RequirePrices(manifest, region);
            var page = ReadText(Path.Combine(directory, "prices", region + ".json"));
            prices.Add(RetailPriceParser.Parse(
                region,
                [page.Text],
                page.RetrievedAtUtc));
        }

        return (catalogs, quotas, prices);
    }

    /// <summary>
    /// What the collector finished: the pairs of subscription and region,
    /// and the regions whose prices it saved. Null when the folder has no
    /// manifest (a folder that a person made by hand).
    /// </summary>
    private static CollectedManifest? ReadManifest(string directory)
    {
        var path = Path.Combine(directory, "collected.json");
        if (!File.Exists(path))
        {
            return null;
        }

        using var document = JsonDocument.Parse(File.ReadAllText(path));
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object)
        {
            throw new ArgumentException(
                $"Het bestand '{path}' moet een object zijn. Voer "
                + "tools\\Collect-AzureCatalog.ps1 opnieuw uit.");
        }

        var sets = new HashSet<(string Subscription, string Region)>();
        foreach (var item in ObjectsOf(root, "sets"))
        {
            if (TextOf(item, "subscription") is { } subscription
                && TextOf(item, "region") is { } region)
            {
                sets.Add((subscription, region));
            }
        }

        var priceRegions = new HashSet<string>(StringComparer.Ordinal);
        foreach (var item in ObjectsOf(root, "prices"))
        {
            if (TextOf(item, "region") is { } region)
            {
                priceRegions.Add(region);
            }
        }

        return new CollectedManifest(sets, priceRegions);
    }

    private static IEnumerable<JsonElement> ObjectsOf(
        JsonElement root,
        string name)
    {
        return root.TryGetProperty(name, out var list)
            && list.ValueKind == JsonValueKind.Array
                ? list.EnumerateArray()
                    .Where(item => item.ValueKind == JsonValueKind.Object)
                : [];
    }

    private static string? TextOf(JsonElement item, string name)
    {
        return item.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.String
            && value.GetString() is { Length: > 0 } text
                ? text.ToLowerInvariant()
                : null;
    }

    private static void RequireCollected(
        CollectedManifest? manifest,
        string subscriptionId,
        string region)
    {
        if (manifest is not null
            && !manifest.Sets.Contains((subscriptionId, region)))
        {
            throw new ArgumentException(
                $"Voor de regio '{region}' staan geen afgeronde gegevens in collected.json van "
                + "de catalogusmap: het ophalen is niet afgerond of niet gestart. "
                + "Haal ze op met tools\\Collect-AzureCatalog.ps1.");
        }
    }

    private static void RequirePrices(CollectedManifest? manifest, string region)
    {
        if (manifest is not null && !manifest.PriceRegions.Contains(region))
        {
            throw new ArgumentException(
                $"De prijzen van regio '{region}' staan niet in collected.json van de "
                + "catalogusmap: ze zijn niet opgehaald (-SkipPrices) of het ophalen is niet "
                + "afgerond. Haal ze op met tools\\Collect-AzureCatalog.ps1, zonder -SkipPrices.");
        }
    }

    private sealed record CollectedManifest(
        HashSet<(string Subscription, string Region)> Sets,
        HashSet<string> PriceRegions);

    private static (string Text, DateTimeOffset RetrievedAtUtc) ReadText(
        string path)
    {
        if (!File.Exists(path))
        {
            throw new ArgumentException(
                $"Het bestand '{path}' ontbreekt. Haal de Azure-gegevens "
                + "eerst op met tools\\Collect-AzureCatalog.ps1.");
        }

        return (
            File.ReadAllText(path),
            new DateTimeOffset(File.GetLastWriteTimeUtc(path), TimeSpan.Zero));
    }

    private static RequirementsFile ReadRequirementsFile(string path)
    {
        using (var document = JsonDocument.Parse(
            File.ReadAllText(path),
            new JsonDocumentOptions
            {
                AllowTrailingCommas = true,
                CommentHandling = JsonCommentHandling.Skip,
            }))
        {
            RejectForbiddenFields(document.RootElement, path, "$");
        }

        return PlanInputReader.Deserialize<RequirementsFile>(path);
    }

    private static void RejectForbiddenFields(
        JsonElement element,
        string path,
        string jsonPath)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (var property in element.EnumerateObject())
                {
                    if (property.Name.Equals("imageSupportsNvme", StringComparison.OrdinalIgnoreCase)
                        || property.Name.Equals("imageSupportsScsi", StringComparison.OrdinalIgnoreCase))
                    {
                        throw PlanInputReader.InputError(
                            path,
                            $"het veld '{jsonPath}.{property.Name}' hoort hier niet: welke "
                            + "schijfcontrollers (SCSI, NVMe) een image aankan, blijkt uit het "
                            + "image zelf en niet uit de keuze van een mens. Het verzamelscript "
                            + "leest het uit Azure (tools\\Collect-AzureCatalog.ps1 -ImageReference) "
                            + "en bewaart het in images.json.");
                    }

                    if (ForbiddenRequirementFields.Contains(
                        property.Name,
                        StringComparer.OrdinalIgnoreCase))
                    {
                        throw PlanInputReader.InputError(
                            path,
                            $"het veld '{jsonPath}.{property.Name}' hoort hier niet: de eisen "
                            + "noemen geen VM-maat, regio of zone. RISE kiest de maten en "
                            + "zones zelf, en de regio's volgen uit de subnetten die een "
                            + "mens aanwijst.");
                    }

                    RejectForbiddenFields(
                        property.Value,
                        path,
                        $"{jsonPath}.{property.Name}");
                }

                break;
            case JsonValueKind.Array:
                var index = 0;
                foreach (var item in element.EnumerateArray())
                {
                    RejectForbiddenFields(item, path, $"{jsonPath}[{index++}]");
                }

                break;
        }
    }

    private static WorkloadRequirements BuildRequirements(
        RequirementsFile file,
        string path,
        IReadOnlyList<ImageInfo> images)
    {
        var gpu = file.Gpu is { Required: true }
            ? GpuRequirement.AtLeast(file.Gpu.MinimumCount ?? 1)
            : GpuRequirement.None;
        var fairness = file.Fairness is null
            ? null
            : new FairnessRequirements(
                file.Fairness.ExcludeBurstable ?? false,
                file.Fairness.MinimumSeriesVersion,
                ParseVendor(file.Fairness.CpuVendor, path));
        return new WorkloadRequirements(
            RequiredCount(file.VCpus?.Min, "vCpus.min", path),
            RequiredCount(file.VCpus?.Max, "vCpus.max", path),
            PositiveDecimal(file.MemoryGiB?.Min, "memoryGiB.min", path),
            PositiveDecimal(file.MemoryGiB?.Max, "memoryGiB.max", path),
            gpu,
            file.RequirePremiumDisk ?? true,
            file.RequireGeneration2 ?? true,
            file.RequireTrustedLaunch ?? true,
            file.RequireX64 ?? true,
            images.Any(image => image.SupportsNvme),
            fairness,
            ParseZonePolicy(file.ZonePolicy, path),
            file.PlanningEnd,
            images.Count == 0 || images.Any(image => image.SupportsScsi));
    }

    private static int RequiredCount(long? value, string field, string path)
    {
        var count = PlanInputReader.RequiredPositive(value, field, path);
        return count <= WorkloadRequirements.MaximumVCpus
            ? (int)count
            : throw PlanInputReader.InputError(
                path,
                $"veld '{field}' mag hoogstens {WorkloadRequirements.MaximumVCpus} zijn");
    }

    private static double PositiveDouble(
        double? value,
        string field,
        string path)
    {
        return value is > 0 && double.IsFinite(value.Value)
            ? value.Value
            : throw PlanInputReader.InputError(
                path,
                $"veld '{field}' moet een positief getal zijn");
    }

    private static decimal PositiveDecimal(
        decimal? value,
        string field,
        string path)
    {
        return value is > 0
            ? value.Value
            : throw PlanInputReader.InputError(
                path,
                $"veld '{field}' moet een positief getal zijn");
    }

    private static ZonePolicy ParseZonePolicy(string? value, string path)
    {
        return (value ?? "zonalOrRegional").ToLowerInvariant() switch
        {
            "nopreference" => ZonePolicy.NoPreference,
            "zonalorregional" => ZonePolicy.ZonalOrRegional,
            "zonalonly" => ZonePolicy.ZonalOnly,
            _ => throw PlanInputReader.InputError(
                path,
                "zonePolicy moet 'noPreference', 'zonalOrRegional' of 'zonalOnly' zijn"),
        };
    }

    private static CpuVendorPreference ParseVendor(string? value, string path)
    {
        return (value ?? "any").ToLowerInvariant() switch
        {
            "any" => CpuVendorPreference.Any,
            "intel" => CpuVendorPreference.Intel,
            "amd" => CpuVendorPreference.Amd,
            _ => throw PlanInputReader.InputError(
                path,
                "fairness.cpuVendor moet 'any', 'intel' of 'amd' zijn"),
        };
    }

    private static SubnetProof ParseProof(
        string? value,
        string path,
        string prefix)
    {
        return (value ?? "notProven").ToLowerInvariant() switch
        {
            "notproven" => SubnetProof.NotProven,
            "proven" => SubnetProof.Proven,
            "failed" => SubnetProof.Failed,
            _ => throw PlanInputReader.InputError(
                path,
                $"{prefix}.proof moet 'notProven', 'proven' of 'failed' zijn"),
        };
    }

    private sealed class RequirementsFile
    {
        public long? RequiredVms { get; init; }

        public double? BillableHours { get; init; }

        public IntRangeInput? VCpus { get; init; }

        public DecimalRangeInput? MemoryGiB { get; init; }

        public GpuInput? Gpu { get; init; }

        public bool? RequirePremiumDisk { get; init; }

        public bool? RequireGeneration2 { get; init; }

        public bool? RequireTrustedLaunch { get; init; }

        public bool? RequireX64 { get; init; }

        public FairnessInput? Fairness { get; init; }

        public string? ZonePolicy { get; init; }

        public DateOnly? PlanningEnd { get; init; }

        public SettingsInput? Settings { get; init; }
    }

    private sealed class IntRangeInput
    {
        public long? Min { get; init; }

        public long? Max { get; init; }
    }

    private sealed class DecimalRangeInput
    {
        public decimal? Min { get; init; }

        public decimal? Max { get; init; }
    }

    private sealed class GpuInput
    {
        public bool? Required { get; init; }

        public decimal? MinimumCount { get; init; }
    }

    private sealed class FairnessInput
    {
        public bool? ExcludeBurstable { get; init; }

        public int? MinimumSeriesVersion { get; init; }

        public string? CpuVendor { get; init; }
    }

    private sealed class SettingsInput
    {
        public double? MaxRegionShare { get; init; }

        public double? MaxSizeShare { get; init; }

        public decimal? CostCeiling { get; init; }

        public long? ProvenScaleVms { get; init; }

        public long? SubnetReserveMinimumIps { get; init; }

        public double? SubnetReservePercent { get; init; }

        public long? MaxVmsPerRegionAndImage { get; init; }

        public PlanInputReader.BufferInput? Buffer { get; init; }
    }

    private sealed class SubnetInput
    {
        public string? ResourceId { get; init; }

        public string? EgressPath { get; init; }

        public EnvelopeInput? Envelope { get; init; }

        public long? MaxVms { get; init; }

        public long? ReservedAddresses { get; init; }

        public string? Proof { get; init; }
    }

    private sealed class SubnetFactInput
    {
        public string? ResourceId { get; init; }

        public string? Region { get; init; }

        public AddressInput? Addresses { get; init; }

        public IntakeFactInput? Intake { get; init; }
    }

    private sealed class IntakeFactInput
    {
        public string? ProvisioningState { get; init; }

        public List<string?>? Delegations { get; init; }

        public long? CustomDnsServers { get; init; }

        public long? PeeringsNotInSync { get; init; }
    }

    private sealed class ImageFactInput
    {
        public string? Reference { get; init; }

        public List<ImageFeatureInput>? Features { get; init; }

        public List<string>? Regions { get; init; }
    }

    private sealed class ImageFeatureInput
    {
        public string? Name { get; init; }

        public string? Value { get; init; }
    }

    private sealed class EnvelopeInput
    {
        public long? MaxConcurrentVms { get; init; }

        public long? MaxNewVmsPerMinute { get; init; }

        public long? MaxRegistrationsPerMinute { get; init; }
    }

    private sealed class AddressInput
    {
        public long? Limit { get; init; }

        public long? Current { get; init; }
    }

    private sealed class EvidenceInput
    {
        public string? Region { get; init; }

        public string? VmSize { get; init; }

        public long? FirstAttempts { get; init; }

        public long? FirstFailures { get; init; }

        public long? ProbeAttempts { get; init; }

        public long? ProbeFailures { get; init; }
    }
}
