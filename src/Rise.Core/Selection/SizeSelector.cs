namespace Rise.Core.Selection;

public enum SizeRejectionReason
{
    NotX64,
    NotGeneration2,
    TrustedLaunchUnsupported,
    ConfidentialComputing,
    VCpusOutsideRange,
    MemoryOutsideRange,
    GpuNotWanted,
    GpuMissing,
    GpuFamilyNotSupported,
    NvmeOnly,
    ScsiOnly,
    NoPremiumDisk,
    Retired,
    Burstable,
    SeriesVersionUnknown,
    SeriesVersionTooOld,
    VendorUnknown,
    VendorMismatch,
}

public sealed record SizeRejection(
    VmSizeInfo Size,
    SizeRejectionReason Reason);

public sealed record SizeSelection
{
    public SizeSelection(
        IEnumerable<VmSizeInfo> fitting,
        IEnumerable<SizeRejection> rejected)
    {
        Fitting = RecordLists.Copy(fitting);
        Rejected = RecordLists.Copy(rejected);
    }

    public IReadOnlyList<VmSizeInfo> Fitting { get; }

    public IReadOnlyList<SizeRejection> Rejected { get; }

    public IReadOnlyDictionary<SizeRejectionReason, int> CountsByReason =>
        Rejected
            .GroupBy(rejection => rejection.Reason)
            .OrderBy(group => group.Key)
            .ToDictionary(group => group.Key, group => group.Count());
}

/// <summary>
/// Step 2: which sizes fit the requirements. It looks at the size only.
/// Restrictions, quota, price and subnet come later.
/// </summary>
public static class SizeSelector
{
    private const decimal GpuTolerance = 0.0001m;

    public static SizeSelection Select(
        WorkloadRequirements requirements,
        IEnumerable<VmSizeInfo> sizes,
        SizeClassification? classification = null)
    {
        ArgumentNullException.ThrowIfNull(requirements);
        ArgumentNullException.ThrowIfNull(sizes);
        var data = classification ?? SizeClassification.Default;
        var fitting = new List<VmSizeInfo>();
        var rejected = new List<SizeRejection>();
        foreach (var size in sizes.OrderBy(
            size => size.Name,
            StringComparer.OrdinalIgnoreCase))
        {
            var reason = Evaluate(requirements, size, data);
            if (reason is null)
            {
                fitting.Add(size);
            }
            else
            {
                rejected.Add(new SizeRejection(size, reason.Value));
            }
        }

        return new SizeSelection(fitting, rejected);
    }

    /// <summary>
    /// The first reason why the size does not fit, or null when it fits.
    /// </summary>
    public static SizeRejectionReason? Evaluate(
        WorkloadRequirements requirements,
        VmSizeInfo size,
        SizeClassification classification)
    {
        ArgumentNullException.ThrowIfNull(requirements);
        ArgumentNullException.ThrowIfNull(size);
        ArgumentNullException.ThrowIfNull(classification);
        if (requirements.RequireX64
            && size.Architecture != CpuArchitecture.X64)
        {
            return SizeRejectionReason.NotX64;
        }

        if (requirements.RequireGeneration2 && !size.SupportsGeneration2)
        {
            return SizeRejectionReason.NotGeneration2;
        }

        if (requirements.RequireTrustedLaunch)
        {
            if (size.TrustedLaunchDisabled)
            {
                return SizeRejectionReason.TrustedLaunchUnsupported;
            }

            if (size.ConfidentialComputing)
            {
                return SizeRejectionReason.ConfidentialComputing;
            }
        }

        if (size.VCpusAvailable < requirements.MinVCpus
            || size.VCpusAvailable > requirements.MaxVCpus)
        {
            return SizeRejectionReason.VCpusOutsideRange;
        }

        if (size.MemoryGiB < requirements.MinMemoryGiB
            || size.MemoryGiB > requirements.MaxMemoryGiB)
        {
            return SizeRejectionReason.MemoryOutsideRange;
        }

        var gpu = requirements.Gpu;
        if (!gpu.Required && size.GpuCount > 0)
        {
            return SizeRejectionReason.GpuNotWanted;
        }

        if (gpu.Required)
        {
            // The catalog count is a whole number even for a size that gives
            // a part of a GPU; the classification data knows the part.
            var gpuCount = classification.EffectiveGpuCount(
                size.Name,
                size.GpuCount);
            if (gpuCount < gpu.MinimumGpuCount - GpuTolerance)
            {
                return SizeRejectionReason.GpuMissing;
            }

            if (!classification.IsAvdGpuFamily(
                size.Family,
                gpu.SupportedFamilyPatterns))
            {
                return SizeRejectionReason.GpuFamilyNotSupported;
            }
        }

        if (!requirements.ImageSupportsNvme
            && size.SupportsNvme
            && !size.SupportsScsi)
        {
            return SizeRejectionReason.NvmeOnly;
        }

        if (!requirements.ImageSupportsScsi
            && size.SupportsScsi
            && !size.SupportsNvme)
        {
            return SizeRejectionReason.ScsiOnly;
        }

        if (requirements.RequirePremiumDisk && !size.PremiumIo)
        {
            return SizeRejectionReason.NoPremiumDisk;
        }

        if (requirements.PlanningEnd is { } end
            && size.RetirementDate is { } retirement
            && retirement <= end)
        {
            return SizeRejectionReason.Retired;
        }

        return EvaluateFairness(requirements.Fairness, size, classification);
    }

    private static SizeRejectionReason? EvaluateFairness(
        FairnessRequirements fairness,
        VmSizeInfo size,
        SizeClassification classification)
    {
        if (fairness.ExcludeBurstable
            && classification.IsBurstable(size.Name))
        {
            return SizeRejectionReason.Burstable;
        }

        if (fairness.MinimumSeriesVersion is { } minimum)
        {
            var version = classification.SeriesVersion(size.Name);
            if (version is null)
            {
                return SizeRejectionReason.SeriesVersionUnknown;
            }

            if (version < minimum)
            {
                return SizeRejectionReason.SeriesVersionTooOld;
            }
        }

        if (fairness.CpuVendor != CpuVendorPreference.Any)
        {
            var vendor = classification.Vendor(size.Name);
            if (vendor is null)
            {
                return SizeRejectionReason.VendorUnknown;
            }

            if (vendor != fairness.CpuVendor)
            {
                return SizeRejectionReason.VendorMismatch;
            }
        }

        return null;
    }
}
