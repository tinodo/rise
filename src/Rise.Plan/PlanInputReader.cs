using System.Text.Json;
using Rise.Core;

namespace Rise.Plan;

public static class PlanInputReader
{
    public static ExamSpecification ReadExam(
        string path,
        bool sensitivityMode = false)
    {
        var input = Deserialize<ExamInput>(path);
        var examId = Required(input.ExamId, "examId", path);
        var deadline = Required(input.DeadlineUtc, "deadlineUtc", path);
        var image = new ExamImageProfile(
            Required(input.Image?.Name, "image.name", path),
            Required(input.Image?.GalleryVersion, "image.galleryVersion", path),
            Required(input.Image?.InGuestProbe, "image.inGuestProbe", path));
        var workload = new ExamWorkload(
            RequiredPositive(input.Workload?.VCpus, "workload.vCpus", path),
            RequiredPositive(input.Workload?.MemoryGiB, "workload.memoryGiB", path),
            RequiredNonNegative(input.Workload?.GpuCount, "workload.gpuCount", path),
            RequiredPositive(input.Workload?.DiskGiB, "workload.diskGiB", path));
        var groups = (input.SeatGroups ?? [])
            .Select((group, index) => new SeatGroup(
                Required(
                    group?.Id,
                    $"seatGroups[{index}].id",
                    path),
                RequiredPositive(
                    group?.Places,
                    $"seatGroups[{index}].places",
                    path)))
            .ToArray();

        return new ExamSpecification(
            examId,
            RequiredNonNegative(input.RequiredPlaces, "requiredPlaces", path),
            RequiredPositive(input.PlacesPerHost, "placesPerHost", path),
            deadline,
            RequiredPositive(input.DurationSeconds, "durationSeconds", path),
            RequiredNonNegative(
                input.PreBufferSeconds,
                "preBufferSeconds",
                path),
            RequiredNonNegative(
                input.PostBufferSeconds,
                "postBufferSeconds",
                path),
            Required(input.TimeZone, "timeZone", path),
            RequiredList(input.AllowedRegions, "allowedRegions", path),
            Required(input.ResidencyRequirement, "residencyRequirement", path),
            image,
            RequiredList(input.EquivalenceClasses, "equivalenceClasses", path),
            workload,
            Required(input.StudentGroupId, "studentGroupId", path),
            groups,
            ReadBuffer(
                input.Buffer,
                path,
                "buffer",
                sensitivityMode));
    }

    public static IReadOnlyList<PoolCapacityAnswer> ReadPools(string path)
    {
        var elements = ReadDocumentArray(path, "pools");
        var options = PlanJson.CreateInputOptions();
        var result = new List<PoolCapacityAnswer>();
        for (var index = 0; index < elements.Count; index++)
        {
            var prefix = $"pools[{index}]";
            var input = JsonSerializer.Deserialize<PoolInput>(
                elements[index].GetRawText(),
                options) ?? throw InputError(
                    path,
                    $"veld '{prefix}' mag niet null zijn");
            result.Add(new PoolCapacityAnswer(
                new PoolKey(
                    Required(input.SubscriptionId, $"{prefix}.subscriptionId", path),
                    Required(input.Region, $"{prefix}.region", path),
                    Required(input.Zone, $"{prefix}.zone", path),
                    Required(input.VmSize, $"{prefix}.vmSize", path)),
                Required(input.EquivalenceClass, $"{prefix}.equivalenceClass", path),
                Required(input.VmFamily, $"{prefix}.vmFamily", path),
                RequiredNonNegative(
                    input.FreeQuotaVCpus,
                    $"{prefix}.freeQuotaVCpus",
                    path),
                RequiredPositive(input.VCpusPerVm, $"{prefix}.vCpusPerVm", path),
                Required(input.HasEntitlement, $"{prefix}.hasEntitlement", path),
                Required(input.Restricted, $"{prefix}.restricted", path),
                Required(input.PolicyAllowed, $"{prefix}.policyAllowed", path),
                Required(input.ImageReplicaReady, $"{prefix}.imageReplicaReady", path),
                Required(input.SubnetProven, $"{prefix}.subnetProven", path),
                Required(input.ResidencyAllowed, $"{prefix}.residencyAllowed", path),
                RequiredNonNegative(
                    input.PricePerHourUsd,
                    $"{prefix}.pricePerHourUsd",
                    path),
                Required(input.PriceSource, $"{prefix}.priceSource", path),
                Required(
                    input.PriceTimestampUtc,
                    $"{prefix}.priceTimestampUtc",
                    path),
                Required(input.AssessedAtUtc, $"{prefix}.assessedAtUtc", path),
                RequiredPositive(input.ValiditySeconds, $"{prefix}.validitySeconds", path),
                input.QuotaOrAccessRequestDeadlineUtcUnixSeconds,
                input.BindingLimitation));
        }

        return result;
    }

