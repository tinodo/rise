using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rise.Simulation;

namespace Rise.Sim;

public static class RiseSimApplication
{
    private static readonly JsonSerializerOptions JsonOptions = new(
        JsonSerializerDefaults.Web)
    {
        WriteIndented = false,
        Converters =
        {
            new JsonStringEnumConverter(),
        },
    };

    public static async Task<int> RunAsync(
        string[] args,
        TextWriter output,
        TextWriter error,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(args);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        try
        {
            var options = Parse(args);
            if (options.Help)
            {
                WriteHelp(output);
                return 0;
            }

            if (options.Fuzz)
            {
                var fuzzReport = await new ExamFuzzer()
                    .RunAsync(
                        options.Seeds,
                        options.SeedStart,
                        cancellationToken: cancellationToken)
                    .ConfigureAwait(false);
                if (options.Json)
                {
                    output.WriteLine(JsonSerializer.Serialize(
                        FuzzJson.From(fuzzReport),
                        JsonOptions));
                }
                else
                {
                    WriteFuzzText(fuzzReport, output);
                }

                return 0;
            }

            var report = await new ExamSimulation()
                .RunBatchAsync(
                    SimulationScenarios.Create(options.Scenario, !options.NoReserves),
                    options.Seeds,
                    cancellationToken)
                .ConfigureAwait(false);
            if (options.Json)
            {
                var shape = BatchJson.From(report);
                output.WriteLine(JsonSerializer.Serialize(shape, JsonOptions));
            }
            else
            {
                WriteText(report, output);
            }

            return 0;
        }
        catch (OperationCanceledException)
        {
            return 1;
        }
        catch (Exception exception)
            when (exception is ArgumentException
                or InvalidOperationException)
        {
            error.WriteLine(exception.Message);
            error.WriteLine(
                "Gebruik: rise-sim --scenario <naam> --seeds <n> [--no-reserves] [--format text|json]");
            return 2;
        }
    }

    internal static SimOptions Parse(string[] args)
    {
        string? scenario = null;
        string? format = "text";
        int? seeds = null;
        long seedStart = 1;
        var fuzz = false;
        var help = false;
        var noReserves = false;
        for (var index = 0; index < args.Length; index++)
        {
            var argument = args[index];
            if (argument is "--help" or "-h")
            {
                help = true;
                continue;
            }

            if (argument == "--fuzz")
            {
                fuzz = true;
                continue;
            }

            if (argument == "--no-reserves")
            {
                noReserves = true;
                continue;
            }

            if (index + 1 >= args.Length)
            {
                throw new ArgumentException(
                    $"Ontbrekende waarde na '{argument}'.");
            }

            var value = args[++index];
            switch (argument)
            {
                case "--scenario":
                    scenario = value;
                    break;
                case "--seeds":
                    if (!int.TryParse(
                        value,
                        NumberStyles.None,
                        CultureInfo.InvariantCulture,
                        out var parsed)
                        || parsed <= 0)
                    {
                        throw new ArgumentException(
                            "--seeds moet een positief geheel getal zijn.");
                    }

                    seeds = parsed;
                    break;
                case "--seed-start":
                    if (!long.TryParse(
                        value,
                        NumberStyles.AllowLeadingSign,
                        CultureInfo.InvariantCulture,
                        out seedStart))
                    {
                        throw new ArgumentException(
                            "--seed-start moet een geheel getal zijn.");
                    }

                    break;
                case "--format":
                    format = value.Trim().ToLowerInvariant();
                    if (format is not ("text" or "json"))
                    {
                        throw new ArgumentException(
                            "--format moet 'text' of 'json' zijn.");
                    }

                    break;
                default:
                    throw new ArgumentException(
                        $"Onbekend argument '{argument}'.");
            }
        }

        if (help)
        {
            return new SimOptions(
                string.Empty,
                1,
                false,
                true,
                false,
                1);
        }

        if (!fuzz && string.IsNullOrWhiteSpace(scenario))
        {
            throw new ArgumentException(
                "Argument --scenario is verplicht.");
        }

        return new(
            scenario ?? string.Empty,
            seeds
                ?? throw new ArgumentException(
                    "Argument --seeds is verplicht."),
            string.Equals(
                format,
                "json",
                StringComparison.Ordinal),
            false,
            fuzz,
            seedStart,
            noReserves);
    }

