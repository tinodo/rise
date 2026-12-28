using System.Net;
using System.Text.Json.Nodes;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// De drie AVD-resources van een examen en de regio van hun metadata; de session
/// hosts mogen in elke regio staan.
/// </summary>
public sealed record AzureAvdExamObjects(
    string HostPoolResourceId,
    string ApplicationGroupResourceId,
    string WorkspaceResourceId,
    string MetadataLocation,
    IReadOnlyDictionary<string, string>? Tags = null);

/// <summary>
/// Maakt, herstelt en verwijdert de AVD-objecten per examen via ARM. Een object
/// zonder de tag <c>rise-exam</c> van het examen wordt nooit aangeraakt.
/// </summary>
public sealed class AzureAvdExamObjectsGateway : IAvdExamObjectsGateway
{
    private const string ExamTag = "rise-exam";

    private readonly ArmHttpClient client;
    private readonly IReadOnlyDictionary<string, ExamResources> exams;

    public AzureAvdExamObjectsGateway(
        ArmHttpClient client,
        IReadOnlyDictionary<string, AzureAvdExamObjects> exams)
    {
        this.client = client
            ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(exams);
        this.exams = exams.ToDictionary(
            pair => pair.Key,
            pair => ExamResources.Parse(pair.Value),
            StringComparer.Ordinal);
    }

    public async Task<PortCallResult<bool>> EnsureAsync(
        AvdExamObjectsRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentException.ThrowIfNullOrWhiteSpace(request.DisplayName);
        var calls = new ArmCalls(client);
        foreach (var desired in Desired(request, Exam(request.ExamId)))
        {
            var failure = await EnsureObjectAsync(calls, request.ExamId, desired, cancellationToken)
                .ConfigureAwait(false);
            if (failure is not null)
            {
                return failure;
            }
        }

        return calls.Success(true);
    }

    public async Task<PortCallResult<bool>> DeleteAsync(
        AvdExamObjectsRemovalRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        var exam = Exam(request.ExamId);
        var calls = new ArmCalls(client);
        var hostPool = request.Force
            ? new Uri($"{exam.HostPool.AbsoluteUri}&force=true")
            : exam.HostPool;
        foreach (var (read, delete) in new[]
        {
            (exam.Workspace, exam.Workspace),
            (exam.ApplicationGroup, exam.ApplicationGroup),
            (exam.HostPool, hostPool),
        })
        {
            var current = await calls.SendAsync(
                    HttpMethod.Get,
                    read,
                    GovernorCallKind.ArmRead,
                    cancellationToken)
                .ConfigureAwait(false);
            if (current.StatusCode == HttpStatusCode.NotFound)
            {
                continue;
            }

            if (!current.Succeeded)
            {
                return calls.Failure<bool>();
            }

            if (!IsOwned(Parse(current), request.ExamId))
            {
                return NotOwned(calls, read);
            }

            var removal = await calls.SendAsync(
                    HttpMethod.Delete,
                    delete,
                    GovernorCallKind.ArmDelete,
                    cancellationToken)
                .ConfigureAwait(false);
            if (!removal.Succeeded && removal.StatusCode != HttpStatusCode.NotFound)
            {
                return calls.Failure<bool>();
            }

            var after = await calls.SendAsync(
                    HttpMethod.Get,
                    read,
                    GovernorCallKind.ArmRead,
                    cancellationToken)
                .ConfigureAwait(false);
            if (after.StatusCode != HttpStatusCode.NotFound)
            {
                return after.Succeeded
                    ? calls.Failure<bool>(
                        "AvdObjectStillPresent",
                        $"{read.AbsolutePath} still exists after the delete request.")
                    : calls.Failure<bool>();
            }
        }

        return calls.Success(true);
    }

