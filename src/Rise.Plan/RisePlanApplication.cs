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

            if (options.RequirementsPath is not null)
            {
                return RunRequirements(options, output);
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

    private static int RunRequirements(
        CommandOptions options,
        TextWriter output)
    {
        var input = RequirementsInputReader.Read(
            options.RequirementsPath!,
            options.SubnetsPath!,
            options.CatalogDirectory!,
            options.EvidencePath,
            options.Sensitivity);
        var report = RequirementsReport.Create(input);
        if (options.Format == OutputFormat.Json)
        {
            output.Write(RequirementsReportFormatter.FormatJson(report));
            output.Write('\n');
        }
        else
        {
            output.Write(RequirementsReportFormatter.Format(report));
        }

        return 0;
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
                and not "--format"
                and not "--requirements"
                and not "--subnets"
                and not "--catalog-dir"
                and not "--evidence")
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
                null,
                null,
                null,
                null,
                null);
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

        if (values.TryGetValue("--requirements", out var requirements))
        {
            foreach (var argument in new[] { "--exam", "--pools", "--stats", "--params" })
            {
                if (values.ContainsKey(argument))
                {
                    throw new ArgumentException(
                        $"{argument} hoort bij de vorm met --exam en --pools en kan niet samen met --requirements");
                }
            }

            if (flags.Contains("explain"))
            {
                throw new ArgumentException(
                    "--explain hoort bij de vorm met --exam en --pools");
            }

            if (!values.TryGetValue("--subnets", out var subnets)
                || string.IsNullOrWhiteSpace(subnets))
            {
                throw new ArgumentException(
                    "--subnets <bestand> is verplicht bij --requirements");
            }

            if (!values.TryGetValue("--catalog-dir", out var catalog)
                || string.IsNullOrWhiteSpace(catalog))
            {
                throw new ArgumentException(
                    "--catalog-dir <map> is verplicht bij --requirements");
            }

            values.TryGetValue("--evidence", out var evidence);
            return new CommandOptions(
                false,
                format,
                false,
                flags.Contains("sensitivity"),
                string.Empty,
                string.Empty,
                null,
                null,
                requirements,
                subnets,
                catalog,
                evidence);
        }

        foreach (var argument in new[] { "--subnets", "--catalog-dir", "--evidence" })
        {
            if (values.ContainsKey(argument))
            {
                throw new ArgumentException(
                    $"{argument} hoort bij --requirements");
            }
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
            parameters,
            null,
            null,
            null,
            null);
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
          rise-plan --requirements <bestand> --subnets <bestand> --catalog-dir <map> [--evidence <bestand>] [--format json|text] [--sensitivity]

        De eerste vorm plant een examen op vaste pools. De tweede vorm krijgt alleen eisen (vCPU, geheugen, GPU) en de subnetten die een mens aanwijst. RISE kiest dan zelf maten, zones en regio's uit de Azure-gegevens in de catalogusmap.

        Standaard is Nederlands tekstformaat. --format json levert het volledige plan als JSON. --explain voegt bij tekst de keuzegronden toe (alleen bij --exam). --sensitivity staat alleen voor een gevoeligheidsanalyse een probe-gewicht van 1,00 toe.

        """;

    private sealed record CommandOptions(
        bool ShowHelp,
        OutputFormat Format,
        bool Explain,
        bool Sensitivity,
        string ExamPath,
        string PoolsPath,
        string? StatsPath,
        string? ParamsPath,
        string? RequirementsPath,
        string? SubnetsPath,
        string? CatalogDirectory,
        string? EvidencePath);

    private enum OutputFormat
    {
        Text,
        Json,
    }
}