    private static void WriteText(
        SimulationBatchReport report,
        TextWriter output)
    {
        output.WriteLine($"Scenario: {report.Scenario}");
        output.WriteLine($"Seeds: {report.SeedCount}");
        output.WriteLine(
            "Gereed op deadline: "
            + report.DeadlineSuccessFraction.ToString(
                "P2",
                CultureInfo.GetCultureInfo("nl-NL")));
        output.WriteLine(
            "Laagste aantal gereed op deadline: "
            + report.LowestReadyAtDeadline.ToString(
                CultureInfo.InvariantCulture));
        output.WriteLine(
            "Runs met golfstop: "
            + report.WaveStopRuns.ToString(
                CultureInfo.InvariantCulture));
        foreach (var percentile in report.Percentiles)
        {
            output.WriteLine(
                $"{percentile.Name}: "
                + FormatSeconds(percentile.Seconds));
        }

        if (report.LadderSteps.Count == 0)
        {
            output.WriteLine("Laddertrappen: geen");
        }
        else
        {
            output.WriteLine(
                "Laddertrappen: "
                + string.Join(
                    ", ",
                    report.LadderSteps.Select(
                        item => $"stap {item.Step}={item.Count}")));
        }

        output.WriteLine(
            "Aantal dubbele VM's: "
            + report.DuplicateVmCount.ToString(
                CultureInfo.InvariantCulture));
        output.WriteLine(
            "Aantal 429-antwoorden: "
            + report.ThrottleCount.ToString(
                CultureInfo.InvariantCulture));
    }

    private static void WriteHelp(TextWriter output)
    {
        output.WriteLine(
            "Gebruik: rise-sim --scenario <naam> --seeds <n> "
            + "[--no-reserves] [--format text|json]");
        output.WriteLine(
            "Fuzz: rise-sim --fuzz --seeds <n> "
            + "[--seed-start <s>] [--format text|json]");
        output.WriteLine(
            "Scenario's: "
            + string.Join(", ", SimulationScenarios.All));
    }

    private static string FormatSeconds(double? seconds) =>
        seconds is { } value
            ? value.ToString("F1", CultureInfo.InvariantCulture)
                + " s"
            : "niet bereikt";

    internal sealed record SimOptions(
        string Scenario,
        int Seeds,
        bool Json,
        bool Help,
        bool Fuzz,
        long SeedStart,
        bool NoReserves = false);

    private static void WriteFuzzText(
        FuzzBatchReport report,
        TextWriter output)
    {
        output.WriteLine($"Fuzz-seeds: {report.SeedCount}");
        output.WriteLine(
            $"Seedbereik: {report.SeedStart}-"
            + $"{report.SeedStart + report.SeedCount - 1}");
        foreach (var invariant in report.Invariants)
        {
            output.WriteLine(
                $"Invariant {(int)invariant.Invariant} "
                + $"{invariant.Invariant}: "
                + $"{invariant.Violations} schendingen; "
                + "eerste seeds: "
                + (invariant.FirstFailingSeeds.Count == 0
                    ? "geen"
                    : string.Join(
                        ", ",
                        invariant.FirstFailingSeeds)));
        }

        output.WriteLine(
            "Eerste falende seeds: "
            + (report.FailingSeeds.Count == 0
                ? "geen"
                : string.Join(", ", report.FailingSeeds)));
        output.WriteLine("Foutklassen, gesorteerd op aandeel:");
        foreach (var faultClass in report.FaultClasses)
        {
            var example = faultClass.Example;
            output.WriteLine(
                $"{faultClass.Code} | {faultClass.Name} | "
                + $"I{(int)faultClass.Invariant} | "
                + $"{faultClass.Violations} schendingen | "
                + $"{faultClass.SeedCount} seeds | "
                + faultClass.Share.ToString(
                    "P2",
                    CultureInfo.GetCultureInfo("nl-NL")));
            output.WriteLine(
                $"  {faultClass.Description}");
            output.WriteLine(
                "  Eerste seeds: "
                + (faultClass.FirstFailingSeeds.Count == 0
                    ? "geen"
                    : string.Join(
                        ", ",
                        faultClass.FirstFailingSeeds)));
            output.WriteLine(
                $"  Kleinste voorbeeld: seed {example.Seed}, "
                + $"N={example.RequiredPlaces}, "
                + $"plaatsen/host={example.PlacesPerHost}, "
                + $"pools={example.PoolCount}, "
                + $"crashes={example.CrashCount}, "
                + $"hash={example.TraceHash[..12]}.");
            output.WriteLine(
                $"  Hypothese: {faultClass.CoreHypothesis}");
            foreach (var entry in example.Trace
                .Where(item =>
                    item.Category
                        is "crash"
                            or "restart"
                            or "fault"
                            or "action")
                .Take(8))
            {
                output.WriteLine(
                    $"    tick {entry.Tick}: "
                    + $"{entry.Category}: {entry.Detail}");
            }
        }

        foreach (var sample in report.TraceSamples)
        {
            output.WriteLine(
                $"Spoor seed {sample.Seed} "
                + $"({sample.TraceHash[..12]}), "
                + $"N={sample.Scenario.Scenario.RequiredPlaces}, "
                + $"plaatsen/host="
                + $"{sample.Scenario.Scenario.Specification.PlacesPerHost}, "
                + $"pools={sample.Scenario.Scenario.Pools.Count}, "
                + $"crashes={sample.CrashCount}:");
            foreach (var violation in sample.Violations.Take(10))
            {
                output.WriteLine(
                    $"  {violation.Invariant}: {violation.Detail}");
            }

            foreach (var entry in sample.Trace
                .Where(entry =>
                    entry.Category
                        is "crash"
                            or "restart"
                            or "fault"
                            or "definitive"
                            or "unexpected"
                            or "action")
                .Take(30))
            {
                output.WriteLine(
                    $"  tick {entry.Tick}: "
                    + $"{entry.Category}: {entry.Detail}");
            }
        }
    }

