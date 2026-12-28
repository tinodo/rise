using System.Globalization;
using System.Text;
using System.Text.Json;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// Leest het antwoord van een managed Run Command van een gaststap. Alleen een rapport
/// met precies de vaste velden en waarden telt; alles anders is niet gelezen.
/// </summary>
internal static class GuestReportReader
{
    private const int MaximumReportBytes = 3_500;
    private const string StartMarker = "RISE-START ";
    private const string ReportMarker = "RISE-REPORT ";
    private const string BootTimeFormat = "yyyy-MM-dd'T'HH:mm:sszzz";

    public static string Slug(GuestStep step) =>
        step switch
        {
            GuestStep.FirstStart => "first-start",
            GuestStep.Enforcement => "enforcement",
            GuestStep.Register => "register",
            GuestStep.Probe => "probe",
            _ => throw new ArgumentOutOfRangeException(nameof(step), step, "Unknown guest step."),
        };

    public static GuestObservation Read(
        string body,
        GuestStep step,
        DateTimeOffset observedAtUtc)
    {
        using var document = JsonDocument.Parse(body);
        var properties = Property(document.RootElement, "properties");
        var view = Property(properties, "instanceView");
        var provisioning = Text(Property(properties, "provisioningState"));
        var execution = Text(Property(view, "executionState"));
        var lines = Output(Property(view, "output"))
            .Split('\n')
            .Select(line => line.Trim())
            .ToArray();

        var reportLine = lines.LastOrDefault(
            line => line.StartsWith(ReportMarker, StringComparison.Ordinal));
        var report = reportLine is null
            ? null
            : Parse(reportLine[ReportMarker.Length..], step);
        var finished = execution is "Succeeded" or "Failed" or "TimedOut" or "Canceled";
        GuestReadState state;
        if (report is not null)
        {
            state = GuestReadState.Reported;
        }
        else if (finished)
        {
            state = reportLine is not null
                ? GuestReadState.InvalidReport
                : lines.Contains(StartMarker + Slug(step), StringComparer.Ordinal)
                    ? GuestReadState.NoReport
                    : GuestReadState.NeverStarted;
        }
        else
        {
            state = provisioning is "Failed" or "Canceled" && execution is "" or "Unknown"
                ? GuestReadState.NeverStarted
                : GuestReadState.Running;
        }

        return new GuestObservation(
            state,
            observedAtUtc,
            report,
            execution.Length == 0 ? null : execution);
    }

