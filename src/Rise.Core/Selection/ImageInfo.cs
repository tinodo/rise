using System.Text.RegularExpressions;

namespace Rise.Core.Selection;

public enum DiskController
{
    Scsi,
    Nvme,
}

/// <summary>
/// What Azure says about one image: the disk controllers that it supports.
/// The facts come from the image itself (the features of the image
/// definition in a compute gallery, or the metadata of a marketplace
/// image). A person does not choose them: the image decides which sizes it
/// can run.
/// </summary>
public sealed record ImageInfo
{
    public ImageInfo(string reference, bool supportsScsi, bool supportsNvme)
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
    }

    /// <summary>
    /// How the image is named in the plan: the marketplace URN or the
    /// resource ID of the gallery image. Empty when no image is designated.
    /// </summary>
    public string Reference { get; }

    public bool SupportsScsi { get; }

    public bool SupportsNvme { get; }

    /// <summary>
    /// The default when no image is designated: SCSI only. Azure creates a
    /// SCSI VM from an image that has no NVMe label.
    /// </summary>
    public static ImageInfo ScsiOnly { get; } = new(string.Empty, true, false);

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
