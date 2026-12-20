using System.Text.Json;
using Rise.Core;

namespace Rise.Plan;

public static class RisePlanApplication
{
    public static int Run(
        string[] args,
        TextWriter output,
        TextWriter error)
    {
        ArgumentNullException.ThrowIfNull(args);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);

        try
        {
            var options = ParseArguments(args);
            if (options.ShowHelp)
            {
                output.Write(Usage);
                return 0;
            }

            var specification = PlanInputReader.ReadExam(
                options.ExamPath,
                options.Sensitivity);
            var pools = PlanInputReader.ReadPools(options.PoolsPath);
            var parameters = options.ParamsPath is null
                ? PlannerParameters.Default
                : PlanInputReader.ReadParameters(
                    options.ParamsPath,
                    options.Sensitivity);
            var statistics = options.StatsPath is null
                ? []
                : PlanInputReader.ReadStatistics(
                    options.StatsPath,
                    parameters);
            var plan = Planner.CreatePlan(
                specification,
                pools,
                statistics,
                parameters);

            if (options.Format == OutputFormat.Json)
            {
                output.Write(PlanJson.Serialize(plan));
                output.Write('\n');
            }
            else
            {
                output.Write(TextPlanFormatter.Format(
                    plan,
                    options.Explain));
            }

            return 0;
        }
        catch (JsonException exception)
        {
            var detail = exception.Message.Contains(
                    "could not be mapped",
                    StringComparison.OrdinalIgnoreCase)
                ? $"onbekend JSON-veld '{exception.Path ?? "?"}'"
                : exception.Message;
            error.WriteLine(
                $"Fout in JSON-invoer (regel {exception.LineNumber}, "
                + $"byte {exception.BytePositionInLine}): {detail}");
            return 2;
        }
        catch (ArgumentException exception)
        {
            error.WriteLine($"Fout in invoer: {exception.Message}");
            return 2;
        }
        catch (IOException exception)
        {
            error.WriteLine($"Bestand kon niet worden gelezen: {exception.Message}");
            return 2;
        }
        catch (UnauthorizedAccessException exception)
        {
            error.WriteLine($"Bestandstoegang geweigerd: {exception.Message}");
            return 2;
        }
        catch (OverflowException exception)
        {
            error.WriteLine($"Invoer overschrijdt de toegestane rekenwaarden: {exception.Message}");
            return 2;
        }
        catch (InvalidOperationException exception)
        {
            error.WriteLine($"Plan kan niet worden berekend: {exception.Message}");
            return 1;
        }
        catch (Exception exception)
        {
            error.WriteLine(
                $"Onverwachte invoerfout ({exception.GetType().Name}): {exception.Message}");
            return 1;
        }
    }

    private static CommandOptions ParseArguments(string[] args)
    {
        var values = new Dictionary<string, string>(
            StringComparer.Ordinal);
        var flags = new HashSet<string>(StringComparer.Ordinal);
        for (var index = 0; index < args.Length; index++)
        {
            var argument = args[index];
            if (argument is "--help" or "-h")
            {
                flags.Add("help");
                continue;
            }

            if (argument == "--explain")
            {
                flags.Add("explain");
                continue;
            }

            if (argument == "--sensitivity")
            {
                flags.Add("sensitivity");
                continue;
            }

            if (argument is not "--exam"
                and not "--pools"
                and not "--stats"
                and not "--params"
                and not "--format")
            {
                throw new ArgumentException(
                    $"onbekend argument '{argument}'");
            }

            if (!values.TryAdd(argument, ReadValue(args, ref index)))
            {
                throw new ArgumentException(
                    $"argument '{argument}' mag maar één keer voorkomen");
            }
        }

        if (flags.Contains("help"))
        {
            return new CommandOptions(
                true,
                OutputFormat.Text,
                false,
                flags.Contains("sensitivity"),
                string.Empty,
                string.Empty,
                null,
                null);
        }

        if (!values.TryGetValue("--exam", out var exam)
            || string.IsNullOrWhiteSpace(exam))
        {
            throw new ArgumentException("--exam <bestand> is verplicht");
        }

        if (!values.TryGetValue("--pools", out var pools)
            || string.IsNullOrWhiteSpace(pools))
        {
            throw new ArgumentException("--pools <bestand> is verplicht");
        }

        var format = OutputFormat.Text;
        if (values.TryGetValue("--format", out var formatText))
        {
            format = formatText.ToLowerInvariant() switch
            {
                "json" => OutputFormat.Json,
                "text" => OutputFormat.Text,
                _ => throw new ArgumentException(
                    "--format moet 'json' of 'text' zijn"),
            };
        }

        values.TryGetValue("--stats", out var stats);
        values.TryGetValue("--params", out var parameters);
        return new CommandOptions(
            false,
            format,
            flags.Contains("explain"),
            flags.Contains("sensitivity"),
            exam,
            pools,
            stats,
            parameters);
    }

    private static string ReadValue(string[] args, ref int index)
    {
        if (index + 1 >= args.Length)
        {
            throw new ArgumentException(
                $"argument '{args[index]}' vereist een waarde");
        }

        var value = args[++index];
        if (value.StartsWith("--", StringComparison.Ordinal))
        {
            throw new ArgumentException(
                $"argument '{args[index - 1]}' vereist een waarde");
        }

        return value;
    }

    private const string Usage =
        """
        Gebruik:
          rise-plan --exam <bestand> --pools <bestand> [--stats <bestand>] [--params <bestand>] [--format json|text] [--explain] [--sensitivity]

        Standaard is Nederlands tekstformaat. --format json levert het volledige plan als JSON. --explain voegt bij tekst de keuzegronden toe. --sensitivity staat alleen voor een gevoeligheidsanalyse een probe-gewicht van 1,00 toe.

        """;

    private sealed record CommandOptions(
        bool ShowHelp,
        OutputFormat Format,
        bool Explain,
        bool Sensitivity,
        string ExamPath,
        string PoolsPath,
        string? StatsPath,
        string? ParamsPath);

    private enum OutputFormat
    {
        Text,
        Json,
    }
}
