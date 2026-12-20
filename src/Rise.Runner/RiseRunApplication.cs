using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;
using System.Collections.Concurrent;

namespace Rise.Runner;

public sealed record RunnerArguments(
    string ConfigPath,
    bool DryRun,
    bool CheckAccess,
    string? Fault);

public sealed class RiseRunOptions
{
    public Func<
        AzureRunLedger,
        Action<ArmHttpRequestStarted>,
        Action<ArmHttpEvidence>,
        ArmHttpClient>? ClientFactory
    { get; init; }

    public string? AllowedSubscriptionsPath { get; init; }

    public TimeProvider? TimeProvider { get; init; }

    public Func<TimeSpan, CancellationToken, Task>? Delay { get; init; }

    public Func<TimeSpan, CancellationToken, Task>? WatchdogDelay
    { get; init; }

    public TimeSpan? WatchdogTimeout { get; init; }
}

public static class RunnerArgumentParser
{
    public static RunnerArguments Parse(string[] args)
    {
        ArgumentNullException.ThrowIfNull(args);
        string? config = null;
        string? fault = null;
        var dryRun = false;
        var checkAccess = false;
        var faultSeen = false;
        for (var index = 0; index < args.Length; index++)
        {
            switch (args[index])
            {
                case "--config":
                    config = ReadValue(
                        args,
                        ref index,
                        "--config");
                    break;
                case "--dry-run":
                    if (dryRun)
                    {
                        throw new RunnerSafetyException(
                            "CliSyntax",
                            "--dry-run mag maar één keer voorkomen.");
                    }

                    dryRun = true;
                    break;
                case "--check-access":
                    if (checkAccess)
                    {
                        throw new RunnerSafetyException(
                            "CliSyntax",
                            "--check-access mag maar één keer voorkomen.");
                    }

                    checkAccess = true;
                    break;
                case "--fault":
                    if (faultSeen)
                    {
                        throw new RunnerSafetyException(
                            "CliSyntax",
                            "--fault mag maar één keer voorkomen.");
                    }

                    faultSeen = true;
                    fault = ReadValue(
                        args,
                        ref index,
                        "--fault");
                    break;
                default:
                    throw new RunnerSafetyException(
                        "CliSyntax",
                        $"Onbekend argument '{args[index]}'.");
            }
        }

        if (config is null)
        {
            throw new RunnerSafetyException(
                "CliSyntax",
                "Gebruik: rise-run --config <run.json> [--dry-run | --check-access] [--fault ...].");
        }

        if (checkAccess && (dryRun || fault is not null))
        {
            throw new RunnerSafetyException(
                "CliMode",
                "--check-access kan niet worden gecombineerd met --dry-run of --fault.");
        }

        return new RunnerArguments(
            config,
            dryRun,
            checkAccess,
            fault);
    }

    private static string ReadValue(
        string[] args,
        ref int index,
        string option)
    {
        if (index + 1 >= args.Length
            || args[index + 1].StartsWith(
                "--",
                StringComparison.Ordinal))
        {
            throw new RunnerSafetyException(
                "CliSyntax",
                $"{option} verwacht een waarde.");
        }

        index++;
        return args[index];
    }
}

public static class RiseRunApplication
{
    public static async Task<int> RunAsync(
        string[] args,
        TextWriter output,
        TextWriter error,
        RiseRunOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(args);
        ArgumentNullException.ThrowIfNull(output);
        ArgumentNullException.ThrowIfNull(error);
        options ??= new RiseRunOptions();
        try
        {
            var arguments = RunnerArgumentParser.Parse(args);
            var config = RunConfigurationReader.Read(
                arguments.ConfigPath);
            var fault = RunnerFaultParser.Parse(arguments.Fault);
            var allowedPath = options.AllowedSubscriptionsPath
                ?? Path.Combine(
                    AppContext.BaseDirectory,
                    "allowed-subscriptions.json");
            var allowed = RunnerSafetyPolicy
                .LoadAllowedSubscriptions(allowedPath);
            RunnerSafetyPolicy.Validate(config, allowed, fault);
            var outputDirectory = Path.GetDirectoryName(
                Path.GetFullPath(arguments.ConfigPath))
                ?? Directory.GetCurrentDirectory();
            if (arguments.CheckAccess)
            {
                return await RunAccessCheckAsync(
                    config,
                    output,
                    outputDirectory,
                    options,
                    cancellationToken).ConfigureAwait(false);
            }

            if (arguments.DryRun)
            {
                await RunDryRunAsync(
                    config,
                    fault,
                    output,
                    options.TimeProvider ?? TimeProvider.System)
                    .ConfigureAwait(false);
                return 0;
            }

            await RunLiveAsync(
                config,
                fault,
                output,
                outputDirectory,
                options,
                cancellationToken).ConfigureAwait(false);
            return 0;
        }
        catch (RunnerSafetyException exception)
        {
            await error
                .WriteLineAsync(
                    $"Veiligheidsregel {exception.Rule} weigert de run: {exception.Message}")
                .ConfigureAwait(false);
            return 2;
        }
        catch (OperationCanceledException)
        {
            await error
                .WriteLineAsync(
                    "De run is geannuleerd; verplichte cleanup is uitgevoerd of vastgelegd.")
                .ConfigureAwait(false);
            return 130;
        }
        catch (ArmAuthenticationException exception)
            when (!exception.CanRefresh)
        {
            await error
                .WriteLineAsync(
                    "Token verlopen of ongeldig: de run is gestopt. De gebruikte RISE_ARM_ACCESS_TOKEN kan niet worden vernieuwd; ruim de resource groups uit cleanup-needed.txt handmatig op.")
                .ConfigureAwait(false);
            return 1;
        }
        catch (Exception exception)
        {
            await error
                .WriteLineAsync(
                    $"Onverwachte fout in de eigen schil; de run is gestopt: {exception.Message}")
                .ConfigureAwait(false);
            return 1;
        }
    }