    public static IReadOnlyList<CohortStatistics> ReadStatistics(
        string path,
        PlannerParameters? parameters = null)
    {
        parameters ??= PlannerParameters.Default;
        var elements = ReadDocumentArray(path, "cohorts", "statistics", "stats");
        var options = PlanJson.CreateInputOptions();
        var result = new List<CohortStatistics>();
        for (var index = 0; index < elements.Count; index++)
        {
            var prefix = $"cohorts[{index}]";
            var input = JsonSerializer.Deserialize<CohortInput>(
                elements[index].GetRawText(),
                options) ?? throw InputError(
                    path,
                    $"veld '{prefix}' mag niet null zijn");
            var key = ReadCohortKey(
                input,
                path,
                prefix,
                parameters.BatchSizeClassLimits);
            result.Add(new CohortStatistics(
                key,
                new BufferEvidence(
                    RequiredNonNegative(
                        input.FirstAttempts,
                        $"{prefix}.firstAttempts",
                        path),
                    RequiredNonNegative(
                        input.FirstFailures,
                        $"{prefix}.firstFailures",
                        path),
                    RequiredNonNegative(
                        input.ProbeAttempts,
                        $"{prefix}.probeAttempts",
                        path),
                    RequiredNonNegative(
                        input.ProbeFailures,
                        $"{prefix}.probeFailures",
                        path))));
        }

        return result;
    }

    public static PlannerParameters ReadParameters(
        string path,
        bool sensitivityMode = false)
    {
        var input = Deserialize<ParametersInput>(path);
        var throughput = ReadThroughput(input.Throughput);
        var variableCosts = ReadVariableCosts(input.VariableCosts);
        var exactMaxPoolShare = input.MaxPoolShare ?? 0.5m;
        if (input.CohortGranularity is not null
            && input.CohortKeyLevel is not null)
        {
            throw InputError(
                path,
                "gebruik 'cohortGranularity' of het oude 'cohortKeyLevel', niet beide");
        }

        var granularity = ParseCohortGranularity(
            input.CohortGranularity ?? input.CohortKeyLevel,
            path);
        return new PlannerParameters(
            (double)exactMaxPoolShare,
            input.MinPools ?? 2,
            input.BatchSizeFraction ?? 0.25,
            input.MaxHostsPerPool ?? 5_000,
            input.PreBufferSeconds,
            input.L99Seconds,
            input.HeadroomSeconds ?? 0,
            granularity,
            throughput,
            variableCosts,
            input.PlanningTimeUtc,
            ReadBuffer(
                input.Buffer,
                path,
                "buffer",
                sensitivityMode),
            input.MaxVmsPerExam,
            input.MaxVmsPerSubscription,
            exactMaxPoolShare,
            ParseBelowTargetAction(
                input.BelowTargetAction,
                path),
            input.BatchSizeClassLimits,
            input.PreferredPools is null
                ? null
                : RequiredList(
                    input.PreferredPools,
                    "preferredPools",
                    path),
            input.MaxHostPoolsPerWorkspace ?? 400);
    }

    private static ThroughputParameters ReadThroughput(
        ThroughputInput? input)
    {
        if (input is null)
        {
            return ThroughputParameters.Default;
        }

        var defaults = ThroughputParameters.Default;
        return new ThroughputParameters(
            input.LimitUtilization ?? defaults.LimitUtilization,
            input.ArmBurst ?? defaults.ArmBurst,
            input.ArmRefillPerSecond ?? defaults.ArmRefillPerSecond,
            input.ArmWritesPerVm ?? defaults.ArmWritesPerVm,
            input.NetworkLimitPerWindow ?? defaults.NetworkLimitPerWindow,
            input.NetworkWindowSeconds ?? defaults.NetworkWindowSeconds,
            input.NetworkWritesPerVm ?? defaults.NetworkWritesPerVm,
            input.ComputeBurst ?? defaults.ComputeBurst,
            input.ComputeRefillPerSecond ?? defaults.ComputeRefillPerSecond,
            input.ComputePutPerVm ?? defaults.ComputePutPerVm,
            input.ComputeUpdatePerVm ?? defaults.ComputeUpdatePerVm);
    }

