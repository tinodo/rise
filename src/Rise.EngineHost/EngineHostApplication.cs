using System.Text.Json;
using Rise.Plan;

namespace Rise.EngineHost;

/// <summary>The adapters of one run and what has to be disposed after it.</summary>
public sealed record EngineHostPorts(EnginePorts Ports, IDisposable? Resources = null);

/// <summary>The adapters of one cleanup and what has to be disposed after it.</summary>
public sealed record EngineHostCleanupPorts(CleanupPorts Ports, IDisposable? Resources = null);

/// <summary>The command line of rise-engine.</summary>
public static class EngineHostApplication
{
    public const string Usage =
        "Usage: rise-engine --config <file> [--action rollout|check|cleanup|cleanup-check] [--events <file>] "
        + "[--report <file>] [--force]";

    public static Task<int> RunAsync(
        IReadOnlyList<string> args,
        TextWriter output,
        TextWriter error,
        Func<EngineHostSetup, string, EngineHostPorts> createPorts,
        Func<TimeSpan, CancellationToken, Task> delay,
        CancellationToken cancellationToken) =>
        RunAsync(args, output, error, createPorts, AzureEnginePorts.CreateCleanup, delay, cancellationToken);

    public static async Task<int> RunAsync(
        IReadOnlyList<string> args,
        TextWriter output,
        TextWriter error,
        Func<EngineHostSetup, string, EngineHostPorts> createPorts,
        Func<EngineHostCleanupSetup, EngineHostCleanupPorts> createCleanupPorts,
        Func<TimeSpan, CancellationToken, Task> delay,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(args);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        ArgumentNullException.ThrowIfNull(createPorts);
        ArgumentNullException.ThrowIfNull(createCleanupPorts);
        ArgumentNullException.ThrowIfNull(delay);
        if (args.Any(argument => argument is "--help" or "-h"))
        {
            output.WriteLine(Usage);
            return EngineHostRun.Ready;
        }

        Func<Task<(int ExitCode, string Report)>> run;
        string? reportPath;
        try
        {
            var (options, force) = Options(args);
            if (!options.TryGetValue("--config", out var configFile))
            {
                throw new ArgumentException($"--config is required. {Usage}");
            }

            var action = (options.GetValueOrDefault("--action") ?? "rollout").ToLowerInvariant();
            if (action is not ("rollout" or "check" or "cleanup" or "cleanup-check"))
            {
                throw new ArgumentException($"'--action' is rollout, check, cleanup or cleanup-check. {Usage}");
            }

            if (force && action != "cleanup")
            {
                throw new ArgumentException($"'--force' goes only with --action cleanup. {Usage}");
            }

            var configPath = Path.GetFullPath(configFile);
            var config = EngineHostConfigReader.Read(configPath);
            reportPath = options.TryGetValue("--report", out var report) ? Path.GetFullPath(report) : null;
            if (action is "cleanup" or "cleanup-check")
            {
                if (options.ContainsKey("--events"))
                {
                    throw new ArgumentException($"'--events' goes only with rollout or check. {Usage}");
                }

                if (force)
                {
                    config = config with { Cleanup = config.Cleanup with { RemoveHostsWithSessions = true } };
                }

                var cleanup = EngineHostComposer.ComposeCleanup(config) with { CheckOnly = action == "cleanup-check" };
                run = () => CleanUpAsync(cleanup, createCleanupPorts, delay, output, cancellationToken);
            }
            else
            {
                var input = RequirementsInputReader.Read(
                    config.Requirements,
                    config.Subnets,
                    config.Catalog,
                    config.Evidence);
                var setup = EngineHostComposer.Compose(
                    config,
                    input,
                    EngineHostComposer.ReadUserData(config.ProfileFile),
                    EngineHostComposer.ReadEgressFiles(config, input)) with
                {
                    CheckOnly = action == "check",
                };
                var eventsPath = Path.GetFullPath(options.GetValueOrDefault("--events")
                    ?? Path.Combine(Path.GetDirectoryName(configPath)!, $"{config.ExamId}-events.jsonl"));

                // Fails before any VM exists when the events cannot be written.
                if (!setup.CheckOnly)
                {
                    using (File.Open(eventsPath, FileMode.OpenOrCreate, FileAccess.ReadWrite))
                    {
                    }
                }

                run = () => RollOutAsync(setup, eventsPath, createPorts, delay, output, cancellationToken);
            }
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
            var (exitCode, json) = await run().ConfigureAwait(false);
            if (reportPath is not null)
            {
                await File.WriteAllTextAsync(reportPath, json + "\n", CancellationToken.None).ConfigureAwait(false);
            }

            output.WriteLine(json);
            return exitCode;
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            error.WriteLine($"Failed: {exception.GetType().Name}: {EngineHostRun.Redact(exception.Message)}");
            return EngineHostRun.Unexpected;
        }
    }

    private static async Task<(int ExitCode, string Report)> RollOutAsync(
        EngineHostSetup setup,
        string eventsPath,
        Func<EngineHostSetup, string, EngineHostPorts> createPorts,
        Func<TimeSpan, CancellationToken, Task> delay,
        TextWriter output,
        CancellationToken cancellationToken)
    {
        var ports = createPorts(setup, eventsPath);
        using var resources = ports.Resources;
        var result = await EngineHostRun
            .RunAsync(setup, ports.Ports, delay, output.WriteLine, cancellationToken)
            .ConfigureAwait(false);
        return (result.ExitCode, PlanJson.SerializeValue(result));
    }

    private static async Task<(int ExitCode, string Report)> CleanUpAsync(
        EngineHostCleanupSetup setup,
        Func<EngineHostCleanupSetup, EngineHostCleanupPorts> createPorts,
        Func<TimeSpan, CancellationToken, Task> delay,
        TextWriter output,
        CancellationToken cancellationToken)
    {
        var ports = createPorts(setup);
        using var resources = ports.Resources;
        var result = await EngineHostCleanup
            .RunAsync(setup, ports.Ports, delay, output.WriteLine, cancellationToken)
            .ConfigureAwait(false);
        return (result.ExitCode, PlanJson.SerializeValue(result));
    }

    // --force is the only switch; every other option has a value.
    private static (Dictionary<string, string> Values, bool Force) Options(IReadOnlyList<string> args)
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        var force = false;
        for (var index = 0; index < args.Count; index++)
        {
            var name = args[index];
            if (name == "--force")
            {
                force = force ? throw new ArgumentException("'--force' is given twice.") : true;
                continue;
            }

            if (name is not ("--config" or "--action" or "--events" or "--report"))
            {
                throw new ArgumentException($"Unknown argument '{name}'. {Usage}");
            }

            if (index + 1 >= args.Count || args[index + 1].StartsWith("--", StringComparison.Ordinal))
            {
                throw new ArgumentException($"'{name}' needs a value. {Usage}");
            }

            if (!values.TryAdd(name, args[++index]))
            {
                throw new ArgumentException($"'{name}' is given twice.");
            }
        }

        return (values, force);
    }
}
