using System.Collections.Concurrent;
using Rise.Core.Cleanup;
using Rise.Core.Ports;

namespace Rise.EngineHost;

/// <summary>The adapters that a cleanup works with.</summary>
public sealed record CleanupPorts(
    IExamCleanupGateway Cleanup,
    IAvdCommandGateway AvdCommands,
    IAvdExamObjectsGateway ExamObjects,
    IExamEgressGateway? Egress = null);

/// <summary>What one cleanup found, removed and left. Holds no Azure IDs.</summary>
public sealed record EngineHostCleanupReport(
    string Outcome,
    int ExitCode,
    IReadOnlyDictionary<string, int> Removed,
    IReadOnlyDictionary<string, int> Left,
    IReadOnlyDictionary<string, int> Kept,
    string AvdObjects,
    string FirewallRules,
    IReadOnlyList<string> ComputerNames,
    IReadOnlyList<string> ComputerNamePrefixes,
    IReadOnlyDictionary<string, int> Problems);

/// <summary>
/// Removes what is left of one exam in Azure, whatever an earlier run remembered:
/// session hosts, VMs, network cards, OS disks, AVD objects and firewall rules.
/// Never a resource group.
/// </summary>
public static class EngineHostCleanup
{
    // What happened to the AVD objects and the firewall rules.
    private const string StatusKept = "kept";
    private const string StatusRemoved = "removed";
    private const string StatusNotRequested = "notRequested";
    private const string StatusNotConfigured = "notConfigured";

    public static async Task<EngineHostCleanupReport> RunAsync(
        EngineHostCleanupSetup setup,
        CleanupPorts ports,
        Func<TimeSpan, CancellationToken, Task> delay,
        Action<string> log,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(setup);
        ArgumentNullException.ThrowIfNull(ports);
        ArgumentNullException.ThrowIfNull(delay);
        ArgumentNullException.ThrowIfNull(log);
        var run = new Run(setup, ports, delay, log);
        try
        {
            return await run.ExecuteAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            return run.Report("Cancelled", EngineHostRun.Cancelled);
        }
    }