    private static VariableCostParameters ReadVariableCosts(
        VariableCostInput? input)
    {
        if (input is null)
        {
            return VariableCostParameters.Default;
        }

        return new VariableCostParameters(
            input.ImageReplicaStorageUsd ?? 0,
            input.ProbeCostPerVmUsd ?? 0,
            input.EngineCostPerVmUsd ?? 0);
    }

    internal static BufferParameters? ReadBuffer(
        BufferInput? input,
        string path,
        string field,
        bool sensitivityMode)
    {
        if (input is null)
        {
            return null;
        }

        var mode = (input.Mode ?? "adaptive").ToLowerInvariant() switch
        {
            "adaptive" => BufferMode.Adaptive,
            "calculated" => BufferMode.Calculated,
            "fixedpercentage" or "fixed" => BufferMode.FixedPercentage,
            _ => throw InputError(
                path,
                $"{field}.mode moet 'adaptive', 'calculated' of 'fixedPercentage' zijn"),
        };
        var defaults = BufferParameters.Default;
        return new BufferParameters(
            mode,
            input.StartBasisPoints ?? defaults.StartBasisPoints,
            input.FloorBasisPoints ?? defaults.FloorBasisPoints,
            input.TargetProbability ?? defaults.TargetProbability,
            input.PriorFailureProbability
                ?? defaults.PriorFailureProbability,
            input.PriorStrength ?? defaults.PriorStrength,
            input.StrengthCap ?? defaults.StrengthCap,
            input.ProbeWeight ?? defaults.ProbeWeight,
            sensitivityMode,
            input.FixedExtraVms);
    }

    private static CohortKeyLevel ParseCohortGranularity(
        string? value,
        string path)
    {
        return (value ?? "regionSize").ToLowerInvariant() switch
        {
            "regionsize" => CohortKeyLevel.RegionSize,
            "regionvmsizebatch" => CohortKeyLevel.RegionSize,
            "pool" => CohortKeyLevel.Pool,
            _ => throw InputError(
                path,
                "cohortGranularity moet 'regionSize' of 'pool' zijn"),
        };
    }

    private static BelowTargetAction ParseBelowTargetAction(
        string? value,
        string path)
    {
        return (value ?? "warn").ToLowerInvariant() switch
        {
            "warn" => BelowTargetAction.Warn,
            "block" => BelowTargetAction.Block,
            _ => throw InputError(
                path,
                "belowTargetAction moet 'warn' of 'block' zijn"),
        };
    }

    private static CohortKey ReadCohortKey(
        CohortInput input,
        string path,
        string prefix,
        IReadOnlyList<long> classLimits)
    {
        var region = Required(
            input.Region,
            $"{prefix}.region",
            path);
        var vmSize = Required(
            input.VmSize,
            $"{prefix}.vmSize",
            path);
        var day = Required(
            input.DayUtc,
            $"{prefix}.dayUtc",
            path);
        if (input.BatchSizeClass.ValueKind is JsonValueKind.Undefined)
        {
            throw InputError(
                path,
                $"verplicht veld '{prefix}.batchSizeClass' ontbreekt");
        }

        if (input.BatchSizeClass.ValueKind == JsonValueKind.Number
            && input.BatchSizeClass.TryGetInt64(out var batchSize))
        {
            return CohortKey.ForBatchSize(
                region,
                vmSize,
                RequiredPositive(
                    batchSize,
                    $"{prefix}.batchSizeClass",
                    path),
                input.SubscriptionId,
                input.Zone,
                day,
                classLimits);
        }

        if (input.BatchSizeClass.ValueKind == JsonValueKind.String)
        {
            return CohortKey.ForClass(
                region,
                vmSize,
                Required(
                    input.BatchSizeClass.GetString(),
                    $"{prefix}.batchSizeClass",
                    path),
                input.SubscriptionId,
                input.Zone,
                day,
                null);
        }

        throw InputError(
            path,
            $"veld '{prefix}.batchSizeClass' moet een positief getal of een klassenaam zijn");
    }