    private static GuestReport? Parse(string json, GuestStep step)
    {
        if (Encoding.UTF8.GetByteCount(json) >= MaximumReportBytes)
        {
            return null;
        }

        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (!HasExactly(root, "schema", "step", "status", "exitCode", "reason", "bootTime", "facts")
                || Integer(root.GetProperty("schema")) != 1
                || Text(root.GetProperty("step")) != Slug(step))
            {
                return null;
            }

            GuestStepStatus? status = Text(root.GetProperty("status")) switch
            {
                "ok" => GuestStepStatus.Ok,
                "pending" => GuestStepStatus.Pending,
                "failed" => GuestStepStatus.Failed,
                _ => null,
            };
            var exitCode = Integer(root.GetProperty("exitCode"));
            var reason = root.GetProperty("reason");
            var bootTime = root.GetProperty("bootTime");
            var booted = default(DateTimeOffset);
            var facts = Facts(root.GetProperty("facts"), step);
            if (status is null
                || exitCode is null or < 0 or > 255
                || (status == GuestStepStatus.Ok && (exitCode != 0 || !Succeeded(facts)))
                || reason.ValueKind != JsonValueKind.String
                || !IsCode(Text(reason), 64, allowEmpty: true)
                || (bootTime.ValueKind != JsonValueKind.Null
                    && !DateTimeOffset.TryParseExact(
                        Text(bootTime),
                        BootTimeFormat,
                        CultureInfo.InvariantCulture,
                        DateTimeStyles.None,
                        out booted))
                || facts is null)
            {
                return null;
            }

            return new GuestReport(
                step,
                status.Value,
                exitCode.Value,
                Text(reason),
                bootTime.ValueKind == JsonValueKind.Null ? null : booted,
                facts);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static GuestFacts? Facts(JsonElement facts, GuestStep step) =>
        step switch
        {
            GuestStep.FirstStart => FirstStart(facts),
            GuestStep.Enforcement => Enforcement(facts),
            GuestStep.Register => Register(facts),
            _ => Probe(facts),
        };

    private static bool Succeeded(GuestFacts? facts) =>
        facts switch
        {
            FirstStartFacts first => first.FirstBoot == "success" && first.EntraJoined,
            EnforcementFacts enforcement => enforcement.Proof == "proven",
            RegisterFacts register => register.Registered,
            ProbeFacts probe => probe.Ready,
            _ => false,
        };

    private static FirstStartFacts? FirstStart(JsonElement facts)
    {
        if (!HasExactly(facts, "firstBoot", "entraJoined", "tenantId", "deviceId", "pendingReboot"))
        {
            return null;
        }

        var firstBoot = Text(facts.GetProperty("firstBoot"));
        var joined = Boolean(facts.GetProperty("entraJoined"));
        var tenant = facts.GetProperty("tenantId");
        var device = facts.GetProperty("deviceId");
        var pending = Boolean(facts.GetProperty("pendingReboot"));
        return firstBoot is "success" or "failed" or "running" or "missing"
            && joined is not null
            && IsIdentifierOrEmpty(tenant)
            && IsIdentifierOrEmpty(device)
            && pending is not null
                ? new FirstStartFacts(firstBoot, joined.Value, Text(tenant), Text(device), pending.Value)
                : null;
    }

    private static EnforcementFacts? Enforcement(JsonElement facts)
    {
        if (!HasExactly(facts, "proof", "blockedAfterSeconds", "repairedBy"))
        {
            return null;
        }

        var proof = Text(facts.GetProperty("proof"));
        var after = facts.GetProperty("blockedAfterSeconds");
        var repair = facts.GetProperty("repairedBy");
        var seconds = Integer(after);
        return proof is "proven" or "never" or "error" or "pending" or "absent"
            && (after.ValueKind == JsonValueKind.Null || seconds >= 0)
            && (repair.ValueKind == JsonValueKind.Null || IsCode(Text(repair), 48))
                ? new EnforcementFacts(
                    proof,
                    seconds,
                    repair.ValueKind == JsonValueKind.Null ? null : Text(repair))
                : null;
    }

    private static RegisterFacts? Register(JsonElement facts) =>
        HasExactly(facts, "registered") && Boolean(facts.GetProperty("registered")) is { } registered
            ? new RegisterFacts(registered)
            : null;

    private static ProbeFacts? Probe(JsonElement facts)
    {
        if (!HasExactly(facts, "ready", "imageVersion", "windowsBuild", "profile", "reasons"))
        {
            return null;
        }

        var ready = Boolean(facts.GetProperty("ready"));
        var image = facts.GetProperty("imageVersion");
        var build = facts.GetProperty("windowsBuild");
        var profile = facts.GetProperty("profile");
        var reasons = facts.GetProperty("reasons");
        if (ready is null
            || !IsShortTextOrNull(image, 40)
            || !IsShortTextOrNull(build, 40)
            || !IsShortTextOrNull(profile, 64)
            || reasons.ValueKind != JsonValueKind.Array
            || reasons.GetArrayLength() > 20
            || reasons.EnumerateArray().Any(item => !IsCode(Text(item), 48)))
        {
            return null;
        }

        return new ProbeFacts(
            ready.Value,
            TextOrNull(image),
            TextOrNull(build),
            TextOrNull(profile),
            reasons.EnumerateArray().Select(Text).ToArray());
    }

    private static bool HasExactly(JsonElement element, params string[] names)
    {
        if (element.ValueKind != JsonValueKind.Object)
        {
            return false;
        }

        var present = element.EnumerateObject().Select(property => property.Name).ToArray();
        return present.Length == names.Length
            && names.All(name => present.Contains(name, StringComparer.Ordinal));
    }

    private static JsonElement Property(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value)
            ? value
            : default;

    private static string Text(JsonElement element) =>
        element.ValueKind == JsonValueKind.String
            ? element.GetString() ?? string.Empty
            : string.Empty;

    private static string? TextOrNull(JsonElement element) =>
        element.ValueKind == JsonValueKind.Null ? null : Text(element);

    private static int? Integer(JsonElement element) =>
        element.ValueKind == JsonValueKind.Number && element.TryGetInt32(out var value)
            ? value
            : null;

    private static bool? Boolean(JsonElement element) =>
        element.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            _ => null,
        };

    private static bool IsCode(string value, int maximum, bool allowEmpty = false) =>
        (allowEmpty || value.Length > 0)
        && value.Length <= maximum
        && value.All(character => character is >= 'a' and <= 'z' or >= '0' and <= '9' or '-');

    private static bool IsIdentifierOrEmpty(JsonElement element) =>
        element.ValueKind == JsonValueKind.String
        && (Text(element).Length == 0 || Guid.TryParseExact(Text(element), "D", out _));

    private static bool IsShortTextOrNull(JsonElement element, int maximum) =>
        element.ValueKind == JsonValueKind.Null
        || (element.ValueKind == JsonValueKind.String
            && Text(element) is { Length: > 0 } text
            && text.Length <= maximum
            && text.All(character => character is >= ' ' and <= '~'));

    private static string Output(JsonElement output) =>
        output.ValueKind switch
        {
            JsonValueKind.String => Text(output),
            JsonValueKind.Array => string.Concat(
                output.EnumerateArray().Select(item =>
                    item.ValueKind == JsonValueKind.String ? Text(item) : Text(Property(item, "message")))),
            _ => string.Empty,
        };
}
