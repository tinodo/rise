using System.Text.Json;
using Rise.Plan;

namespace Rise.EngineHost;

/// <summary>The adapters of one run and what has to be disposed after it.</summary>
public sealed record EngineHostPorts(EnginePorts Ports, IDisposable? Resources = null);

/// <summary>The command line of rise-engine.</summary>
public static class EngineHostApplication
{
    public const string Usage =
        "Usage: rise-engine --config <file> [--action rollout|check] [--events <file>] [--report <file>]";

    public static async Task<int> RunAsync(
        IReadOnlyList<string> args,
        TextWriter output,
        TextWriter error,
        Func<EngineHostSetup, string, EngineHostPorts> createPorts,
        Func<TimeSpan, CancellationToken, Task> delay,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(args);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        ArgumentNullException.ThrowIfNull(createPorts);
        ArgumentNullException.ThrowIfNull(delay);
        if (args.Any(argument => argument is "--help" or "-h"))
        {
            output.WriteLine(Usage);
            return EngineHostRun.Ready;
        }

        EngineHostSetup setup;
        string eventsPath;
        string? reportPath;
        try
        {
            var options = Options(args);
            if (!options.TryGetValue("--config", out var configFile))
            {
                throw new ArgumentException($"--config is required. {Usage}");
            }

            var action = options.GetValueOrDefault("--action") ?? "rollout";
            var checkOnly = "check".Equals(action, StringComparison.OrdinalIgnoreCase);
            if (!checkOnly && !"rollout".Equals(action, StringComparison.OrdinalIgnoreCase))
            {
                throw new ArgumentException($"'--action' is rollout or check. {Usage}");
            }

            var configPath = Path.GetFullPath(configFile);
            var config = EngineHostConfigReader.Read(configPath);
            setup = EngineHostComposer.Compose(
                config,
                RequirementsInputReader.Read(
                    config.Requirements,
                    config.Subnets,
                    config.Catalog,
                    config.Evidence),
                EngineHostComposer.ReadUserData(config.ProfileFile),
                EngineHostComposer.ReadEgressFiles(config)) with
            {
                CheckOnly = checkOnly,
            };
            eventsPath = Path.GetFullPath(options.GetValueOrDefault("--events")
                ?? Path.Combine(Path.GetDirectoryName(configPath)!, $"{config.ExamId}-events.jsonl"));

            // Fails before any VM exists when the events cannot be written.
            if (!checkOnly)
            {
                using (File.Open(eventsPath, FileMode.OpenOrCreate, FileAccess.ReadWrite))
                {
                }
            }

            reportPath = options.TryGetValue("--report", out var report) ? Path.GetFullPath(report) : null;
        }
        catch (Exception exception) when (exception is ArgumentException
            or IOException
            or UnauthorizedAccessException
            or JsonException
            or FormatException
            or OverflowException
            or InvalidOperationException)
        {
            error.WriteLine($"Configuration error: {EngineHostRun.Redact(exception.Message)}");
            return EngineHostRun.ConfigurationError;
        }

        try
        {
            var ports = createPorts(setup, eventsPath);
            using var resources = ports.Resources;
            var result = await EngineHostRun
                .RunAsync(setup, ports.Ports, delay, output.WriteLine, cancellationToken)
                .ConfigureAwait(false);
            var json = PlanJson.SerializeValue(result);
            if (reportPath is not null)
            {
                await File.WriteAllTextAsync(reportPath, json + "\n", CancellationToken.None).ConfigureAwait(false);
            }

            output.WriteLine(json);
            return result.ExitCode;
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            error.WriteLine($"Failed: {exception.GetType().Name}: {EngineHostRun.Redact(exception.Message)}");
            return EngineHostRun.Unexpected;
        }
    }

    private static Dictionary<string, string> Options(IReadOnlyList<string> args)
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        for (var index = 0; index < args.Count; index += 2)
        {
            var name = args[index];
            if (name is not ("--config" or "--action" or "--events" or "--report"))
            {
                throw new ArgumentException($"Unknown argument '{name}'. {Usage}");
            }

            if (index + 1 >= args.Count || args[index + 1].StartsWith("--", StringComparison.Ordinal))
            {
                throw new ArgumentException($"'{name}' needs a value. {Usage}");
            }

            if (!values.TryAdd(name, args[index + 1]))
            {
                throw new ArgumentException($"'{name}' is given twice.");
            }
        }

        return values;
    }
}
