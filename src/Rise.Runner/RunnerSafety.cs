using System.Globalization;
using System.Text.Json;
using Rise.Azure;
using Rise.Core;

namespace Rise.Runner;

public sealed class RunnerSafetyException : Exception
{
    public RunnerSafetyException(
        string rule,
        string message) :
        base(message)
    {
        Rule = rule
            ?? throw new ArgumentNullException(nameof(rule));
    }

    public string Rule { get; }
}

public static class RunnerSafetyPolicy
{
    public const int MaximumVmsPerRun = 20;
    public const decimal MaximumEstimatedCostUsd = 5m;
    public const int MaximumFaultQuotaVCpus = 200;
    public const string ResourceGroupPrefix = "rg-riseproof-";
    public const int CleanupTimeoutMinutes = 20;
    public const int CleanupBudgetMinutes = 30;

    public static IReadOnlySet<string> AllowedVmSizes { get; } =
        new HashSet<string>(
            [
                "Standard_B1s",
                "Standard_B1ls",
                "Standard_B2s",
                "Standard_B2ts_v2",
                "Standard_B2ats_v2",
            ],
            StringComparer.OrdinalIgnoreCase);

    public static IReadOnlySet<string> LoadAllowedSubscriptions(
        string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        if (!File.Exists(path))
        {
            throw new RunnerSafetyException(
                "AllowedSubscriptionList",
                "Het configuratiebestand allowed-subscriptions.json ontbreekt.");
        }

        using var document = JsonDocument.Parse(
            File.ReadAllText(path));
        if (!document.RootElement.TryGetProperty(
            "subscriptionIds",
            out var values)
            || values.ValueKind != JsonValueKind.Array)
        {
            throw new RunnerSafetyException(
                "AllowedSubscriptionList",
                "allowed-subscriptions.json bevat geen subscriptionIds-array.");
        }

        var list = values
            .EnumerateArray()
            .Select(value => value.GetString())
            .Where(value => !string.IsNullOrWhiteSpace(value))
            .Select(NormalizeSubscriptionId)
            .ToHashSet(StringComparer.Ordinal);
        if (list.Count == 0)
        {
            throw new RunnerSafetyException(
                "AllowedSubscriptionList",
                "De vaste subscription-lijst is leeg.");
        }

        return list;
    }

    public static void Validate(
        RunConfiguration config,
        IReadOnlySet<string> allowedSubscriptions,
        RunnerFault? fault = null)
    {
        ArgumentNullException.ThrowIfNull(config);
        ArgumentNullException.ThrowIfNull(allowedSubscriptions);
        if (config.SeatCount is < 1 or > MaximumVmsPerRun)
        {
            throw new RunnerSafetyException(
                "MaximumVmsPerRun",
                $"seatCount moet tussen 1 en {MaximumVmsPerRun} liggen.");
        }

        var subscription = NormalizeSubscriptionId(
            config.SubscriptionId);
        if (!allowedSubscriptions.Contains(subscription))
        {
            throw new RunnerSafetyException(
                "AllowedSubscription",
                "subscriptionId staat niet in allowed-subscriptions.json.");
        }

        ArgumentText(
            config.ExamName,
            "ExamName",
            "examName is verplicht.");
        if (config.ExamName.Length > 32
            || config.ExamName.Any(character =>
                !char.IsAsciiLetterOrDigit(character)
                && character != '-'
                && character != '_'))
        {
            throw new RunnerSafetyException(
                "ExamName",
                "examName mag maximaal 32 ASCII letters, cijfers, '-' of '_' bevatten.");
        }

        NormalizeOwner(config.Owner);

        if (config.MaxMinutes is < 1 or > 60)
        {
            throw new RunnerSafetyException(
                "MaxMinutes",
                "maxMinutes moet tussen 1 en 60 liggen.");
        }

        if (config.TickIntervalSeconds is < 1 or > 60)
        {
            throw new RunnerSafetyException(
                "TickInterval",
                "tickIntervalSeconds moet tussen 1 en 60 liggen.");
        }

        if (!DateTimeOffset.TryParseExact(
            config.DeleteAfter,
            "yyyy-MM-dd",
            CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal,
            out var deleteDate)
            || deleteDate.Offset != TimeSpan.Zero)
        {
            throw new RunnerSafetyException(
                "DeleteAfterTag",
                "deleteAfter moet de vorm yyyy-MM-dd hebben.");
        }

        if (!ResourceGroupPrefix.Equals(
            config.ResourceGroupPrefix,
            StringComparison.Ordinal))
        {
            throw new RunnerSafetyException(
                "ResourceGroupPrefix",
                $"resourceGroupPrefix moet exact '{ResourceGroupPrefix}' zijn.");
        }

        if (config.Pools is null || config.Pools.Count == 0)
        {
            throw new RunnerSafetyException(
                "Pools",
                "Er moet minstens één pool bestaan.");
        }

        if (config.Pools.Count > 10)
        {
            throw new RunnerSafetyException(
                "Pools",
                "Maximaal tien pooldefinities zijn toegestaan.");
        }

        var regions = new HashSet<string>(
            StringComparer.Ordinal);
        var poolDefinitions = new HashSet<string>(
            StringComparer.Ordinal);
        foreach (var pool in config.Pools)
        {
            ArgumentNullException.ThrowIfNull(pool);
            ArgumentText(
                pool.Region,
                "PoolRegion",
                "Elke pool moet een regio bevatten.");
            var region = pool.Region.Trim().ToLowerInvariant();
            if (region.Any(character =>
                character is not (>= 'a' and <= 'z'
                    or >= '0' and <= '9'
                    or '-')))
            {
                throw new RunnerSafetyException(
                    "PoolRegion",
                    "Regio's moeten genormaliseerde Azure-locaties zijn.");
            }

            regions.Add(region);
            var poolDefinition =
                $"{region}|{pool.VmSize}";
            if (!poolDefinitions.Add(poolDefinition))
            {
                throw new RunnerSafetyException(
                    "Pools",
                    $"Pooldefinitie '{poolDefinition}' komt meer dan één keer voor.");
            }

            if (!AllowedVmSizes.Contains(pool.VmSize))
            {
                throw new RunnerSafetyException(
                    "AllowedVmSize",
                    $"VM-maat '{pool.VmSize}' staat niet in de vaste lijst.");
            }

            if (pool.Zones is null || pool.Zones.Count == 0
                || pool.Zones.Any(string.IsNullOrWhiteSpace)
                || pool.Zones.Count != pool.Zones
                    .Distinct(StringComparer.Ordinal)
                    .Count()
                || pool.Zones.Any(zone =>
                    !zone.All(char.IsAsciiDigit)))
            {
                throw new RunnerSafetyException(
                    "PoolZones",
                    "Elke pool moet unieke, niet-lege numerieke zones bevatten.");
            }

            if (pool.PricePerHourUsd is <= 0 or > 10)
            {
                throw new RunnerSafetyException(
                    "PoolPrice",
                    "De prijs per uur moet groter zijn dan 0 en maximaal 10 USD.");
            }
        }

        var maximumCost = MaximumVmsPerRun
            * config.Pools.Max(pool => pool.PricePerHourUsd)
            * config.MaxMinutes
            / 60m;
        if (maximumCost > MaximumEstimatedCostUsd)
        {
            throw new RunnerSafetyException(
                "MaximumEstimatedCost",
                $"De conservatieve kostenraming is {maximumCost:0.0000} USD en overschrijdt 5 USD.");
        }

        if (fault is not null)
        {
            if (!regions.Contains(fault.Region))
            {
                throw new RunnerSafetyException(
                    "FaultRegion",
                    $"Foutinjectieregio '{fault.Region}' komt niet in pools voor.");
            }

            if (fault.Kind == RunnerFaultKind.OverstateQuota
                && (fault.Value is not int overstatement
                    || overstatement < 1
                    || overstatement > MaximumFaultQuotaVCpus))
            {
                throw new RunnerSafetyException(
                    "OverstateQuotaLimit",
                    "De quota-foutinjectie moet tussen 1 en 200 vCPU's liggen.");
            }
        }
    }