    internal static IReadOnlyList<JsonElement> ReadDocumentArray(
        string path,
        params string[] objectProperties)
    {
        var text = File.ReadAllText(path);
        using var document = JsonDocument.Parse(
            text,
            new JsonDocumentOptions
            {
                AllowTrailingCommas = true,
                CommentHandling = JsonCommentHandling.Skip,
            });
        var root = document.RootElement;
        PlanJson.RejectDuplicateProperties(root, path);
        JsonElement array = default;
        var found = false;
        if (root.ValueKind == JsonValueKind.Array)
        {
            array = root;
            found = true;
        }
        else if (root.ValueKind == JsonValueKind.Object)
        {
            foreach (var property in root.EnumerateObject())
            {
                if (!objectProperties.Contains(
                    property.Name,
                    StringComparer.OrdinalIgnoreCase))
                {
                    throw InputError(
                        path,
                        $"onbekend veld '{property.Name}'");
                }

                if (found)
                {
                    throw InputError(
                        path,
                        $"veld '{property.Name}' is meer dan één keer opgegeven");
                }

                array = property.Value;
                found = true;
            }
        }

        if (!found || array.ValueKind != JsonValueKind.Array)
        {
            throw InputError(
                path,
                $"verwacht een JSON-array of een van deze velden: {string.Join(", ", objectProperties)}");
        }

        return array.EnumerateArray()
            .Select(element => element.Clone())
            .ToArray();
    }

    internal static T Deserialize<T>(string path)
        where T : class
    {
        var text = File.ReadAllText(path);
        using var document = JsonDocument.Parse(
            text,
            new JsonDocumentOptions
            {
                AllowTrailingCommas = true,
                CommentHandling = JsonCommentHandling.Skip,
            });
        PlanJson.RejectDuplicateProperties(document.RootElement, path);
        return JsonSerializer.Deserialize<T>(
            text,
            PlanJson.CreateInputOptions())
            ?? throw InputError(path, "het JSON-document mag niet null zijn");
    }