    // Returns null when the object is as desired.
    private static async Task<PortCallResult<bool>?> EnsureObjectAsync(
        ArmCalls calls,
        string examId,
        DesiredObject desired,
        CancellationToken cancellationToken)
    {
        Task<ArmHttpResponse> Read() => calls.SendAsync(
            HttpMethod.Get,
            desired.Uri,
            GovernorCallKind.ArmRead,
            cancellationToken);

        var current = await Read().ConfigureAwait(false);
        if (current.StatusCode == HttpStatusCode.NotFound)
        {
            var created = await calls.SendAsync(
                    HttpMethod.Put,
                    desired.Uri,
                    GovernorCallKind.ArmWrite,
                    cancellationToken,
                    desired.Body)
                .ConfigureAwait(false);
            if (!created.Succeeded)
            {
                return calls.Failure<bool>();
            }

            current = await Read().ConfigureAwait(false);
        }

        if (!current.Succeeded)
        {
            return calls.Failure<bool>();
        }

        var existing = Parse(current);
        if (!IsOwned(existing, examId))
        {
            return NotOwned(calls, desired.Uri);
        }

        if (!desired.HasFixedShape(existing!))
        {
            return calls.Failure<bool>(
                "AvdObjectConflict",
                $"{desired.Uri.AbsolutePath} exists with a different type, location or link.");
        }

        if (desired.IsCurrent(existing!))
        {
            return null;
        }

        var update = await calls.SendAsync(
                HttpMethod.Patch,
                desired.Uri,
                GovernorCallKind.ArmWrite,
                cancellationToken,
                new { properties = desired.Settings })
            .ConfigureAwait(false);
        if (!update.Succeeded)
        {
            return calls.Failure<bool>();
        }

        var confirmed = await Read().ConfigureAwait(false);
        if (!confirmed.Succeeded)
        {
            return calls.Failure<bool>();
        }

        return desired.IsCurrent(Parse(confirmed)!)
            ? null
            : calls.Failure<bool>(
                "AvdSettingsNotConfirmed",
                $"{desired.Uri.AbsolutePath} does not report the requested settings.");
    }

    private static DesiredObject[] Desired(
        AvdExamObjectsRequest request,
        ExamResources exam)
    {
        var location = exam.MetadataLocation;
        var tags = new Dictionary<string, string>(exam.Tags, StringComparer.OrdinalIgnoreCase)
        {
            [ExamTag] = request.ExamId,
        };
        var rdp = RdpProperties(request.Redirection ?? new AvdExamRedirection());

        DesiredObject Create(
            Uri uri,
            Dictionary<string, object> fixedProperties,
            Dictionary<string, object> settings,
            Func<JsonNode, bool> hasFixedShape,
            Func<JsonNode, bool> isCurrent) =>
            new(
                uri,
                new
                {
                    location,
                    tags,
                    properties = fixedProperties
                        .Concat(settings)
                        .ToDictionary(pair => pair.Key, pair => pair.Value),
                },
                settings,
                existing => SameLocation(existing, location) && hasFixedShape(existing),
                isCurrent);

        return
        [
            Create(
                exam.HostPool,
                new()
                {
                    ["hostPoolType"] = "Pooled",
                    ["loadBalancerType"] = "BreadthFirst",
                    ["maxSessionLimit"] = 1,
                    ["preferredAppGroupType"] = "Desktop",
                    ["startVMOnConnect"] = false,
                    ["validationEnvironment"] = false,
                },
                new() { ["customRdpProperty"] = rdp },
                existing => Is(Property(existing, "hostPoolType"), "Pooled")
                    && (int?)existing["properties"]?["maxSessionLimit"] == 1
                    && Is(Property(existing, "preferredAppGroupType"), "Desktop"),
                existing => HasRdpProperties(Property(existing, "customRdpProperty"), rdp)),
            Create(
                exam.ApplicationGroup,
                new()
                {
                    ["applicationGroupType"] = "Desktop",
                    ["hostPoolArmPath"] = exam.HostPoolResourceId,
                },
                new() { ["friendlyName"] = request.DisplayName },
                existing => Is(Property(existing, "applicationGroupType"), "Desktop")
                    && Is(Property(existing, "hostPoolArmPath"), exam.HostPoolResourceId),
                existing => Property(existing, "friendlyName") == request.DisplayName),
            Create(
                exam.Workspace,
                new(),
                new()
                {
                    ["friendlyName"] = request.DisplayName,
                    ["applicationGroupReferences"] = new[] { exam.ApplicationGroupResourceId },
                },
                _ => true,
                existing => Property(existing, "friendlyName") == request.DisplayName
                    && existing["properties"]?["applicationGroupReferences"] is JsonArray { Count: 1 } references
                    && Is((string?)references[0], exam.ApplicationGroupResourceId)),
        ];
    }