    private static async Task<int> RunAccessCheckAsync(
        RunConfiguration config,
        TextWriter output,
        string outputDirectory,
        RiseRunOptions options,
        CancellationToken cancellationToken)
    {
        var ledger = new AzureRunLedger();
        using var log = new RunLiveLog(
            Path.Combine(
                outputDirectory,
                $"{config.ExamName}-calls.log"),
            output,
            options.TimeProvider);
        log.Phase("Toegangscontrole gestart.");
        await WarnAboutStaticEnvironmentTokenAsync(
            output,
            log).ConfigureAwait(false);
        using var client = options.ClientFactory?.Invoke(
            ledger,
            log.ArmStarted,
            evidence =>
            {
                ledger.Record(evidence);
                log.ArmCompleted(evidence);
            })
            ?? CreateClient(
                ledger,
                config.SubscriptionId,
                log.ArmStarted,
                log.ArmCompleted);
        var result = await SubscriptionAccessChecker
            .CheckAsync(
                client,
                config.SubscriptionId,
                cancellationToken)
            .ConfigureAwait(false);
        await output
            .WriteLineAsync(
                $"Toegangscontrole HTTP: {result.HttpStatus}")
            .ConfigureAwait(false);
        await output
            .WriteLineAsync(
                $"Weergavenaam: {result.DisplayName ?? "<niet beschikbaar>"}")
            .ConfigureAwait(false);
        await output
            .WriteLineAsync(
                $"Subscription-status: {result.State ?? "<niet beschikbaar>"}")
            .ConfigureAwait(false);
        await output
            .WriteLineAsync(
                $"Tokenbron: {client.CredentialSource}")
            .ConfigureAwait(false);
        await output
            .WriteLineAsync(
                $"Token verloopt UTC: {(client.KnownTokenExpiresOn is { } expiry ? expiry.ToString("O") : "<onbekend>")}")
            .ConfigureAwait(false);
        if (result.ErrorCode is not null)
        {
            await output
                .WriteLineAsync(
                    $"Foutcode: {result.ErrorCode}")
                .ConfigureAwait(false);
        }

        log.Phase(
            result.Succeeded
                ? "Toegangscontrole afgerond."
                : "Toegangscontrole mislukt.");
        return result.Succeeded ? 0 : 1;
    }