    private sealed class Run(
        EngineHostCleanupSetup setup,
        CleanupPorts ports,
        Func<TimeSpan, CancellationToken, Task> delay,
        Action<string> log)
    {
        private readonly ConcurrentQueue<(string Operation, string? Code, string? Message, TimeSpan? RetryAfter)> failures = new();
        private readonly Dictionary<string, string> seen = new(StringComparer.OrdinalIgnoreCase);
        private readonly SortedSet<string> computerNames = new(StringComparer.OrdinalIgnoreCase);
        private readonly SortedDictionary<string, int> kept = new(StringComparer.Ordinal);
        private Dictionary<string, string> left = new(StringComparer.OrdinalIgnoreCase);
        private string avdObjects = StatusKept;
        private string firewallRules = StatusKept;
        private bool listed;

        private EngineHostCleanupConfig Config => setup.Config.Cleanup;

        private string ExamId => setup.Config.ExamId;

        public async Task<EngineHostCleanupReport> ExecuteAsync(CancellationToken cancellationToken)
        {
            if (!setup.CheckOnly)
            {
                await RevokeTokenAsync(cancellationToken).ConfigureAwait(false);
            }

            ExamHoldings? holdings = null;
            var hostPoolFound = true;
            // The last pass only looks: its listing is the proof of what is left.
            for (var pass = 0; ; pass++)
            {
                var known = failures.Count;
                var listing = await ports.Cleanup.ListAsync(ExamId, cancellationToken).ConfigureAwait(false);
                if (listing is { Succeeded: true, Value: { } inventory })
                {
                    holdings = ExamHoldings.Select(ExamId, inventory);
                    hostPoolFound = inventory.HostPoolFound;
                    Remember(holdings);
                    log($"pass {pass + 1}: {Describe(holdings)}");
                    if (setup.CheckOnly || holdings.Count == 0 || pass == Config.Attempts
                        || await DeletePassAsync(holdings, inventory, cancellationToken).ConfigureAwait(false) == 0)
                    {
                        break;
                    }
                }
                else
                {
                    holdings = null;
                    Fail("list", listing.AzureErrorCode, listing.AzureErrorMessage, listing.RetryAfter);
                    if (setup.CheckOnly || pass == Config.Attempts)
                    {
                        break;
                    }
                }

                // Azure may need time before a second attempt, and may say how long.
                var wait = TimeSpan.FromSeconds(Config.RetryDelaySeconds);
                var asked = failures.Skip(known).Select(failure => failure.RetryAfter ?? TimeSpan.Zero)
                    .DefaultIfEmpty()
                    .Max();
                await delay(asked > wait ? asked : wait, cancellationToken).ConfigureAwait(false);
            }

            if (holdings is null)
            {
                return Report("Aborted", EngineHostRun.Unexpected);
            }

            Note(holdings, hostPoolFound);
            listed = true;
            if (setup.CheckOnly)
            {
                return holdings.Count == 0 && holdings.Untagged.Count == 0
                    ? Report("Clean", EngineHostRun.Ready)
                    : Report("Found", EngineHostRun.NotReady);
            }

            var clean = holdings.Count == 0 && holdings.Untagged.Count == 0;
            clean &= await RemoveAvdObjectsAsync(holdings, cancellationToken).ConfigureAwait(false);
            clean &= await RemoveFirewallRulesAsync(holdings, cancellationToken).ConfigureAwait(false);
            return clean
                ? Report("Clean", EngineHostRun.Ready)
                : Report("NotClean", EngineHostRun.NotReady);
        }

        public EngineHostCleanupReport Report(string outcome, int exitCode)
        {
            var removed = listed && !setup.CheckOnly
                ? seen.Where(item => !left.ContainsKey(item.Key)).Select(item => item.Value)
                : [];
            return new EngineHostCleanupReport(
                outcome,
                exitCode,
                Count(removed),
                Count(left.Values),
                new SortedDictionary<string, int>(kept, StringComparer.Ordinal),
                avdObjects,
                firewallRules,
                [.. computerNames],
                ExamHoldings.ComputerNamePrefixes(ExamId),
                Count(failures.Select(failure =>
                    EngineHostRun.Redact($"{failure.Operation}: {failure.Code} {failure.Message}".Trim()))));
        }

        private async Task RevokeTokenAsync(CancellationToken cancellationToken)
        {
            var revoked = await ports.AvdCommands
                .RevokeRegistrationTokenAsync(ExamId, cancellationToken)
                .ConfigureAwait(false);
            // Without a host pool there is no token.
            if (!revoked.Succeeded && revoked.HttpStatus != 404)
            {
                Fail("revokeToken", revoked.AzureErrorCode, revoked.AzureErrorMessage, revoked.RetryAfter);
            }
        }

        /// <summary>Returns how many removals it started.</summary>
        private async Task<int> DeletePassAsync(
            ExamHoldings holdings,
            ExamInventory inventory,
            CancellationToken cancellationToken)
        {
            var force = Config.RemoveHostsWithSessions;
            var protectedNames = holdings.Untagged
                .Select(resource => resource.ComputerName)
                .OfType<string>()
                .ToHashSet(StringComparer.OrdinalIgnoreCase);
            var protectedMachines = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var hosts = new List<ListedSessionHost>();
            foreach (var host in holdings.SessionHosts)
            {
                if (!force && host.Sessions > 0 || protectedNames.Contains(host.ComputerName))
                {
                    Protect(host, protectedNames, protectedMachines);
                }
                else
                {
                    hosts.Add(host);
                }
            }

            // A host that cannot be removed keeps its VM for a later pass.
            var failedHosts = await ParallelAsync(
                    hosts,
                    async (host, token) =>
                    {
                        var result = await ports.AvdCommands
                            .RemoveSessionHostAsync(new AvdSessionHostRemovalRequest(ExamId, host.Id, force), token)
                            .ConfigureAwait(false);
                        if (!result.Succeeded)
                        {
                            Fail("removeSessionHost", result.AzureErrorCode, result.AzureErrorMessage, result.RetryAfter);
                        }

                        return result.Succeeded;
                    },
                    cancellationToken)
                .ConfigureAwait(false);
            foreach (var host in failedHosts)
            {
                Protect(host, protectedNames, protectedMachines);
            }

            // Without the host pool nobody can see the sessions, so VMs stay unless forced.
            var machines = holdings.VirtualMachines
                .Where(machine => (inventory.HostPoolFound || force)
                    && !protectedMachines.Contains(machine.Id)
                    && !(machine.ComputerName is { } name && protectedNames.Contains(name)))
                .ToArray();
            await DeleteAsync(machines, cancellationToken).ConfigureAwait(false);

            // Deleting a VM removes its network card and disk; these are left over ones.
            var listedMachines = inventory.Resources
                .Where(resource => resource.Kind == ExamResourceKind.VirtualMachine)
                .Select(resource => resource.Id)
                .ToHashSet(StringComparer.OrdinalIgnoreCase);
            var leftOvers = holdings.NetworkInterfaces
                .Concat(holdings.OsDisks)
                .Where(resource => resource.AttachedToId is not { } owner || !listedMachines.Contains(owner))
                .ToArray();
            await DeleteAsync(leftOvers, cancellationToken).ConfigureAwait(false);
            return hosts.Count + machines.Length + leftOvers.Length;
        }

        private Task<IReadOnlyList<ListedExamResource>> DeleteAsync(
            IReadOnlyList<ListedExamResource> resources,
            CancellationToken cancellationToken) =>
            ParallelAsync(
                resources,
                async (resource, token) =>
                {
                    var result = await ports.Cleanup.DeleteAsync(resource, token).ConfigureAwait(false);
                    if (!result.Succeeded)
                    {
                        Fail($"delete {Kind(resource.Kind)}", result.AzureErrorCode, result.AzureErrorMessage, result.RetryAfter);
                    }

                    return result.Succeeded;
                },
                cancellationToken);

        /// <summary>Returns the items that failed.</summary>
        private async Task<IReadOnlyList<T>> ParallelAsync<T>(
            IReadOnlyList<T> items,
            Func<T, CancellationToken, Task<bool>> action,
            CancellationToken cancellationToken)
        {
            var failed = new ConcurrentBag<T>();
            await Parallel.ForEachAsync(
                    items,
                    new ParallelOptions
                    {
                        MaxDegreeOfParallelism = Config.Parallelism,
                        CancellationToken = cancellationToken,
                    },
                    async (item, token) =>
                    {
                        if (!await action(item, token).ConfigureAwait(false))
                        {
                            failed.Add(item);
                        }
                    })
                .ConfigureAwait(false);
            return [.. failed];
        }

        private async Task<bool> RemoveAvdObjectsAsync(ExamHoldings holdings, CancellationToken cancellationToken)
        {
            if (!Config.RemoveAvdObjects)
            {
                avdObjects = StatusNotRequested;
                return true;
            }

            if (holdings.SessionHosts.Count > 0 || holdings.VirtualMachines.Count > 0)
            {
                return false;
            }

            var result = await ports.ExamObjects
                .DeleteAsync(new AvdExamObjectsRemovalRequest(ExamId), cancellationToken)
                .ConfigureAwait(false);
            if (!result.Succeeded)
            {
                Fail("removeAvdObjects", result.AzureErrorCode, result.AzureErrorMessage, result.RetryAfter);
                return false;
            }

            avdObjects = StatusRemoved;
            return true;
        }

        private async Task<bool> RemoveFirewallRulesAsync(ExamHoldings holdings, CancellationToken cancellationToken)
        {
            if (ports.Egress is null)
            {
                firewallRules = StatusNotConfigured;
                return true;
            }

            if (!Config.RemoveFirewallRules)
            {
                firewallRules = StatusNotRequested;
                return true;
            }

            // The rules also close the subnet, so they stay while any VM of the exam may still run.
            if (holdings.VirtualMachines.Count > 0
                || holdings.Untagged.Any(resource => resource.Kind == ExamResourceKind.VirtualMachine))
            {
                return false;
            }

            var result = await ports.Egress.RemoveAsync(ExamId, cancellationToken).ConfigureAwait(false);
            if (!result.Succeeded)
            {
                Fail("removeFirewallRules", result.AzureErrorCode, result.AzureErrorMessage, result.RetryAfter);
                return false;
            }

            firewallRules = StatusRemoved;
            return true;
        }

        private void Remember(ExamHoldings holdings)
        {
            left = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var resource in holdings.VirtualMachines
                .Concat(holdings.NetworkInterfaces)
                .Concat(holdings.OsDisks))
            {
                left[resource.Id] = Kind(resource.Kind);
                if (resource.ComputerName is { } name)
                {
                    computerNames.Add(name);
                }
            }

            foreach (var host in holdings.SessionHosts)
            {
                left[host.Id] = "sessionHost";
                computerNames.Add(host.ComputerName);
            }

            foreach (var (id, kind) in left)
            {
                seen[id] = kind;
            }
        }