    // Azure's default for several redirections is "on", so every one is stated.
    private static string RdpProperties(AvdExamRedirection allow)
    {
        static string Switch(bool value) => value ? "1" : "0";
        static string Every(bool value) => value ? "*" : string.Empty;

        return string.Concat(
            "targetisaadjoined:i:1;",
            "enablerdsaadauth:i:1;",
            $"redirectclipboard:i:{Switch(allow.Clipboard)};",
            $"drivestoredirect:s:{Every(allow.Drives)};",
            $"redirectprinters:i:{Switch(allow.Printers)};",
            $"usbdevicestoredirect:s:{Every(allow.Devices)};",
            $"devicestoredirect:s:{Every(allow.Devices)};",
            $"redirectcomports:i:{Switch(allow.Devices)};",
            $"camerastoredirect:s:{Every(allow.Camera)};",
            $"audiocapturemode:i:{Switch(allow.Microphone)};",
            $"redirectsmartcards:i:{Switch(allow.SecurityKeys)};",
            $"redirectwebauthn:i:{Switch(allow.SecurityKeys)};",
            $"redirectlocation:i:{Switch(allow.Location)};");
    }

    // Azure may reorder or re-punctuate the text. Extra properties may stay, but no
    // second value for one of ours.
    private static bool HasRdpProperties(string? actual, string desired)
    {
        static string[] Entries(string text) =>
            text.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

        if (actual is null)
        {
            return false;
        }

        var present = Entries(actual);
        return Entries(desired).All(wanted =>
        {
            var name = wanted[..(wanted.IndexOf(':', StringComparison.Ordinal) + 1)];
            var found = present
                .Where(entry => entry.StartsWith(name, StringComparison.OrdinalIgnoreCase))
                .ToArray();
            return found.Length > 0 && found.All(entry => Is(entry, wanted));
        });
    }

    private static bool IsOwned(JsonNode? resource, string examId) =>
        resource?["tags"] is JsonObject tags
        && tags.Any(tag =>
            Is(tag.Key, ExamTag)
            && string.Equals((string?)tag.Value, examId, StringComparison.Ordinal));

    private static PortCallResult<bool> NotOwned(ArmCalls calls, Uri uri) =>
        calls.Failure<bool>(
            "AvdObjectNotOwned",
            $"{uri.AbsolutePath} does not carry the {ExamTag} tag of this exam.");

    private static bool SameLocation(JsonNode resource, string location) =>
        Is(
            ((string?)resource["location"])?.Replace(" ", string.Empty, StringComparison.Ordinal),
            location.Replace(" ", string.Empty, StringComparison.Ordinal));

    private static string? Property(JsonNode resource, string name) =>
        (string?)resource["properties"]?[name];

    private static bool Is(string? left, string right) =>
        string.Equals(left, right, StringComparison.OrdinalIgnoreCase);

    private static JsonNode? Parse(ArmHttpResponse response) =>
        string.IsNullOrWhiteSpace(response.Body)
            ? null
            : JsonNode.Parse(response.Body);

    private ExamResources Exam(string examId) =>
        exams.TryGetValue(examId, out var exam)
            ? exam
            : throw new InvalidOperationException(
                $"No AVD objects are configured for exam '{examId}'.");

    private sealed record DesiredObject(
        Uri Uri,
        object Body,
        IReadOnlyDictionary<string, object> Settings,
        Func<JsonNode, bool> HasFixedShape,
        Func<JsonNode, bool> IsCurrent);

    private sealed record ExamResources(
        Uri HostPool,
        string HostPoolResourceId,
        Uri ApplicationGroup,
        string ApplicationGroupResourceId,
        Uri Workspace,
        string MetadataLocation,
        IReadOnlyDictionary<string, string> Tags)
    {
        public static ExamResources Parse(AzureAvdExamObjects objects)
        {
            ArgumentNullException.ThrowIfNull(objects);
            ArgumentException.ThrowIfNullOrWhiteSpace(objects.MetadataLocation);
            var pool = AvdResourceId.Parse(
                objects.HostPoolResourceId,
                "hostPools",
                nameof(objects.HostPoolResourceId));
            var group = AvdResourceId.Parse(
                objects.ApplicationGroupResourceId,
                "applicationGroups",
                nameof(objects.ApplicationGroupResourceId));
            var workspace = AvdResourceId.Parse(
                objects.WorkspaceResourceId,
                "workspaces",
                nameof(objects.WorkspaceResourceId));
            return new ExamResources(
                AvdResourceId.Build(pool.Path),
                pool.Id,
                AvdResourceId.Build(group.Path),
                group.Id,
                AvdResourceId.Build(workspace.Path),
                objects.MetadataLocation,
                objects.Tags ?? new Dictionary<string, string>());
        }
    }
}