    private static Task RunDryRunAsync(
        RunConfiguration config,
        RunnerFault? fault,
        TextWriter output,
        TimeProvider timeProvider)
    {
        var now = timeProvider.GetUtcNow();
        var capacity = RunPlanner.DryRunCapacity(
            config,
            now,
            fault);
        var plan = RunPlanner.CreatePlan(
            config,
            capacity,
            now);
        output.WriteLine(
            "DRY-RUN: geen Azure-aanroep wordt uitgevoerd.");
        output.WriteLine(
            $"Tags: purpose=rise-proof, rise-proof={config.ExamName}, owner={config.Owner}, delete-after={config.DeleteAfter}");
        output.WriteLine(
            $"Geraamde kosten: {plan.Cost.TotalUsd:0.000000} USD.");
        foreach (var region in config.Pools
            .Select(pool => pool.Region)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(region => region, StringComparer.Ordinal))
        {
            output.WriteLine(
                $"PUT resource group {config.ResourceGroupPrefix}<deterministisch> ({region})");
            output.WriteLine(
                $"PUT virtual network en subnet ({region})");
            output.WriteLine(
                $"GET Microsoft.Compute locations/{region}/usages");
            output.WriteLine(
                $"GET Microsoft.Compute skus ($filter location eq '{region}')");
            output.WriteLine(
                $"GET Azure Retail Prices ({region})");
        }

        if (fault?.Kind == RunnerFaultKind.PolicyDeny)
        {
            output.WriteLine(
                $"PUT policy assignment (alleen resource group van {fault.Region})");
            output.WriteLine(
                $"PUT/DELETE policy-proef VNets ({fault.Region}, maximaal 20)");
        }
        else if (fault?.Kind ==
            RunnerFaultKind.OverstateQuota)
        {
            output.WriteLine(
                $"K1-foutinspuiting: {fault.Region} rapporteert {fault.Value} vrije vCPU's.");
        }

        foreach (var pool in plan.Pools)
        {
            output.WriteLine(
                $"PUT/observe {pool.AttemptVms} NIC/VM in pool {pool.Pool.Key.StableId}");
        }

        output.WriteLine(
            "Aan het einde: DELETE en poll alle run-resource groups parallel (20 minuten per groep, 30 minuten overall).");
        output.WriteLine(
            $"Planner: {plan.Pools.Sum(pool => pool.AttemptVms)} VM's, {plan.Pools.Count} geselecteerde pools.");
        return Task.CompletedTask;
    }

