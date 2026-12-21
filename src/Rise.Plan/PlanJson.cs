using System.Text.Json;
using System.Text.Json.Serialization;
using Rise.Core;

namespace Rise.Plan;

public static class PlanJson
{
    private static readonly JsonSerializerOptions Options = CreateOptions();

    public static string Serialize(ExaminationPlan plan)
    {
        ArgumentNullException.ThrowIfNull(plan);
        return JsonSerializer
            .Serialize(plan, Options)
            .Replace("\r\n", "\n", StringComparison.Ordinal);
    }

    public static string SerializeValue(object value)
    {
        ArgumentNullException.ThrowIfNull(value);
        return JsonSerializer
            .Serialize(value, Options)
            .Replace("\r\n", "\n", StringComparison.Ordinal);
    }

    public static JsonSerializerOptions CreateInputOptions()
    {
        return new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = true,
            ReadCommentHandling = JsonCommentHandling.Skip,
            AllowTrailingCommas = true,
            UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        };
    }

    public static void RejectDuplicateProperties(
        JsonElement element,
        string path)
    {
        ValidateElement(element, path, "$");
    }

    private static JsonSerializerOptions CreateOptions()
    {
        var options = new JsonSerializerOptions
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            WriteIndented = true,
        };
        options.Converters.Add(
            new JsonStringEnumConverter(JsonNamingPolicy.CamelCase));
        return options;
    }

    private static void ValidateElement(
        JsonElement element,
        string path,
        string jsonPath)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                var properties = new HashSet<string>(
                    StringComparer.OrdinalIgnoreCase);
                foreach (var property in element.EnumerateObject())
                {
                    if (!properties.Add(property.Name))
                    {
                        throw new ArgumentException(
                            $"Ongeldige invoer '{path}': JSON-veld "
                            + $"'{jsonPath}.{property.Name}' komt meer dan "
                            + "één keer voor.");
                    }

                    ValidateElement(
                        property.Value,
                        path,
                        $"{jsonPath}.{property.Name}");
                }

                break;
            case JsonValueKind.Array:
                var index = 0;
                foreach (var item in element.EnumerateArray())
                {
                    ValidateElement(
                        item,
                        path,
                        $"{jsonPath}[{index++}]");
                }

                break;
        }
    }
}