        private void Note(ExamHoldings holdings, bool hostPoolFound)
        {
            kept.Clear();
            var force = Config.RemoveHostsWithSessions;
            var busy = holdings.SessionHosts.Count(host => !force && host.Sessions > 0);
            if (busy > 0)
            {
                kept["session host with user sessions (use --force to remove)"] = busy;
            }

            if (holdings.Untagged.Count > 0)
            {
                kept["named like this exam but without its tags; not touched"] = holdings.Untagged.Count;
            }

            if (!hostPoolFound && !force && holdings.VirtualMachines.Count > 0)
            {
                kept["host pool not found: sessions cannot be seen (use --force to remove)"] =
                    holdings.VirtualMachines.Count;
            }
        }

        private void Fail(string operation, string? code, string? message, TimeSpan? retryAfter) =>
            failures.Enqueue((operation, code, message, retryAfter));

        private static void Protect(ListedSessionHost host, HashSet<string> names, HashSet<string> machines)
        {
            names.Add(host.ComputerName);
            if (host.VirtualMachineId is { } machine)
            {
                machines.Add(machine);
            }
        }

        private static string Kind(ExamResourceKind kind) => kind switch
        {
            ExamResourceKind.VirtualMachine => "virtualMachine",
            ExamResourceKind.NetworkInterface => "networkInterface",
            ExamResourceKind.OsDisk => "osDisk",
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };

        private static string Describe(ExamHoldings holdings) =>
            $"{holdings.SessionHosts.Count} session hosts, {holdings.VirtualMachines.Count} VMs, "
            + $"{holdings.NetworkInterfaces.Count} network cards, {holdings.OsDisks.Count} OS disks"
            + (holdings.Untagged.Count > 0 ? $", {holdings.Untagged.Count} untagged" : string.Empty);

        private static SortedDictionary<string, int> Count(IEnumerable<string> values)
        {
            var result = new SortedDictionary<string, int>(StringComparer.Ordinal);
            foreach (var value in values)
            {
                result[value] = result.GetValueOrDefault(value) + 1;
            }

            return result;
        }
    }
}