    private static async Task RunLiveAsync(
        RunConfiguration config,
        RunnerFault? fault,
        TextWriter output,
        string outputDirectory,
        RiseRunOptions options,
        CancellationToken cancellationToken)
    {
        var timeProvider = options.TimeProvider
            ?? TimeProvider.System;
        var started = timeProvider.GetUtcNow();
        var completed = started;
        DateTimeOffset? readyAt = null;
        var cleanupStatus = "NotStarted";
        var outcome = "Unknown";
        ReconcileExamState? lastState = null;
        ExaminationPlan? plan = null;
        CollectingEventSink? collectingEvents = null;
        JsonLinesEventSink? fileEvents = null;
        Exception? executionFailure = null;
        string? cleanupNeededReason = null;
        var cleanupNeededResourceGroups =
            new List<string>();
        var resourceGroupCleanup =
            new ConcurrentBag<
                ResourceGroupCleanupReport>();
        var ledger = new AzureRunLedger();
        using var liveLog = new RunLiveLog(
            Path.Combine(
                outputDirectory,
                $"{config.ExamName}-calls.log"),
            output,
            timeProvider);
        liveLog.Phase(
            $"Run gestart; watchdog {config.MaxMinutes + 3} minuten.");
        await WarnAboutStaticEnvironmentTokenAsync(
            output,
            liveLog).ConfigureAwait(false);
        using var client = options.ClientFactory?.Invoke(
            ledger,
            liveLog.ArmStarted,
            evidence =>
            {
                ledger.Record(evidence);
                liveLog.ArmCompleted(evidence);
            })
            ?? CreateClient(
                ledger,
                config.SubscriptionId,
                liveLog.ArmStarted,
                liveLog.ArmCompleted);
        var profiles = new AzureSkuProfileStore();
        var controller = new AzureRunController(
            client,
            config,
            profiles,
            options.Delay,
            timeProvider,
            liveLog.Phase);
        var cleanupGuard = new CleanupGuard();

        try
        {
            await cleanupGuard.ExecuteAsync(
                async workCancellation =>
                {
                    var watchdogTimeout =
                        options.WatchdogTimeout
                        ?? TimeSpan.FromMinutes(
                            config.MaxMinutes + 3);
                    await RunWatchdog
                        .ExecuteAsync(
                            async watchdogCancellation =>
                            {
                                liveLog.Phase(
                                    "Provisioning gestart.");
                                await controller
                                    .ProvisionAsync(
                                        watchdogCancellation)
                                    .ConfigureAwait(false);
                                if (fault?.Kind == RunnerFaultKind.PolicyDeny)
                                {
                                    liveLog.Phase(
                                        "Policy-foutinspuiting starten.");
                                    await controller
                                        .ActivatePolicyFaultAsync(
                                            fault,
                                            watchdogCancellation)
                                        .ConfigureAwait(false);
                                }

                                await RunCapacityPlanAndTicksAsync(
                                    config,
                                    fault,
                                    outputDirectory,
                                    options,
                                    client,
                                    controller,
                                    profiles,
                                    liveLog,
                                    ledger,
                                    timeProvider,
                                    started,
                                    watchdogCancellation,
                                    state =>
                                    {
                                        lastState = state;
                                    },
                                    result =>
                                    {
                                        plan = result;
                                    },
                                    events =>
                                    {
                                        collectingEvents = events.Collecting;
                                        fileEvents = events.File;
                                    },
                                    ready =>
                                    {
                                        readyAt = ready;
                                    },
                                    value =>
                                    {
                                        outcome = value;
                                    }).ConfigureAwait(false);
                            },
                            watchdogTimeout,
                            options.WatchdogDelay ?? Task.Delay,
                            workCancellation).ConfigureAwait(false);
                },
                async cleanupCancellation =>
                {
                    liveLog.Phase(
                        "Opruimen gestart.");
                    var failures =
                        new ConcurrentBag<Exception>();
                    try
                    {
                        await controller
                            .RemovePolicyAssignmentsAsync(
                                cleanupCancellation)
                            .ConfigureAwait(false);
                    }
                    catch (Exception exception)
                    {
                        if (IsNonRefreshableAuthenticationFailure(
                            exception,
                            out _))
                        {
                            cleanupNeededReason =
                                "RISE_ARM_ACCESS_TOKEN is verlopen of ongeldig; Azure kan het token niet vernieuwen.";
                            cleanupNeededResourceGroups.AddRange(
                                controller.Scopes.Select(
                                    scope =>
                                        scope.ResourceGroupName));
                            liveLog.Phase(
                                "Token verlopen: automatische cleanup is niet mogelijk; resource groups vereisen handmatige cleanup.");
                        }

                        failures.Add(exception);
                    }

                    var cleanupGateway =
                        new BoundedComputeGateway(
                            new AzureComputeGateway(
                                client,
                                controller.Scopes,
                                profiles,
                                timeProvider: timeProvider),
                            config.SubscriptionId,
                            config.ResourceGroupPrefix,
                            liveLog.Phase);
                    var cleanupRequests = controller.Scopes
                        .OrderBy(
                            item => item.StableId,
                            StringComparer.Ordinal)
                        .Select(scope =>
                        {
                            var pool = RunPlanner.BuildPoolKeys(
                                config)
                                .First(item =>
                                    item.Region == scope.Region);
                            return new DeleteResourceGroupRequest(
                                config.ExamName,
                                pool,
                                scope.ResourceGroupName);
                        })
                        .ToArray();
                    var cleanupResults =
                        await ResourceGroupCleanupBatch
                            .DeleteAllAsync(
                                cleanupRequests,
                                cleanupGateway
                                    .DeleteResourceGroupForCleanupAsync,
                                cleanupCancellation)
                            .ConfigureAwait(false);
                    foreach (var result in cleanupResults)
                    {
                        var state = result.State;
                        resourceGroupCleanup.Add(
                            new ResourceGroupCleanupReport(
                                result.ResourceGroupName,
                                state.ToString(),
                                result.AcceptedByAzure,
                                result.HttpStatus,
                                result.AzureErrorCode,
                                result.AzureErrorMessage
                                    ?? state switch
                                    {
                                        ResourceGroupCleanupState.DeletedConfirmed =>
                                            "verwijdering bevestigd",
                                        ResourceGroupCleanupState.DeleteAcceptedPending =>
                                            "verwijdering loopt nog in Azure; controleer met az group list",
                                        _ =>
                                            "DELETE niet geaccepteerd; handmatig opruimen",
                                    }));
                        if (state
                            != ResourceGroupCleanupState.DeletedConfirmed)
                        {
                            lock (cleanupNeededResourceGroups)
                            {
                                cleanupNeededResourceGroups.Add(
                                    result.ResourceGroupName);
                            }
                        }

                        if (result.AzureErrorCode is { } code
                            && code.Contains(
                                "Authentication",
                                StringComparison.OrdinalIgnoreCase)
                            && cleanupNeededReason is null)
                        {
                            cleanupNeededReason =
                                "Azure-authenticatie is verlopen; cleanup vereist handmatige actie.";
                            liveLog.Phase(
                                "Token verlopen: handmatige cleanup vereist voor de niet verwijderde resource groups.");
                        }
                    }

                    cleanupStatus =
                        resourceGroupCleanup.All(
                            item => item.State
                                == ResourceGroupCleanupState.DeletedConfirmed
                                    .ToString())
                            ? "Succeeded"
                            : resourceGroupCleanup.Any(
                                item => item.DeleteAccepted)
                                ? "DeleteAcceptedPending"
                                : "ManualRequired";
                    if (cleanupStatus
                            == "DeleteAcceptedPending"
                        && cleanupNeededReason is null)
                    {
                        cleanupNeededReason =
                            "Azure heeft de DELETE geaccepteerd; Azure voltooit de verwijdering nog asynchroon. Controleer met az group list.";
                    }
                    liveLog.Phase(
                        cleanupStatus == "Succeeded"
                            ? "Opruimen voltooid."
                            : "Opruimen voltooid met fouten.");
                    if (failures.Count > 0
                        || resourceGroupCleanup.Any(
                            item =>
                                !item.DeleteAccepted
                                && item.State
                                    == ResourceGroupCleanupState.DeleteNotAccepted
                                        .ToString()))
                    {
                        throw new AggregateException(
                            "Eén of meer verplichte cleanupacties zijn mislukt.",
                            failures);
                    }
                },
                cancellationToken).ConfigureAwait(false);
        }
        catch (Exception exception)
        {
            executionFailure = exception;
            if (IsNonRefreshableAuthenticationFailure(
                exception,
                out _))
            {
                outcome =
                    "Token verlopen; handmatige cleanup vereist";
                cleanupNeededReason ??=
                    "RISE_ARM_ACCESS_TOKEN is verlopen of ongeldig; Azure kan het token niet vernieuwen.";
                cleanupNeededResourceGroups.AddRange(
                    controller.Scopes.Select(
                        scope => scope.ResourceGroupName));
            }
            else if (outcome == "Unknown")
            {
                outcome = "Run fout";
            }
        }
        finally
        {
            completed = timeProvider.GetUtcNow();
            if (fileEvents is not null)
            {
                await fileEvents
                    .DisposeAsync()
                    .ConfigureAwait(false);
            }
        }

        var report = RunReportWriter.Build(
            config.ExamName,
            started,
            completed,
            readyAt,
            plan?.Cost.TotalUsd ?? 0,
            cleanupStatus,
            outcome,
            lastState,
            collectingEvents?.Snapshot() ?? [],
            ledger,
            cleanupNeededResourceGroups,
            cleanupNeededReason,
            resourceGroupCleanup);
        await RunReportWriter
            .WriteAsync(report, outputDirectory)
            .ConfigureAwait(false);
        if (cleanupNeededResourceGroups.Count > 0)
        {
            await File.WriteAllLinesAsync(
                Path.Combine(
                    outputDirectory,
                    "cleanup-needed.txt"),
                [
                    cleanupNeededReason
                        ?? "Handmatige cleanup vereist.",
                    .. resourceGroupCleanup
                        .Where(item =>
                            item.State
                                != ResourceGroupCleanupState.DeletedConfirmed
                                    .ToString())
                        .OrderBy(
                            item => item.ResourceGroupName,
                            StringComparer.Ordinal)
                        .Select(item =>
                            $"{item.ResourceGroupName}: {item.State} (HTTP {item.HttpStatus?.ToString() ?? "-"}) - {item.Detail ?? "handmatig controleren"}")
                ],
                new System.Text.UTF8Encoding(
                    encoderShouldEmitUTF8Identifier: false))
                .ConfigureAwait(false);
        }
        await output
            .WriteLineAsync(
                $"Rapport: {Path.Combine(outputDirectory, $"{config.ExamName}-report.json")}")
            .ConfigureAwait(false);
        if (executionFailure is not null)
        {
            if (IsNonRefreshableAuthenticationFailure(
                executionFailure,
                out var authenticationException))
            {
                throw authenticationException;
            }

            System.Runtime.ExceptionServices
                .ExceptionDispatchInfo.Capture(executionFailure)
                .Throw();
        }
    }

