namespace Rise.Core;

public sealed record ExamImageProfile
{
    public ExamImageProfile(
        string name,
        string galleryVersion,
        string inGuestProbe)
    {
        Name = Require(name, nameof(name));
        GalleryVersion = Require(galleryVersion, nameof(galleryVersion));
        InGuestProbe = Require(inGuestProbe, nameof(inGuestProbe));
    }

    public string Name { get; }

    public string GalleryVersion { get; }

    public string InGuestProbe { get; }

    private static string Require(string value, string parameterName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
        return value.Trim();
    }
}

public sealed record ExamWorkload
{
    public ExamWorkload(
        int vCpus,
        int memoryGiB,
        int gpuCount,
        int diskGiB)
    {
        if (vCpus <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(vCpus));
        }

        if (memoryGiB <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(memoryGiB));
        }

        if (gpuCount < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(gpuCount));
        }

        if (diskGiB <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(diskGiB));
        }

        VCpus = vCpus;
        MemoryGiB = memoryGiB;
        GpuCount = gpuCount;
        DiskGiB = diskGiB;
    }

    public int VCpus { get; }

    public int MemoryGiB { get; }

    public int GpuCount { get; }

    public int DiskGiB { get; }
}

public sealed record SeatGroup
{
    public SeatGroup(string id, long places)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(id);
        if (places <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(places));
        }

        Id = id.Trim();
        Places = places;
    }

    public string Id { get; }

    public long Places { get; }
}

public sealed record ExamSpecification
{
    public ExamSpecification(
        string examId,
        long requiredPlaces,
        int placesPerHost,
        DateTimeOffset deadlineUtc,
        long durationSeconds,
        long preBufferSeconds,
        long postBufferSeconds,
        string timeZone,
        IEnumerable<string> allowedRegions,
        string residencyRequirement,
        ExamImageProfile image,
        IEnumerable<string> equivalenceClasses,
        ExamWorkload workload,
        string studentGroupId,
        IEnumerable<SeatGroup>? seatGroups = null,
        BufferParameters? buffer = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (requiredPlaces < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(requiredPlaces));
        }

        if (placesPerHost <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(placesPerHost));
        }

        if (deadlineUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException("The deadline must be in UTC.", nameof(deadlineUtc));
        }

        if (durationSeconds <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(durationSeconds));
        }

        if (preBufferSeconds < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(preBufferSeconds));
        }

        if (postBufferSeconds < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(postBufferSeconds));
        }

        ArgumentException.ThrowIfNullOrWhiteSpace(timeZone);
        ArgumentNullException.ThrowIfNull(allowedRegions);
        ArgumentException.ThrowIfNullOrWhiteSpace(residencyRequirement);
        ArgumentNullException.ThrowIfNull(image);
        ArgumentNullException.ThrowIfNull(equivalenceClasses);
        ArgumentNullException.ThrowIfNull(workload);
        ArgumentException.ThrowIfNullOrWhiteSpace(studentGroupId);

        var regionList = CanonicalDistinct(
            allowedRegions,
            nameof(allowedRegions),
            value => Normalization.Region(value, nameof(allowedRegions)));
        var classList = CanonicalDistinct(
            equivalenceClasses,
            nameof(equivalenceClasses),
            value => value.Trim());
        var groups = RecordLists.Copy(
            (seatGroups ?? [])
                .Select(group => group
                    ?? throw new ArgumentException(
                        "Seat groups cannot contain null.",
                        nameof(seatGroups)))
                .OrderBy(group => group.Id, StringComparer.Ordinal));
        if (groups.Count == 0 && requiredPlaces > 0)
        {
            groups = RecordLists.Copy(
                [new SeatGroup("all", requiredPlaces)]);
        }
        else if (groups.Count > 0
            && groups.Select(group => group.Places).Sum() != requiredPlaces)
        {
            throw new ArgumentException(
                "Seat group sizes must add up to the required place count.",
                nameof(seatGroups));
        }

        if (groups.Select(group => group.Id)
            .Distinct(StringComparer.Ordinal)
            .Count() != groups.Count)
        {
            throw new ArgumentException(
                "Seat group IDs must be unique.",
                nameof(seatGroups));
        }

        ExamId = examId.Trim();
        RequiredPlaces = requiredPlaces;
        PlacesPerHost = placesPerHost;
        DeadlineUtc = deadlineUtc;
        DurationSeconds = durationSeconds;
        PreBufferSeconds = preBufferSeconds;
        PostBufferSeconds = postBufferSeconds;
        TimeZone = timeZone.Trim();
        AllowedRegions = regionList;
        ResidencyRequirement = residencyRequirement.Trim();
        Image = image;
        EquivalenceClasses = classList;
        Workload = workload;
        StudentGroupId = studentGroupId.Trim();
        SeatGroups = groups;
        Buffer = buffer ?? BufferParameters.Default;
    }

    public string ExamId { get; }

    public long RequiredPlaces { get; }

    public int PlacesPerHost { get; }

    public DateTimeOffset DeadlineUtc { get; }

    public long DurationSeconds { get; }

    public long PreBufferSeconds { get; }

    public long PostBufferSeconds { get; }

    public string TimeZone { get; }

    public IReadOnlyList<string> AllowedRegions { get; }

    public string ResidencyRequirement { get; }

    public ExamImageProfile Image { get; }

    public IReadOnlyList<string> EquivalenceClasses { get; }

    public ExamWorkload Workload { get; }

    public string StudentGroupId { get; }

    public IReadOnlyList<SeatGroup> SeatGroups { get; }

    public BufferParameters Buffer { get; }

    private static IReadOnlyList<string> CanonicalDistinct(
        IEnumerable<string> values,
        string parameterName,
        Func<string, string> normalize)
    {
        var list = RecordLists.Copy(values.Select(value =>
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
            return normalize(value);
        }));

        if (list.Count == 0)
        {
            throw new ArgumentException(
                "At least one value is required.",
                parameterName);
        }

        if (list.Distinct(StringComparer.Ordinal).Count() != list.Count)
        {
            throw new ArgumentException(
                "Values must be unique.",
                parameterName);
        }

        return RecordLists.Copy(
            list.OrderBy(value => value, StringComparer.Ordinal));
    }
}
