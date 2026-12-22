namespace Rise.Core.Selection;

/// <summary>
/// How a size without zones, or a size whose zones are all unavailable,
/// may be requested (PX-15).
/// </summary>
public enum ZonePolicy
{
    NoPreference,
    ZonalOrRegional,
    ZonalOnly,
}

public enum CpuVendorPreference
{
    Any,
    Intel,
    Amd,
}

public sealed record GpuRequirement
{
    private GpuRequirement(
        bool required,
        decimal minimumGpuCount,
        IEnumerable<string>? supportedFamilyPatterns)
    {
        if (required && minimumGpuCount <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(minimumGpuCount));
        }

        Required = required;
        MinimumGpuCount = minimumGpuCount;
        SupportedFamilyPatterns = RecordLists.Copy(
            supportedFamilyPatterns?
                .Select(pattern =>
                    Normalization.RequiredText(
                        pattern,
                        nameof(supportedFamilyPatterns))));
    }

    public static GpuRequirement None { get; } = new(false, 0, null);

    public bool Required { get; }

    public decimal MinimumGpuCount { get; }

    /// <summary>
    /// Regular expressions for SKU family names. Empty means that the
    /// list in <see cref="SizeClassification"/> applies.
    /// </summary>
    public IReadOnlyList<string> SupportedFamilyPatterns { get; }

    public static GpuRequirement AtLeast(
        decimal minimumGpuCount,
        IEnumerable<string>? supportedFamilyPatterns = null)
    {
        return new GpuRequirement(
            true,
            minimumGpuCount,
            supportedFamilyPatterns);
    }
}

public sealed record FairnessRequirements
{
    public FairnessRequirements(
        bool excludeBurstable = false,
        int? minimumSeriesVersion = null,
        CpuVendorPreference cpuVendor = CpuVendorPreference.Any)
    {
        if (minimumSeriesVersion is < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(minimumSeriesVersion));
        }

        if (!Enum.IsDefined(cpuVendor))
        {
            throw new ArgumentOutOfRangeException(nameof(cpuVendor));
        }

        ExcludeBurstable = excludeBurstable;
        MinimumSeriesVersion = minimumSeriesVersion;
        CpuVendor = cpuVendor;
    }

    public static FairnessRequirements None { get; } = new();

    public bool ExcludeBurstable { get; }

    /// <summary>
    /// The lowest version of the size series (<c>_v5</c>) that fits. The
    /// version of a series is not the generation of the processor, but it
    /// keeps old series out of the exam.
    /// </summary>
    public int? MinimumSeriesVersion { get; }

    public CpuVendorPreference CpuVendor { get; }
}

/// <summary>
/// What one place needs, independent of any VM size, region or zone.
/// A size name, a region or a zone is never part of the requirements.
/// </summary>
public sealed record WorkloadRequirements
{
    public const int MaximumVCpus = 1_024;

    public WorkloadRequirements(
        int minVCpus,
        int maxVCpus,
        decimal minMemoryGiB,
        decimal maxMemoryGiB,
        GpuRequirement? gpu = null,
        bool requirePremiumDisk = true,
        bool requireGeneration2 = true,
        bool requireTrustedLaunch = true,
        bool requireX64 = true,
        bool imageSupportsNvme = false,
        FairnessRequirements? fairness = null,
        ZonePolicy zonePolicy = ZonePolicy.ZonalOrRegional,
        DateOnly? planningEnd = null,
        bool imageSupportsScsi = true)
    {
        if (minVCpus < 1 || minVCpus > MaximumVCpus)
        {
            throw new ArgumentOutOfRangeException(nameof(minVCpus));
        }

        if (maxVCpus < minVCpus || maxVCpus > MaximumVCpus)
        {
            throw new ArgumentOutOfRangeException(nameof(maxVCpus));
        }

        if (minMemoryGiB <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(minMemoryGiB));
        }

        if (maxMemoryGiB < minMemoryGiB)
        {
            throw new ArgumentOutOfRangeException(nameof(maxMemoryGiB));
        }

        if (!Enum.IsDefined(zonePolicy))
        {
            throw new ArgumentOutOfRangeException(nameof(zonePolicy));
        }

        if (!imageSupportsScsi && !imageSupportsNvme)
        {
            throw new ArgumentException(
                "An image supports at least one disk controller.",
                nameof(imageSupportsScsi));
        }

        MinVCpus = minVCpus;
        MaxVCpus = maxVCpus;
        MinMemoryGiB = minMemoryGiB;
        MaxMemoryGiB = maxMemoryGiB;
        Gpu = gpu ?? GpuRequirement.None;
        RequirePremiumDisk = requirePremiumDisk;
        RequireGeneration2 = requireGeneration2;
        RequireTrustedLaunch = requireTrustedLaunch;
        RequireX64 = requireX64;
        ImageSupportsNvme = imageSupportsNvme;
        ImageSupportsScsi = imageSupportsScsi;
        Fairness = fairness ?? FairnessRequirements.None;
        ZonePolicy = zonePolicy;
        PlanningEnd = planningEnd;
    }

    public int MinVCpus { get; }

    public int MaxVCpus { get; }

    public decimal MinMemoryGiB { get; }

    public decimal MaxMemoryGiB { get; }

    public GpuRequirement Gpu { get; }

    public bool RequirePremiumDisk { get; }

    public bool RequireGeneration2 { get; }

    /// <summary>
    /// Windows 11 on Trusted Launch: sizes that disable Trusted Launch
    /// and confidential sizes do not fit.
    /// </summary>
    public bool RequireTrustedLaunch { get; }

    public bool RequireX64 { get; }

    /// <summary>
    /// True when an image supports NVMe disk controllers, so that
    /// NVMe-only sizes fit. It follows from the images that Azure describes
    /// (<see cref="ImageInfo"/>); a person does not choose it.
    /// </summary>
    public bool ImageSupportsNvme { get; }

    /// <summary>
    /// True when an image supports SCSI disk controllers, so that
    /// SCSI-only sizes fit (the older series). It follows from the images,
    /// like <see cref="ImageSupportsNvme"/>.
    /// </summary>
    public bool ImageSupportsScsi { get; }

    public FairnessRequirements Fairness { get; }

    public ZonePolicy ZonePolicy { get; }

    /// <summary>
    /// The last day of the planning window. A size that retires on or
    /// before this day does not fit. Null skips the check.
    /// </summary>
    public DateOnly? PlanningEnd { get; }

    /// <summary>
    /// The same requirements for other disk controllers of the images. The
    /// planner uses it per region: an image that has a replica in one region
    /// only decides which sizes fit there.
    /// </summary>
    public WorkloadRequirements WithImageSupport(bool supportsScsi, bool supportsNvme)
    {
        return new WorkloadRequirements(
            MinVCpus,
            MaxVCpus,
            MinMemoryGiB,
            MaxMemoryGiB,
            Gpu,
            RequirePremiumDisk,
            RequireGeneration2,
            RequireTrustedLaunch,
            RequireX64,
            supportsNvme,
            Fairness,
            ZonePolicy,
            PlanningEnd,
            supportsScsi);
    }
}