    private static bool IsNonRefreshableAuthenticationFailure(
        Exception exception,
        out ArmAuthenticationException authenticationException)
    {
        foreach (var current in Flatten(exception))
        {
            if (current is ArmAuthenticationException authentication
                && !authentication.CanRefresh)
            {
                authenticationException = authentication;
                return true;
            }
        }

        authenticationException = null!;
        return false;
    }

    private static IEnumerable<Exception> Flatten(
        Exception exception)
    {
        if (exception is AggregateException aggregate)
        {
            foreach (var inner in aggregate.InnerExceptions)
            {
                foreach (var descendant in Flatten(inner))
                {
                    yield return descendant;
                }
            }

            yield break;
        }

        yield return exception;
        if (exception.InnerException is not null)
        {
            foreach (var inner in Flatten(
                exception.InnerException))
            {
                yield return inner;
            }
        }
    }

    private static async Task RunCapacityPlanAndTicksAsync(
        RunConfiguration config,
        RunnerFault? fault,
        string outputDirectory,
        RiseRunOptions options,
        ArmHttpClient client,
        AzureRunController controller,
        AzureSkuProfileStore profiles,
        RunLiveLog liveLog,
        AzureRunLedger ledger,
        TimeProvider timeProvider,
        DateTimeOffset started,
        CancellationToken cancellationToken,
        Action<ReconcileExamState?> setState,
        Action<ExaminationPlan> setPlan,
        Action<RunEventSinks> setEventSinks,
        Action<DateTimeOffset?> setReadyAt,
        Action<string> setOutcome)
    {
        var capacityOptions =
            new AzureCapacityProviderOptions(
                config.Pools
                    .GroupBy(
                        pool => pool.VmSize,
                        StringComparer.Ordinal)
                    .ToDictionary(
                        group => group.Key,
                        group => group.Max(
                            pool => pool.PricePerHourUsd),
                        StringComparer.Ordinal),
                fault is
                {
                    Kind: RunnerFaultKind.OverstateQuota
                }
                    ? new Dictionary<string, long>
                    {
                        [fault.Region] = fault.Value!.Value,
                    }
                    : null);
        var capacity = new AzureCapacityProvider(
            client,
            controller.Scopes,
            profiles,
            capacityOptions,
            timeProvider);
        liveLog.Phase("K1 ophalen gestart.");
        var capacityResponse = await capacity
            .GetAsync(
                new CapacityRequest(
                    config.ExamName,
                    RunPlanner.BuildPoolKeys(config),
                    timeProvider.GetUtcNow()),
                cancellationToken)
            .ConfigureAwait(false);
        if (!capacityResponse.Succeeded
            || capacityResponse.Value is null)
        {
            throw new InvalidOperationException(
                $"K1 mislukte ({capacityResponse.HttpStatus}, {capacityResponse.AzureErrorCode}): {capacityResponse.AzureErrorMessage}");
        }

        liveLog.Phase(
            $"K1 opgehaald: {capacityResponse.Value.Count} poolantwoorden.");
        var plan = RunPlanner.CreatePlan(
            config,
            capacityResponse.Value,
            timeProvider.GetUtcNow());
        setPlan(plan);
        var poolCounts = string.Join(
            ", ",
            plan.Pools.Select(pool =>
                $"{pool.Pool.Key.Region}/{pool.Pool.Key.Zone}={pool.AttemptVms}"));
        liveLog.Phase(
            $"Plan gemaakt: {plan.Pools.Sum(pool => pool.AttemptVms)} VM's; {poolCounts}.");

        var state = ReconcileExamState.FromPlan(plan);
        setState(state);
        liveLog.Phase(
            $"Reconcile-state gemaakt: {state.Seats.Count} plaatsen.");
        liveLog.Phase(
            $"Reconcile-pools: {string.Join(", ", state.Seats.Select(seat => seat.Pool.StableId).Distinct(StringComparer.Ordinal))}; K1-pools: {string.Join(", ", capacityResponse.Value.Select(answer => answer.Key.StableId))}.");
        var store = new InMemorySeatStore();
        await store
            .SeedAsync(state, cancellationToken)
            .ConfigureAwait(false);
        var eventsPath = Path.Combine(
            outputDirectory,
            $"{config.ExamName}-events.jsonl");
        await File
            .WriteAllTextAsync(
                eventsPath,
                string.Empty,
                cancellationToken)
            .ConfigureAwait(false);
        var fileEvents = new JsonLinesEventSink(eventsPath);
        var collectingEvents = new CollectingEventSink(fileEvents);
        setEventSinks(
            new RunEventSinks(fileEvents, collectingEvents));
        var rawCompute = new AzureComputeGateway(
            client,
            controller.Scopes,
            profiles,
            timeProvider: timeProvider);
        var compute = new BoundedComputeGateway(
            rawCompute,
            config.SubscriptionId,
            config.ResourceGroupPrefix,
            liveLog.Phase,
            (pool, code, message) =>
            {
                if (capacity.InvalidateAfterFailure(
                    pool,
                    code,
                    message))
                {
                    liveLog.Phase(
                        $"K1-cache ongeldig gemaakt voor {pool.Region} na {code}.");
                }
            });
        var probe = new RunCommandProbe(
            client,
            controller.Scopes,
            config.ProbeEnabled,
            timeProvider,
            diagnosticSink: liveLog.Probe);
        var runner = new TickRunner(
            new TimeProviderClock(timeProvider),
            store,
            compute,
            capacity,
            new DisabledAvdGateway(),
            probe,
            new DisabledIdentityGateway(timeProvider),
            collectingEvents,
            new TickRunnerOptions(
                Math.Min(
                    4,
                    RunnerSafetyPolicy.MaximumVmsPerRun),
                25),
            initialGovernorState: SeedInitialGovernor(
                config,
                timeProvider.GetUtcNow()));
        var parameters = new ReconcileParameters(
            avdEnabled: false,
            maxActionsPerTick: 4,
            createTimeoutSeconds:
                Math.Max(60, config.MaxMinutes * 60),
            probeTimeoutSeconds: Math.Max(
                60,
                config.MaxMinutes * 60),
            maxRetries: 3,
            jitterSeed: 0,
            mixingAllowed: true,
            tickBudgetSeconds: 25,
            rolloutAttemptFactor: 2m,
            requireFreshK1: true);
        var deadline = started.AddMinutes(config.MaxMinutes);
        var request = new TickRequest(
            config.ExamName,
            parameters,
            rolloutStartedAtUtc: started);
        var tickNumber = 0;
        DateTimeOffset? readyAt = null;
        while (timeProvider.GetUtcNow() <= deadline)
        {
            cancellationToken.ThrowIfCancellationRequested();
            tickNumber++;
            liveLog.Phase($"Tick {tickNumber} gestart.");
            var callOffset = ledger.Snapshot().Count;
            var tick = await runner
                .RunAsync(request, cancellationToken)
                .ConfigureAwait(false);
            state = await store
                .LoadExamAsync(
                    config.ExamName,
                    cancellationToken)
                .ConfigureAwait(false);
            setState(state);
            var ready = state?.Seats.Count(
                seat => seat.Role == SeatRole.Exam
                    && seat.State == SeatState.Ready)
                ?? 0;
            var bucketSummary = string.Join(
                ",",
                tick.GovernorState.Buckets
                    .Where(bucket =>
                        bucket.Key.Kind is
                            GovernorCallKind.ArmRead
                            or GovernorCallKind.ComputeHighCostGet)
                    .OrderBy(bucket =>
                        bucket.Key.StableId,
                        StringComparer.Ordinal)
                    .Select(bucket =>
                        $"{bucket.Key.Kind}:{bucket.AvailableTokens:0.###}"));
            var callSummary = SummarizeCalls(
                ledger,
                callOffset);
            liveLog.Phase(
                $"Tick {tickNumber}: {ready} Ready; {state?.Seats.Count ?? 0} plaatsen; {tick.Decision.Actions.Count} acties; {tick.ExternalCalls} externe aanroepen; calls {callSummary}; governor {bucketSummary}.");
            LogSeatProgress(
                liveLog,
                probe,
                state,
                timeProvider.GetUtcNow(),
                parameters.ReadinessEvidenceMaxAge,
                parameters.AvdEnabled);
            if (state is not null && ready >= config.SeatCount)
            {
                readyAt = timeProvider.GetUtcNow();
                setReadyAt(readyAt);
                setOutcome("R >= N bereikt");
                break;
            }

            var delay = options.Delay ?? Task.Delay;
            await delay(
                TimeSpan.FromSeconds(
                    config.TickIntervalSeconds),
                cancellationToken).ConfigureAwait(false);
        }

        if (readyAt is null)
        {
            setOutcome(
                "R >= N niet bereikt binnen maxMinutes");
        }
    }

