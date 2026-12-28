using System.Text.RegularExpressions;

namespace Rise.Azure;

/// <summary>
/// De image waaruit een examen-VM start: een versie in een compute gallery of
/// een Marketplace-image. Een versie is altijd vast: <c>latest</c> verandert
/// tussen twee pogingen en een VM mag nooit een andere image draaien dan het
/// plan koos.
/// </summary>
public sealed partial record AzureVmImageReference
{
    private AzureVmImageReference(
        string? resourceId,
        string? publisher,
        string? offer,
        string? sku,
        string? version)
    {
        ResourceId = resourceId;
        Publisher = publisher;
        Offer = offer;
        Sku = sku;
        Version = version;
    }

    public string? ResourceId { get; }

    public string? Publisher { get; }

    public string? Offer { get; }

    public string? Sku { get; }

    public string? Version { get; }

    public static AzureVmImageReference Gallery(
        string versionResourceId)
    {
        var id = ArmResourceId.RequireRelative(
            versionResourceId,
            nameof(versionResourceId));
        if (!GalleryVersionId().IsMatch(id))
        {
            throw new ArgumentException(
                "A gallery image is a version: /subscriptions/<id>/resourceGroups/<name>/providers/Microsoft.Compute/galleries/<name>/images/<name>/versions/<major.minor.patch>.",
                nameof(versionResourceId));
        }

        return new AzureVmImageReference(id, null, null, null, null);
    }

    public static AzureVmImageReference Marketplace(
        string publisher,
        string offer,
        string sku,
        string version)
    {
        RequirePart(publisher, nameof(publisher));
        RequirePart(offer, nameof(offer));
        RequirePart(sku, nameof(sku));
        RequirePart(version, nameof(version));
        if (version.Trim().Equals(
            "latest",
            StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException(
                "An exam image has a fixed version, not 'latest'.",
                nameof(version));
        }

        return new AzureVmImageReference(
            null,
            publisher.Trim(),
            offer.Trim(),
            sku.Trim(),
            version.Trim());
    }

    internal object ToBody() =>
        ResourceId is not null
            ? new { id = ResourceId }
            : new
            {
                publisher = Publisher,
                offer = Offer,
                sku = Sku,
                version = Version,
            };

    private static void RequirePart(string value, string name)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, name);
        if (value.Trim().Any(character =>
            !char.IsAsciiLetterOrDigit(character)
            && character is not ('-' or '_' or '.')))
        {
            throw new ArgumentException(
                "An image part holds ASCII letters, digits, '-', '_' or '.'.",
                name);
        }
    }

    [GeneratedRegex(
        @"^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Compute/galleries/[^/]+/images/[^/]+/versions/\d+\.\d+\.\d+$",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex GalleryVersionId();
}

/// <summary>
/// Wat een examen-VM is: Windows 11 uit het image van het plan, zoals de proef
/// P-16 hem maakt (<c>deploy/proofs/vm.template.json</c>). Staat dit profiel in
/// de <see cref="AzureDeploymentScope"/>, dan bouwt de compute-poort die VM;
/// zonder profiel blijft het de Linux-testmachine.
/// </summary>
public sealed partial record AzureExamVmProfile
{
    public const int MaximumUserDataBytes = 65_535;

    public AzureExamVmProfile(
        AzureVmImageReference image,
        bool imageSupportsScsi,
        bool imageSupportsNvme,
        string? userDataBase64 = null,
        bool systemAssignedIdentity = true,
        string adminUsername = "riseadmin")
    {
        ArgumentNullException.ThrowIfNull(image);
        if (!imageSupportsScsi && !imageSupportsNvme)
        {
            throw new ArgumentException(
                "An image supports at least one disk controller.",
                nameof(imageSupportsScsi));
        }

        ArgumentException.ThrowIfNullOrWhiteSpace(adminUsername);
        if (!AdminUsernamePattern().IsMatch(adminUsername))
        {
            throw new ArgumentException(
                "The administrator name holds 1 to 20 ASCII letters or digits and starts with a letter.",
                nameof(adminUsername));
        }

        if (userDataBase64 is not null)
        {
            RequireUserData(userDataBase64);
        }

        Image = image;
        ImageSupportsScsi = imageSupportsScsi;
        ImageSupportsNvme = imageSupportsNvme;
        UserDataBase64 = userDataBase64?.Trim();
        SystemAssignedIdentity = systemAssignedIdentity;
        AdminUsername = adminUsername;
    }

    public AzureVmImageReference Image { get; }

    public bool ImageSupportsScsi { get; }

    public bool ImageSupportsNvme { get; }

    /// <summary>
    /// De userData van de VM als base64: op een RISE-image het profiel dat de
    /// eerste start toepast. Geen geheim: elk proces in de VM kan het lezen.
    /// </summary>
    public string? UserDataBase64 { get; }

    /// <summary>
    /// Een identiteit zonder enige rol: de extensie voor Entra-aanmelding
    /// heeft hem nodig.
    /// </summary>
    public bool SystemAssignedIdentity { get; }

    public string AdminUsername { get; }

    /// <summary>
    /// De schijfcontroller die bij image en maat past. SCSI wint als beide
    /// kunnen, zoals bij <c>ImageInfo.ControllerFor</c> in de kern.
    /// </summary>
    internal string DiskControllerFor(AzureSkuProfile size)
    {
        ArgumentNullException.ThrowIfNull(size);
        if (ImageSupportsScsi && size.SupportsScsi)
        {
            return "SCSI";
        }

        if (ImageSupportsNvme && size.SupportsNvme)
        {
            return "NVMe";
        }

        throw new InvalidOperationException(
            "The image and the VM size have no disk controller in common.");
    }

    private static void RequireUserData(string value)
    {
        var text = value.Trim();
        var buffer = new byte[MaximumUserDataBytes];
        if (text.Length == 0
            || text.Any(char.IsWhiteSpace)
            || !Convert.TryFromBase64String(text, buffer, out _))
        {
            throw new ArgumentException(
                $"The user data is base64 without spaces and holds at most {MaximumUserDataBytes} bytes.",
                nameof(value));
        }
    }

    [GeneratedRegex(
        "^[A-Za-z][A-Za-z0-9]{0,19}$",
        RegexOptions.CultureInvariant)]
    private static partial Regex AdminUsernamePattern();
}