    public static IReadOnlyDictionary<string, string> RequiredTags(
        RunConfiguration config)
    {
        ArgumentNullException.ThrowIfNull(config);
        return new Dictionary<string, string>(
            StringComparer.Ordinal)
        {
            ["purpose"] = "rise-proof",
            ["rise-proof"] = config.ExamName.Trim(),
            ["owner"] = NormalizeOwner(config.Owner),
            ["delete-after"] = config.DeleteAfter.Trim(),
        };
    }

    public static string NormalizeOwner(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)
            || value.Length is < 1 or > 32
            || value.Any(character =>
                !char.IsAsciiLetterOrDigit(character)
                && character != '-'
                && character != '_'))
        {
            throw new RunnerSafetyException(
                "Owner",
                "owner moet 1 tot 32 ASCII letters, cijfers, '-' of '_' bevatten.");
        }

        return value;
    }

    public static string NormalizeSubscriptionId(string? value)
    {
        if (!Guid.TryParseExact(
            value?.Trim(),
            "D",
            out var id))
        {
            throw new RunnerSafetyException(
                "SubscriptionId",
                "subscriptionId moet een GUID zijn.");
        }

        return id.ToString("D").ToLowerInvariant();
    }

    private static void ArgumentText(
        string? value,
        string rule,
        string message)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            throw new RunnerSafetyException(rule, message);
        }
    }
}

public enum RunnerFaultKind
{
    PolicyDeny,
    OverstateQuota,
}

public sealed record RunnerFault(
    RunnerFaultKind Kind,
    string Region,
    int? Value = null);

public static class RunnerFaultParser
{
    public static RunnerFault? Parse(string? argument)
    {
        if (string.IsNullOrWhiteSpace(argument))
        {
            return null;
        }

        var raw = argument.Trim();
        const string policyPrefix = "policy-deny:";
        if (raw.StartsWith(
            policyPrefix,
            StringComparison.Ordinal))
        {
            return new RunnerFault(
                RunnerFaultKind.PolicyDeny,
                NormalizeRegion(raw[policyPrefix.Length..]));
        }

        const string quotaPrefix = "overstate-quota:";
        if (!raw.StartsWith(
            quotaPrefix,
            StringComparison.Ordinal))
        {
            throw new RunnerSafetyException(
                "FaultSyntax",
                "Onbekende --fault. Gebruik policy-deny:<regio> of overstate-quota:<regio>=<vCPU's>.");
        }

        var parts = raw[quotaPrefix.Length..].Split(
            '=',
            StringSplitOptions.TrimEntries);
        if (parts.Length != 2
            || !int.TryParse(
                parts[1],
                NumberStyles.Integer,
                CultureInfo.InvariantCulture,
                out var value))
        {
            throw new RunnerSafetyException(
                "FaultSyntax",
                "overstate-quota heeft de vorm <regio>=<geheel getal>.");
        }

        return new RunnerFault(
            RunnerFaultKind.OverstateQuota,
            NormalizeRegion(parts[0]),
            value);
    }

    private static string NormalizeRegion(string region)
    {
        if (string.IsNullOrWhiteSpace(region))
        {
            throw new RunnerSafetyException(
                "FaultRegion",
                "De foutinjectieregio is leeg.");
        }

        return region.Trim().ToLowerInvariant();
    }
}