    private static void LogSeatProgress(
        RunLiveLog log,
        RunCommandProbe probe,
        ReconcileExamState? state,
        DateTimeOffset nowUtc,
        TimeSpan readinessEvidenceMaxAge,
        bool avdEnabled)
    {
        if (state is null)
        {
            return;
        }

        foreach (var seat in state.Seats
            .OrderBy(item => item.SeatNumber))
        {
            var diagnostic = probe.GetDiagnostic(
                seat.Resources.VmName);
            var reason = SeatReason(
                seat,
                diagnostic,
                nowUtc,
                readinessEvidenceMaxAge,
                avdEnabled);
            log.Seat(
                seat.SeatNumber,
                seat.Attempt,
                seat.State.ToString(),
                seat.OperationPhase.ToString(),
                reason);
        }
    }

    private static string SeatReason(
        Seat seat,
        RunCommandDiagnostic? diagnostic,
        DateTimeOffset nowUtc,
        TimeSpan readinessEvidenceMaxAge,
        bool avdEnabled)
    {
        if (seat.State == SeatState.Ready)
        {
            return "gereedheidsbewijs geldig";
        }

        if (seat.State == SeatState.Planned)
        {
            return "wacht op batchvrijgave";
        }

        if (diagnostic?.Succeeded == true)
        {
            if (nowUtc - diagnostic.ObservedAtUtc
                > readinessEvidenceMaxAge)
            {
                return "geldig probebewijs is te oud";
            }

            return avdEnabled
                ? diagnostic.Reason
                : "geldig probebewijs; geen AVD-drainbewijs nodig";
        }

        if (seat.State == SeatState.Creating
            && seat.OperationPhase
                is SeatOperationPhase.BeforeCreate
                    or SeatOperationPhase.None)
        {
            return "wacht op eerste VM-PUT na persistente BeforeCreate-claim";
        }

        if (seat.State == SeatState.Creating
            && seat.OperationPhase
                == SeatOperationPhase.CreateSubmitted)
        {
            return diagnostic?.Reason
                ?? "wacht op VM-waarneming";
        }

        if (diagnostic is not null)
        {
            return diagnostic.Reason;
        }

        return seat.State is SeatState.Provisioned
                or SeatState.Creating
            ? "probe nog niet gestart"
            : seat.FailureReason?.ToString()
                ?? "geen nieuw extern bewijs";
    }

