using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rise.Runner;

public sealed class RunConfiguration
{
    public string SubscriptionId { get; init; } = string.Empty;

    public string ExamName { get; init; } = string.Empty;

    [JsonRequired]
    public string Owner { get; init; } = null!;

    public int SeatCount { get; init; }

    public List<RunPoolConfiguration> Pools { get; init; } = [];

    public int MaxMinutes { get; init; }

    public int TickIntervalSeconds { get; init; }

    public bool ProbeEnabled { get; init; }

    public string DeleteAfter { get; init; } = string.Empty;

    public string ResourceGroupPrefix { get; init; } = string.Empty;
}

public sealed class RunPoolConfiguration
{
    public string Region { get; init; } = string.Empty;

    public List<string> Zones { get; init; } = [];

    public string VmSize { get; init; } = string.Empty;

    public decimal PricePerHourUsd { get; init; }
}

public static class RunConfigurationReader
{
    public static RunConfiguration Read(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        var fullPath = Path.GetFullPath(path);
        if (!File.Exists(fullPath))
        {
            throw new RunnerSafetyException(
                "ConfigFile",
                $"Configuratiebestand '{Path.GetFileName(fullPath)}' bestaat niet.");
        }

        try
        {
            return JsonSerializer.Deserialize<RunConfiguration>(
                File.ReadAllText(fullPath),
                Options)
                ?? throw new RunnerSafetyException(
                    "ConfigFile",
                    "De runconfiguratie is leeg.");
        }
        catch (JsonException exception)
        {
            throw new RunnerSafetyException(
                "ConfigFile",
                $"De runconfiguratie is geen geldige JSON: {exception.Message}");
        }
    }

    private static readonly JsonSerializerOptions Options = new()
    {
        PropertyNameCaseInsensitive = true,
        ReadCommentHandling = JsonCommentHandling.Skip,
        AllowTrailingCommas = true,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        NumberHandling = JsonNumberHandling.Strict,
    };
}
