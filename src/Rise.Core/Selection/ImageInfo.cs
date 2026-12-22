using System.Text.RegularExpressions;

namespace Rise.Core.Selection;

public enum DiskController
{
    Scsi,
    Nvme,
}

/// <summary>
/// What Azure says about one image: the disk controllers that it supports
/// and, for a gallery image, the regions that hold a replica. The facts come
/// from the image itself (the features of the image definition in a compute
/// gallery, the replicas of its version, or the metadata of a marketplace
/// image). A person does not choose them: the image decides which sizes it
/// can run and in which regions a VM can start.
/// </summary>
public sealed record ImageInfo
{
    public ImageInfo(
        string reference,
        bool supportsScsi,
        bool supportsNvme,
        IEnumerable<string>? regions = null)
    {
        if (!supportsScsi && !supportsNvme)
        {
            throw new ArgumentException(
                "An image supports at least one disk controller.",
                nameof(supportsScsi));
        }

        Reference = reference?.Trim() ?? string.Empty;
        SupportsScsi = supportsScsi;
        SupportsNvme = supportsNvme;
        if (regions is not null)
        {
            var names = regions
                .Select(NormalizeRegion)
                .Distinct(StringComparer.Ordinal)
                .Order(StringComparer.Ordinal)
                .ToArray();
            if (names.Length == 0)
            {
                throw new ArgumentException(
                    "An image that is limited to regions names at least one region.",
                    nameof(regions));
            }

            Regions = RecordLists.Copy(names);
        }
    }

    /// <summary>
    /// How the image is named in the plan: the marketplace URN or the
    /// resource ID of the gallery image. Empty when no image is designated.
    /// </summary>
    public string Reference { get; }

    public bool SupportsScsi { get; }

    public bool SupportsNvme { get; }

    /// <summary>
    /// The regions that hold a replica of the image, as lower-case names
    /// without spaces. Null when the image is available in every region (a
    /// marketplace image).
    /// </summary>
    public IReadOnlyList<string>? Regions { get; }

    /// <summary>
    /// The default when no image is designated: SCSI only. Azure creates a
    /// SCSI VM from an image that has no NVMe label.
    /// </summary>
    public static ImageInfo ScsiOnly { get; } = new(string.Empty, true, false);

    /// <summary>
    /// A region as Azure writes it ("West Europe") or as a name
    /// ("westeurope"), as a lower-case name without spaces.
    /// </summary>
    public static string NormalizeRegion(string region)
    {
        var name = (region ?? string.Empty).Trim().ToLowerInvariant()
            .Replace(" ", string.Empty, StringComparison.Ordinal);
        if (!Regex.IsMatch(name, "^[a-z0-9]{3,30}$"))
        {
            throw new ArgumentException(
                "A region name is 3 to 30 letters or digits, without spaces.",
                nameof(region));
        }

        return name;
    }

    /// <summary>
    /// True when a VM in the region can start from the image: always for an
    /// image without regions, otherwise only where it has a replica.
    /// </summary>
    public bool IsAvailableIn(string region)
    {
        ArgumentNullException.ThrowIfNull(region);
        return Regions is null
            || Regions.Contains(
                region.Trim().ToLowerInvariant()
                    .Replace(" ", string.Empty, StringComparison.Ordinal),
                StringComparer.Ordinal);
    }

    /// <summary>
    /// The disk controller for a VM of this size, or null when the size and
    /// the image have none in common. SCSI wins when both fit: it is the
    /// default of Azure.
    /// </summary>
    public DiskController? ControllerFor(VmSizeInfo size)
    {
        ArgumentNullException.ThrowIfNull(size);
        if (SupportsScsi && size.SupportsScsi)
        {
            return DiskController.Scsi;
        }

        if (SupportsNvme && size.SupportsNvme)
        {
            return DiskController.Nvme;
        }

        return null;
    }
}

public static class ImageFeatureParser
{
    private static readonly string[] FeatureNames =
    [
        "DiskControllerType",
        "DiskControllerTypes",
    ];

    /// <summary>
    /// Reads the disk controllers from the features of an image. The
    /// compute gallery documentation names the feature
    /// <c>DiskControllerType</c> and the metadata of a marketplace image
    /// shows <c>DiskControllerTypes</c>, so both names count. The value is a
    /// list such as <c>SCSI, NVMe</c> or <c>["SCSI","NVMe"]</c>. An image
    /// without the feature supports SCSI only.
    /// </summary>
    public static (bool Scsi, bool Nvme) DiskControllers(
        IEnumerable<(string Name, string Value)> features)
    {
        ArgumentNullException.ThrowIfNull(features);
        var found = false;
        var scsi = false;
        var nvme = false;
        foreach (var (name, value) in features)
        {
            if (!FeatureNames.Contains(
                name?.Trim() ?? string.Empty,
                StringComparer.OrdinalIgnoreCase))
            {
                continue;
            }

            found = true;
            foreach (var token in Regex.Split(value ?? string.Empty, "[^A-Za-z]+")
                .Where(token => token.Length > 0))
            {
                if (token.Equals("SCSI", StringComparison.OrdinalIgnoreCase))
                {
                    scsi = true;
                }
                else if (token.Equals("NVMe", StringComparison.OrdinalIgnoreCase))
                {
                    nvme = true;
                }
                else
                {
                    throw new ArgumentException(
                        $"Unknown disk controller '{token}' in the features of an image.");
                }
            }
        }

        if (!found)
        {
            return (true, false);
        }

        return scsi || nvme
            ? (scsi, nvme)
            : throw new ArgumentException(
                "The disk controller feature of an image names no controller.");
    }
}
