using System.Text.RegularExpressions;

namespace Rise.Core.Selection;

/// <summary>
/// The part of one GPU that a size gives, for sizes whose catalog count
/// (always a whole number) is bigger than what they provide.
/// </summary>
public sealed record GpuFraction
{
    public GpuFraction(string namePattern, decimal fraction)
    {
        NamePattern = Normalization.RequiredText(
            namePattern,
            nameof(namePattern));
        if (fraction <= 0 || fraction > 1)
        {
            throw new ArgumentOutOfRangeException(nameof(fraction));
        }

        Fraction = fraction;
    }

    public string NamePattern { get; }

    public decimal Fraction { get; }
}

/// <summary>
/// Data that the SKU catalog does not give: which sizes AVD supports for
/// GPU workloads, which part of a GPU a size gives, and how a size name
/// shows burstable, series version and processor vendor. These are
/// assumptions with a review date. They are data and not logic: a
/// deployment can replace every value.
/// </summary>
public sealed record SizeClassification
{
    private static readonly TimeSpan MatchTimeout =
        TimeSpan.FromMilliseconds(250);

    public SizeClassification(
        IEnumerable<string> avdGpuFamilyPatterns,
        IEnumerable<string> burstableNamePatterns,
        string namePattern,
        string reviewDate,
        string source,
        IEnumerable<GpuFraction>? gpuFractions = null)
    {
        AvdGpuFamilyPatterns = CopyPatterns(
            avdGpuFamilyPatterns,
            nameof(avdGpuFamilyPatterns));
        BurstableNamePatterns = CopyPatterns(
            burstableNamePatterns,
            nameof(burstableNamePatterns));
        NamePattern = Normalization.RequiredText(
            namePattern,
            nameof(namePattern));
        _ = new Regex(
            NamePattern,
            RegexOptions.CultureInvariant | RegexOptions.IgnoreCase,
            MatchTimeout);
        ReviewDate = Normalization.RequiredText(
            reviewDate,
            nameof(reviewDate));
        Source = Normalization.RequiredText(source, nameof(source));
        GpuFractions = RecordLists.Copy(gpuFractions);
        _ = CopyPatterns(
            GpuFractions.Select(item => item.NamePattern),
            nameof(gpuFractions));
    }

    /// <summary>
    /// Regular expressions for the SKU families that AVD lists as
    /// suitable for GPU workloads.
    /// </summary>
    public IReadOnlyList<string> AvdGpuFamilyPatterns { get; }

    /// <summary>
    /// Regular expressions for size names of burstable sizes.
    /// </summary>
    public IReadOnlyList<string> BurstableNamePatterns { get; }

    /// <summary>
    /// A regular expression with the named groups <c>letters</c> (the
    /// letters after the core count) and <c>v</c> (the version number of
    /// the size series).
    /// </summary>
    public string NamePattern { get; }

    /// <summary>
    /// The sizes that give a part of a GPU. The catalog reports a whole
    /// number for them. A size that no entry matches gives the whole count.
    /// </summary>
    public IReadOnlyList<GpuFraction> GpuFractions { get; }

    public string ReviewDate { get; }

    public string Source { get; }

    public static SizeClassification Default { get; } = new(
        [
            "^standardNVSv3Family$",
            "^standardNVSv4Family$",
            "^standardNVadsA10v5Family$",
            "^Standard NCASv3_T4 Family$",
        ],
        ["^Standard_B"],
        "^Standard_[A-Za-z]+\\d+(?:-\\d+)?(?<letters>[a-z]*)"
            + "(?:_(?!v\\d+$)[A-Za-z0-9]+)?(?:_v(?<v>\\d+))?$",
        "2026-12-21",
        "AVD GPU series from https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-enable-gpu-acceleration "
            + "(NVv3, NVv4, NVadsA10 v5, NCasT4_v3; page updated 2026-11-17). The family names "
            + "exist in the Resource SKUs API (checked 2026-12-21 in 11 regions). "
            + "GPU fractions from the NVadsA10 v5 and NVv4 series pages on Microsoft Learn "
            + "(accelerator tables); the Resource SKUs API reports GPUs=1 for them. "
            + "NVv4 retired on 2026-09-30; the retirement date in the catalog decides. "
            + "The size naming convention is an assumption.",
        [
            new GpuFraction("^Standard_NV6ads_A10_v5$", 1m / 6),
            new GpuFraction("^Standard_NV12ads_A10_v5$", 1m / 3),
            new GpuFraction("^Standard_NV18ads_A10_v5$", 1m / 2),
            new GpuFraction("^Standard_NV4as_v4$", 1m / 8),
            new GpuFraction("^Standard_NV8as_v4$", 1m / 4),
            new GpuFraction("^Standard_NV16as_v4$", 1m / 2),
        ]);

    /// <summary>
    /// The number of whole GPUs that a size gives: the catalog count
    /// times the part of a GPU that the size gives.
    /// </summary>
    public decimal EffectiveGpuCount(string sizeName, decimal catalogCount)
    {
        var fraction = GpuFractions.FirstOrDefault(item =>
            Matches(item.NamePattern, sizeName));
        return fraction is null
            ? catalogCount
            : catalogCount * fraction.Fraction;
    }

    public bool IsAvdGpuFamily(
        string family,
        IReadOnlyList<string> overridePatterns)
    {
        var patterns = overridePatterns.Count > 0
            ? overridePatterns
            : AvdGpuFamilyPatterns;
        return patterns.Any(pattern => Matches(pattern, family));
    }

    public bool IsBurstable(string sizeName)
    {
        return BurstableNamePatterns.Any(pattern =>
            Matches(pattern, sizeName));
    }

    /// <summary>
    /// The version of the size series, from the suffix of the name
    /// (<c>_v5</c>). A name without a suffix is version 1. Null when the
    /// name has no known form. This is the version of the series, not the
    /// generation of the processor: one series can run on several
    /// processor generations.
    /// </summary>
    public int? SeriesVersion(string sizeName)
    {
        var match = NameMatch(sizeName);
        if (match is null)
        {
            return null;
        }

        var version = match.Groups["v"];
        return version.Success
            && int.TryParse(version.Value, out var number)
                ? number
                : 1;
    }

    public CpuVendorPreference? Vendor(string sizeName)
    {
        var match = NameMatch(sizeName);
        if (match is null)
        {
            return null;
        }

        var letters = match.Groups["letters"].Value;
        if (letters.Contains('p', StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        return letters.Contains('a', StringComparison.OrdinalIgnoreCase)
            ? CpuVendorPreference.Amd
            : CpuVendorPreference.Intel;
    }

    private Match? NameMatch(string sizeName)
    {
        var match = Regex.Match(
            sizeName,
            NamePattern,
            RegexOptions.CultureInvariant | RegexOptions.IgnoreCase,
            MatchTimeout);
        return match.Success ? match : null;
    }

    private static bool Matches(string pattern, string text)
    {
        return Regex.IsMatch(
            text,
            pattern,
            RegexOptions.CultureInvariant | RegexOptions.IgnoreCase,
            MatchTimeout);
    }

    private static IReadOnlyList<string> CopyPatterns(
        IEnumerable<string> patterns,
        string parameterName)
    {
        ArgumentNullException.ThrowIfNull(patterns);
        var copy = patterns
            .Select(pattern => Normalization.RequiredText(
                pattern,
                parameterName))
            .ToArray();
        foreach (var pattern in copy)
        {
            _ = new Regex(
                pattern,
                RegexOptions.CultureInvariant | RegexOptions.IgnoreCase,
                MatchTimeout);
        }

        return Array.AsReadOnly(copy);
    }
}