    internal static string Required(
        string? value,
        string field,
        string path)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            throw InputError(path, $"verplicht veld '{field}' ontbreekt");
        }

        return value;
    }

    private static DateTimeOffset Required(
        DateTimeOffset? value,
        string field,
        string path)
    {
        return value
            ?? throw InputError(path, $"verplicht veld '{field}' ontbreekt");
    }

    private static DateOnly Required(
        DateOnly? value,
        string field,
        string path)
    {
        return value
            ?? throw InputError(path, $"verplicht veld '{field}' ontbreekt");
    }

    internal static bool Required(
        bool? value,
        string field,
        string path)
    {
        return value
            ?? throw InputError(path, $"verplicht veld '{field}' ontbreekt");
    }

    internal static long RequiredNonNegative(
        long? value,
        string field,
        string path)
    {
        return value is >= 0
            ? value.Value
            : throw InputError(
                path,
                $"veld '{field}' moet een niet-negatief geheel getal zijn");
    }

    private static decimal RequiredNonNegative(
        decimal? value,
        string field,
        string path)
    {
        return value is >= 0
            ? value.Value
            : throw InputError(
                path,
                $"veld '{field}' moet een niet-negatief getal zijn");
    }

    private static int RequiredNonNegative(
        int? value,
        string field,
        string path)
    {
        return value is >= 0
            ? value.Value
            : throw InputError(
                path,
                $"veld '{field}' moet een niet-negatief geheel getal zijn");
    }

    internal static long RequiredPositive(
        long? value,
        string field,
        string path)
    {
        return value is > 0
            ? value.Value
            : throw InputError(
                path,
                $"veld '{field}' moet een positief geheel getal zijn");
    }

    private static int RequiredPositive(
        int? value,
        string field,
        string path)
    {
        return value is > 0
            ? value.Value
            : throw InputError(
                path,
                $"veld '{field}' moet een positief geheel getal zijn");
    }

    private static IReadOnlyList<string> RequiredList(
        IReadOnlyList<string?>? values,
        string field,
        string path)
    {
        if (values is not { Count: > 0 })
        {
            throw InputError(
                path,
                $"veld '{field}' moet minstens één waarde bevatten");
        }

        return values.Select((value, index) =>
                Required(
                    value,
                    $"{field}[{index}]",
                    path))
            .ToArray();
    }

    internal static ArgumentException InputError(
        string path,
        string message)
    {
        return new ArgumentException(
            $"Ongeldige invoer '{path}': {message}");
    }

    private sealed class ExamInput
    {
        public string? ExamId { get; init; }

        public long? RequiredPlaces { get; init; }

        public int? PlacesPerHost { get; init; }

        public DateTimeOffset? DeadlineUtc { get; init; }

        public long? DurationSeconds { get; init; }

        public long? PreBufferSeconds { get; init; }

        public long? PostBufferSeconds { get; init; }

        public string? TimeZone { get; init; }

        public string?[]? AllowedRegions { get; init; }

        public string? ResidencyRequirement { get; init; }

        public ImageInput? Image { get; init; }

        public string?[]? EquivalenceClasses { get; init; }

        public WorkloadInput? Workload { get; init; }

        public string? StudentGroupId { get; init; }

        public SeatGroupInput?[]? SeatGroups { get; init; }

        public BufferInput? Buffer { get; init; }

    }

    private sealed class ImageInput
    {
        public string? Name { get; init; }

        public string? GalleryVersion { get; init; }

        public string? InGuestProbe { get; init; }
    }

    private sealed class WorkloadInput
    {
        public int? VCpus { get; init; }

        public int? MemoryGiB { get; init; }

        public int? GpuCount { get; init; }

        public int? DiskGiB { get; init; }
    }

    private sealed class SeatGroupInput
    {
        public string? Id { get; init; }

        public long? Places { get; init; }
    }

    private sealed class PoolInput
    {
        public string? SubscriptionId { get; init; }

        public string? Region { get; init; }

        public string? Zone { get; init; }

        public string? VmSize { get; init; }

        public string? EquivalenceClass { get; init; }

        public string? VmFamily { get; init; }

        public long? FreeQuotaVCpus { get; init; }

        public int? VCpusPerVm { get; init; }

        public bool? HasEntitlement { get; init; }

        public bool? Restricted { get; init; }

        public bool? PolicyAllowed { get; init; }

        public bool? ImageReplicaReady { get; init; }

        public bool? SubnetProven { get; init; }

        public bool? ResidencyAllowed { get; init; }

        public decimal? PricePerHourUsd { get; init; }

        public string? PriceSource { get; init; }

        public DateTimeOffset? PriceTimestampUtc { get; init; }

        public DateTimeOffset? AssessedAtUtc { get; init; }

        public long? ValiditySeconds { get; init; }

        public long? QuotaOrAccessRequestDeadlineUtcUnixSeconds { get; init; }

        public string? BindingLimitation { get; init; }
    }

    private sealed class CohortInput
    {
        public string? Region { get; init; }

        public string? VmSize { get; init; }

        public JsonElement BatchSizeClass { get; init; }

        public string? SubscriptionId { get; init; }

        public string? Zone { get; init; }

        public long? FirstAttempts { get; init; }

        public long? FirstFailures { get; init; }

        public long? ProbeAttempts { get; init; }

        public long? ProbeFailures { get; init; }

        public DateOnly? DayUtc { get; init; }
    }

    private sealed class ParametersInput
    {
        public decimal? MaxPoolShare { get; init; }

        public int? MinPools { get; init; }

        public double? BatchSizeFraction { get; init; }

        public int? MaxHostsPerPool { get; init; }

        public int? MaxHostPoolsPerWorkspace { get; init; }

        public long? PreBufferSeconds { get; init; }

        public long? L99Seconds { get; init; }

        public long? HeadroomSeconds { get; init; }

        public string? CohortKeyLevel { get; init; }

        public string? CohortGranularity { get; init; }

        public ThroughputInput? Throughput { get; init; }

        public VariableCostInput? VariableCosts { get; init; }

        public DateTimeOffset? PlanningTimeUtc { get; init; }

        public BufferInput? Buffer { get; init; }

        public string? BelowTargetAction { get; init; }

        public long[]? BatchSizeClassLimits { get; init; }

        public string?[]? PreferredPools { get; init; }

        public long? MaxVmsPerExam { get; init; }

        public long? MaxVmsPerSubscription { get; init; }
    }

    private sealed class ThroughputInput
    {
        public double? LimitUtilization { get; init; }

        public long? ArmBurst { get; init; }

        public double? ArmRefillPerSecond { get; init; }

        public int? ArmWritesPerVm { get; init; }

        public long? NetworkLimitPerWindow { get; init; }

        public double? NetworkWindowSeconds { get; init; }

        public int? NetworkWritesPerVm { get; init; }

        public long? ComputeBurst { get; init; }

        public double? ComputeRefillPerSecond { get; init; }

        public int? ComputePutPerVm { get; init; }

        public int? ComputeUpdatePerVm { get; init; }
    }

    private sealed class VariableCostInput
    {
        public decimal? ImageReplicaStorageUsd { get; init; }

        public decimal? ProbeCostPerVmUsd { get; init; }

        public decimal? EngineCostPerVmUsd { get; init; }
    }

    internal sealed class BufferInput
    {
        public string? Mode { get; init; }

        public int? StartBasisPoints { get; init; }

        public int? FloorBasisPoints { get; init; }

        public double? TargetProbability { get; init; }

        public double? PriorFailureProbability { get; init; }

        public double? PriorStrength { get; init; }

        public double? StrengthCap { get; init; }

        public double? ProbeWeight { get; init; }

        public long? FixedExtraVms { get; init; }
    }
}