    private sealed record BatchJson
    {
        public required string Scenario { get; init; }

        public required int SeedCount { get; init; }

        public required double DeadlineSuccessFraction { get; init; }

        public required IReadOnlyList<PercentileTime> Percentiles { get; init; }

        public required IReadOnlyList<LadderUse> LadderSteps { get; init; }

        public required long DuplicateVmCount { get; init; }

        public required long ThrottleCount { get; init; }

        public required long LowestReadyAtDeadline { get; init; }

        public required int WaveStopRuns { get; init; }

        public static BatchJson From(SimulationBatchReport report) =>
            new()
            {
                Scenario = report.Scenario,
                SeedCount = report.SeedCount,
                DeadlineSuccessFraction =
                    report.DeadlineSuccessFraction,
                Percentiles = report.Percentiles,
                LadderSteps = report.LadderSteps,
                DuplicateVmCount = report.DuplicateVmCount,
                ThrottleCount = report.ThrottleCount,
                LowestReadyAtDeadline = report.LowestReadyAtDeadline,
                WaveStopRuns = report.WaveStopRuns,
            };
    }

    private sealed record FuzzJson
    {
        public required long SeedStart { get; init; }

        public required long SeedCount { get; init; }

        public required IReadOnlyList<FuzzInvariantSummary> Invariants
        { get; init; }

        public required IReadOnlyList<long> FailingSeeds { get; init; }

        public required IReadOnlyList<FuzzFaultClassSummary> FaultClasses
        { get; init; }

        public required IReadOnlyList<FuzzTraceJson> TraceSamples
        { get; init; }

        public static FuzzJson From(FuzzBatchReport report) =>
            new()
            {
                SeedStart = report.SeedStart,
                SeedCount = report.SeedCount,
                Invariants = report.Invariants,
                FailingSeeds = report.FailingSeeds,
                FaultClasses = report.FaultClasses,
                TraceSamples = report.TraceSamples
                    .Select(run => new FuzzTraceJson(
                        run.Seed,
                        run.TraceHash,
                        run.Scenario.Scenario.RequiredPlaces,
                        run.Scenario.Scenario.Specification.PlacesPerHost,
                        run.Scenario.Scenario.Pools.Count,
                        run.CrashCount,
                        run.Violations,
                        run.Trace
                            .Where(entry =>
                                entry.Category
                                    is "crash"
                                        or "restart"
                                        or "fault"
                                        or "definitive"
                                        or "unexpected"
                                        or "action")
                            .Take(80)
                            .ToArray()))
                    .ToArray(),
            };
    }

    private sealed record FuzzTraceJson(
        long Seed,
        string TraceHash,
        long RequiredPlaces,
        int PlacesPerHost,
        int PoolCount,
        long CrashCount,
        IReadOnlyList<FuzzViolation> Violations,
        IReadOnlyList<FuzzTraceEntry> Trace);
}