    private static string SummarizeCalls(
        AzureRunLedger ledger,
        int offset)
    {
        var counts = ledger
            .Snapshot()
            .Skip(offset)
            .GroupBy(entry => entry.Kind, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group =>
                $"{group.Key}={group.Count()}")
            .ToArray();
        return counts.Length == 0
            ? "geen"
            : string.Join(",", counts);
    }

    private static GovernorSnapshot SeedInitialGovernor(
        RunConfiguration config,
        DateTimeOffset nowUtc)
    {
        var buckets = new Dictionary<string, GovernorBucketState>(
            StringComparer.Ordinal);
        foreach (var region in config.Pools
            .Select(pool => pool.Region)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(region => region, StringComparer.Ordinal))
        {
            foreach (var kind in Enum.GetValues<GovernorCallKind>())
            {
                var call = new GovernorCall(
                    config.SubscriptionId,
                    region,
                    kind);
                buckets[call.Bucket.StableId] =
                    new GovernorBucketState(
                        call.Bucket,
                        1_000_000,
                        nowUtc);
            }
        }

        return new GovernorSnapshot(buckets.Values);
    }

    private static ArmHttpClient CreateClient(
        AzureRunLedger ledger,
        string subscriptionId,
        Action<ArmHttpRequestStarted>? requestStartedSink = null,
        Action<ArmHttpEvidence>? evidenceSink = null)
    {
        var environmentToken =
            Environment.GetEnvironmentVariable(
                RiseArmCredentialFactory
                    .AccessTokenEnvironmentVariable);
        var usesEnvironmentToken =
            !string.IsNullOrWhiteSpace(environmentToken);
        var credential = RiseArmCredentialFactory.Create(
            subscriptionId,
            environmentToken);
        return new ArmHttpClient(
            credential,
            evidenceSink: evidence =>
            {
                ledger.Record(evidence);
                evidenceSink?.Invoke(evidence);
            },
            requestStartedSink: requestStartedSink,
            allowedSubscriptionId: subscriptionId,
            refreshCredentialFactory: usesEnvironmentToken
                ? null
                : () => RiseArmCredentialFactory.Create(
                    subscriptionId,
                    null));
    }

    private static Task WarnAboutStaticEnvironmentTokenAsync(
        TextWriter output,
        RunLiveLog log)
    {
        if (string.IsNullOrWhiteSpace(
            Environment.GetEnvironmentVariable(
                RiseArmCredentialFactory
                    .AccessTokenEnvironmentVariable)))
        {
            return Task.CompletedTask;
        }

        const string warning =
            "WAARSCHUWING: RISE_ARM_ACCESS_TOKEN is statisch en kortlevend; deze bron kan niet worden vernieuwd. Verwijder de variabele om de tenant-specifieke Azure CLI-ketting te gebruiken.";
        log.Phase(warning);
        output.Flush();
        return Task.CompletedTask;
    }

    private sealed class TimeProviderClock :
        Rise.Core.Ports.IClock
    {
        private readonly TimeProvider timeProvider;
        private readonly object sync = new();
        private DateTimeOffset last;

        public TimeProviderClock(TimeProvider timeProvider)
        {
            this.timeProvider = timeProvider
                ?? throw new ArgumentNullException(
                    nameof(timeProvider));
            last = timeProvider.GetUtcNow();
        }

        public Task<DateTimeOffset> GetUtcNowAsync(
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (sync)
            {
                var now = timeProvider.GetUtcNow();
                if (now < last)
                {
                    throw new InvalidOperationException(
                        "The runner clock moved backwards.");
                }

                last = now;
                return Task.FromResult(now);
            }
        }
    }

    private sealed record RunEventSinks(
        JsonLinesEventSink File,
        CollectingEventSink Collecting);
}
