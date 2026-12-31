using System.Globalization;
using System.Text.RegularExpressions;
using Rise.Core;

namespace Rise.Plan;

public static partial class TextPlanFormatter
{
    private static readonly NumberFormatInfo DutchNumbers =
        CreateDutchNumberFormat();

    public static string Format(ExaminationPlan plan, bool explain)
    {
        ArgumentNullException.ThrowIfNull(plan);
        var writer = new StringWriter(CultureInfo.InvariantCulture)
        {
            NewLine = "\n",
        };
        writer.WriteLine($"RISE-plan: {plan.ExamId}");
        writer.WriteLine(
            $"Examen: {Integer(plan.Specification.RequiredPlaces)} plekken, "
            + $"{Integer(plan.RequiredVms)} benodigde VM's; deadline "
            + $"{FormatUtc(plan.Specification.DeadlineUtc)}.");
        writer.WriteLine(DutchOutcome(plan));

        writer.WriteLine();
        writer.WriteLine("Pools");
        if (plan.Pools.Count == 0)
        {
            writer.WriteLine("- Geen pool kon aan het plan worden toegewezen.");
        }

        foreach (var pool in plan.Pools)
        {
            writer.WriteLine(
                $"- {pool.Pool.Key.StableId}: {Integer(pool.PlannedPlaces)} "
                + $"plekken, {Integer(pool.RequiredVms)} benodigde VM's + "
                + $"{Integer(pool.ExtraVms)} buffer; "
                + $"{Integer(pool.AttemptVms)} pogingen; "
                + $"{Integer(pool.HostPools.Count)} host pool(s).");
            foreach (var seatGroup in pool.SeatGroups)
            {
                writer.WriteLine(
                    $"  - Plekgroep {seatGroup.SeatGroupId}: "
                    + $"{Integer(seatGroup.PlannedPlaces)} plekken, "
                    + $"{Integer(seatGroup.HostCount)} hosts.");
            }
        }

        if (plan.UnassignedPlaces > 0)
        {
            writer.WriteLine(
                $"{Integer(plan.UnassignedPlaces)} plekken konden niet "
                + "binnen quota en maxPoolShare worden toegewezen.");
        }

        writer.WriteLine();
        writer.WriteLine("Buffer");
        writer.WriteLine(
            $"- {Integer(plan.Buffer.ExtraVms)} extra VM's; berekend "
            + $"{NullableInteger(plan.Buffer.CalculatedExtraVms)}, policy "
            + $"{NullableInteger(plan.Buffer.PolicyExtraVms)}; kans op "
            + $"voldoende VM's: {Percent(plan.Buffer.SuccessProbability)}; "
            + $"doelkans: {Percent(plan.Buffer.TargetProbability)}; afstand: "
            + $"{Percent(plan.Buffer.DistanceToTarget)}.");
        if (plan.HasBelowTargetWarning)
        {
            writer.WriteLine(
                "- Onder de doelkans; vrijgegeven met een waarschuwing "
                + "volgens PI-51 (warn).");
        }
        else if (!plan.Buffer.MeetsTarget)
        {
            writer.WriteLine(
                "- Onder de doelkans; het plan is niet vrijgegeven.");
        }

        if (!plan.Buffer.MeetsTarget)
        {
            writer.WriteLine(
                $"- Oorzaak: {plan.Buffer.CauseCode}. "
                + DutchBufferCause(plan.Buffer));
        }

        writer.WriteLine();
        writer.WriteLine("Tempo en start");
        writer.WriteLine(
            $"- Spreiding S: {Decimal(plan.Spread.SpreadSeconds / 60, 1)} "
            + $"minuten ({Decimal(plan.Spread.SpreadSeconds, 1)} seconden); "
            + $"bindend: {plan.Spread.BindingLimit}.");
        if (plan.Start.StartUtc is { } start)
        {
            writer.WriteLine(
                $"- Startmoment S0: {FormatUtc(start)}; voorbuffer "
                + $"{Decimal(plan.Start.PreBufferSeconds / 60.0, 1)} minuten, "
                + $"L99 {Decimal(plan.Start.L99Seconds / 60.0, 1)} minuten, "
                + $"headroom {Decimal(plan.Start.HeadroomSeconds / 60.0, 1)} "
                + $"minuten; model {plan.Start.ModelLabel}.");
            if (plan.Start.RiskCode is not null)
            {
                writer.WriteLine(
                    "- Tijdsrisico: S0 ligt vóór het plantijdstip of de "
                    + "beschikbare tijd is korter dan L99 + S.");
            }
        }
        else
        {
            writer.WriteLine(
                plan.Start.IndeterminateReasonCode == "MissingL99"
                    ? "- Startmoment S0: niet te bepalen, omdat l99Seconds "
                        + "ontbreekt. Er is bewust geen geschat tijdstip ingevuld."
                    : "- Startmoment S0: niet te bepalen "
                        + $"({plan.Start.IndeterminateReasonCode}); het "
                        + "tijdsberekeningsresultaat valt buiten de toegestane grenzen.");
        }

        writer.WriteLine();
        writer.WriteLine("Batches");
        foreach (var batch in plan.Batches)
        {
            var release = batch.ReleaseAtUtc is { } at
                ? FormatUtc(at)
                : $"+{Decimal(batch.ReleaseOffsetSeconds, 1)} seconden vanaf S0";
            writer.WriteLine(
                $"- {Integer(batch.Sequence)}: batch {Integer(batch.Tranche)}, "
                + $"pool {batch.Pool.StableId}, "
                + $"{Integer(batch.AttemptVms)} VM-pogingen en "
                + $"{Integer(batch.PlannedPlaces)} plekken; vrijgave {release}.");
        }

        writer.WriteLine();
        writer.WriteLine("Kostenraming");
        if (plan.Cost.IsComplete)
        {
            writer.WriteLine(
                $"- Totaal: USD {Decimal(plan.Cost.TotalUsd, 6)}; VM-kosten: "
                + $"USD {Decimal(plan.Cost.BaseVmCostUsd, 6)} basis + USD "
                + $"{Decimal(plan.Cost.BufferVmCostUsd, 6)} buffer.");
            writer.WriteLine(
                $"- VM-uren: {Decimal(plan.Cost.VmHoursBeforeDeadline, 6)} "
                + $"vooraf, {Decimal(plan.Cost.VmHoursDuringExam, 6)} tijdens, "
                + $"{Decimal(plan.Cost.VmHoursAfterDeadline, 6)} achteraf.");
            writer.WriteLine(
                $"- Overige: USD {Decimal(plan.Cost.ImageReplicaStorageUsd, 6)} "
                + $"replica-opslag, USD {Decimal(plan.Cost.ProbeCostUsd, 6)} "
                + $"probes, USD {Decimal(plan.Cost.EngineCostUsd, 6)} engine.");
        }
        else
        {
            writer.WriteLine(
                "- Het totaal is niet te bepalen zonder l99Seconds; het plan "
                + "bevat de bekende variabele kosten, maar vult geen VM-uren in.");
        }

        writer.WriteLine();
        writer.WriteLine("Dekking per faaldomein");
        foreach (var coverage in plan.FailureDomains)
        {
            writer.WriteLine(
                $"- {DutchDomain(coverage.Domain)}: toegewezen "
                + $"{Decimal(coverage.CoveragePercent, 1)} % buiten "
                + $"{coverage.LargestDomain} "
                + $"({(coverage.MeetsTarget ? "doel gehaald" : "niet volledig gedekt")}); "
                + "K1-recht "
                + $"{Decimal(coverage.EntitlementCoveragePercent, 1)} % buiten "
                + $"{coverage.LargestEntitlementDomain} "
                + $"({(coverage.EntitlementMeetsTarget ? "doel gehaald" : "niet volledig gedekt")}).");
        }

        if (plan.LimitViolations.Count > 0)
        {
            writer.WriteLine();
            writer.WriteLine("Overschreden VM-plafonds");
            foreach (var violation in plan.LimitViolations)
            {
                writer.WriteLine(
                    $"- {violation.Code}: {Integer(violation.Actual)} in "
                    + $"{violation.Scope}, maximum "
                    + $"{Integer(violation.Maximum)}.");
            }
        }

        writer.WriteLine();
        writer.WriteLine("Niet gedekt door de buffer");
        foreach (var risk in plan.Uncovered)
        {
            writer.WriteLine($"- {risk.Code}: {DutchRisk(risk)}");
        }

        if (explain)
        {
            writer.WriteLine();
            writer.WriteLine("Uitleg van keuzes");
            foreach (var decision in plan.Decisions)
            {
                writer.WriteLine(
                    $"- {DutchDecision(decision)} "
                    + $"[{DutchRule(decision.RuleOrParameter)}].");
            }

            writer.WriteLine();
            writer.WriteLine("Poolbeoordeling");
            foreach (var disposition in plan.PoolDispositions)
            {
                var result = disposition.Eligible
                    ? "toegelaten"
                    : "overgeslagen ("
                        + string.Join(
                            ", ",
                            disposition.ReasonCodes.Select(DutchReason))
                        + ")";
                writer.WriteLine(
                    $"- {disposition.Pool.Key.StableId}: {result}; "
                    + "verwachte totale kosten per plek: USD "
                    + $"{Decimal(disposition.ExpectedCostPerPlaceUsd, 6)}.");
            }
        }

        return writer.ToString();
    }

    private static string DutchOutcome(ExaminationPlan plan)
    {
        if (plan.IsFeasible)
        {
            return "Uitkomst: het plan haalt de doelkans en is vrijgegeven.";
        }

        if (plan.HasBelowTargetWarning)
        {
            return "Uitkomst: de doelkans is niet gehaald; het plan is "
                + "vrijgegeven met een waarschuwing (PI-51: warn).";
        }

        if (!plan.Buffer.MeetsTarget
            && plan.Parameters.BelowTargetAction
                == BelowTargetAction.Block)
        {
            return "Uitkomst: de doelkans is niet gehaald; het plan is "
                + "niet vrijgegeven (PI-51: block).";
        }

        return $"Uitkomst: het plan is niet vrijgegeven ({DutchPlanFailure(plan)}).";
    }

    private static string DutchPlanFailure(ExaminationPlan plan)
    {
        if (plan.Parameters.PlanningTimeUtc is null)
        {
            return "planningTimeUtc ontbreekt; de geldigheid van K1 is niet te controleren";
        }

        if (!plan.Start.IsDetermined)
        {
            return "startmoment niet te bepalen";
        }

        if (plan.Start.IsLate)
        {
            return "startmoment al verstreken";
        }

        if (plan.LimitViolations.Count > 0)
        {
            return "VM-plafond overschreden";
        }

        return plan.UnassignedPlaces > 0
            ? "onvoldoende plaatsbare capaciteit"
            : DutchStatus(plan.Buffer.Status);
    }

    private static string FormatUtc(DateTimeOffset value)
    {
        return value.ToUniversalTime().ToString(
            "yyyy-MM-dd'T'HH:mm:ss.fff'Z'",
            CultureInfo.InvariantCulture);
    }

    private static string Integer(long value) =>
        value.ToString("N0", DutchNumbers);

    private static string Integer(int value) =>
        Integer((long)value);

    private static string NullableInteger(long? value) =>
        value is long actual ? Integer(actual) : "onbekend";

    private static string Decimal(decimal? value, int decimals) =>
        value is decimal actual
            ? actual.ToString($"N{decimals}", DutchNumbers)
            : "onbekend";

    private static string Decimal(double? value, int decimals) =>
        value is double actual
            ? actual.ToString($"N{decimals}", DutchNumbers)
            : "onbekend";

    private static string Percent(double value) =>
        value.ToString("P4", DutchNumbers);

    private static NumberFormatInfo CreateDutchNumberFormat()
    {
        var format = (NumberFormatInfo)CultureInfo
            .GetCultureInfo("nl-NL")
            .NumberFormat
            .Clone();
        format.NumberDecimalSeparator = ",";
        format.NumberGroupSeparator = ".";
        format.PercentDecimalSeparator = ",";
        format.PercentGroupSeparator = ".";
        format.PercentPositivePattern = 0;
        format.PercentNegativePattern = 0;
        return format;
    }

    private static string DutchStatus(BufferPlanStatus status)
    {
        return status switch
        {
            BufferPlanStatus.TargetMet => "doelkans gehaald",
            BufferPlanStatus.BelowTarget => "onder de doelkans",
            BufferPlanStatus.InsufficientBaseCapacity =>
                "onvoldoende basiscapaciteit",
            _ => status.ToString(),
        };
    }

    private static string DutchDomain(FailureDomain domain)
    {
        return domain switch
        {
            FailureDomain.Zone => "zone",
            FailureDomain.Region => "regio",
            FailureDomain.Subscription => "subscription",
            FailureDomain.VmFamily => "VM-familie",
            _ => domain.ToString(),
        };
    }

    private static string DutchBufferCause(BufferPlan buffer)
    {
        return buffer.CauseCode switch
        {
            "InsufficientBaseCapacity" =>
                $"{Integer(buffer.RequiredVms)} VM's konden worden toegewezen, "
                + "maar er ontbreken nog plekken binnen quota en maxPoolShare.",
            "InsufficientExtraVmCapacity" =>
                "Alle beschikbare extra VM's zijn benut, maar geen "
                + "samenstelling haalt de doelkans.",
            "QuotaExhausted" =>
                "Het quotaplafond voor extra VM's is bereikt.",
            "VmLimitExhausted" =>
                "Een hard VM-plafond beperkt het aantal extra VM's.",
            "BufferCapBinds" =>
                "De ingestelde vaste bovengrens bindt; er is quota beschikbaar, "
                + "maar de buffer policy laat geen verdere toename toe.",
            "TargetProbabilityUnachievable" =>
                "De gekozen policy-samenstelling kan de doelkans met het "
                + "huidige kansmodel niet halen.",
            _ => buffer.Cause ?? "geen oorzaak beschikbaar",
        };
    }

    private static string DutchRisk(UncoveredRisk risk)
    {
        return risk.Code switch
        {
            "SharedRegionControlPlane" =>
                "Een storing van hetzelfde regionale control plane kan alle gekozen pools raken.",
            "SharedSubscriptionThrottle" =>
                "Een subscription-throttle of een gedeelde quotabeperking kan alle gekozen pools raken.",
            "SharedExamImage" =>
                "Alle gekozen pools gebruiken hetzelfde examenimage en dezelfde configuratie.",
            "SharedIdentityTenant" =>
                "Entra-identiteit en tenantafhankelijkheden worden door het plan gedeeld.",
            "SharedLicenseDependency" =>
                "Gedeelde licentie- of activatieproblemen kunnen alle VM's raken.",
            "SharedNetworkDependency" =>
                "Gedeelde DNS-, proxy-, route- of uitgaande-netwerkafhankelijkheden worden niet door de buffer gedekt.",
            "EngineFailureBeyondHeadroom" =>
                "Uitval van de engine die langer duurt dan de ingestelde failover headroom is niet gedekt.",
            "AllocationConstraint" =>
                "Quota en maxPoolShare laten geen volledige toewijzing in gehele VM's en pools toe.",
            "InsufficientLeadTime" =>
                "De beschikbare tijd tot D is te kort voor L99 + S, of S0 ligt al voor het plantijdstip.",
            "LeadTimeOverflow" =>
                "De optelling van voorbuffer, L99, S en headroom overschrijdt het toegestane getalbereik.",
            "LeadTimeOutsideRange" =>
                "S0 valt buiten het toegestane tijdsbereik.",
            "BufferNotCalculatedPerSeatGroup" =>
                "De marge is één gezamenlijke reserve en is niet per plekgroep berekend.",
            "BelowTargetReleasedWithWarning" =>
                "Het plan is onder de doelkans vrijgegeven met een waarschuwing.",
            "BelowTargetBlocked" =>
                "Het plan is wegens de doelkans niet vrijgegeven.",
            "BelowTargetNotReleased" =>
                "Het plan is niet vrijgegeven omdat een harde beperking "
                + "geldt; PI-51 zorgt daarnaast niet voor vrijgave onder de doelkans.",
            "K1FreshnessTimeMissing" =>
                "planningTimeUtc ontbreekt; de geldigheid van het K1-antwoord "
                + "is daarom niet te controleren en het plan wordt niet vrijgegeven.",
            "UnmatchedCohortStatistics" =>
                risk.Explanation,
            _ when risk.Code.StartsWith(
                "Insufficient",
                StringComparison.Ordinal) =>
                $"De capaciteit buiten het grootste "
                + $"{DutchFailureDomain(risk.CommonFailureDomain)}-domein is "
                + "kleiner dan diens aandeel.",
            _ => risk.Explanation,
        };
    }

    private static string DutchDecision(PlanDecision decision)
    {
        string subject;
        if (decision.Subject.StartsWith(
            "pool-filter:",
            StringComparison.Ordinal))
        {
            subject = $"poolfilter {decision.Subject["pool-filter:".Length..]}";
        }
        else if (decision.Subject.StartsWith(
            "pool:",
            StringComparison.Ordinal))
        {
            subject = decision.Subject["pool:".Length..];
        }
        else
        {
            subject = decision.Subject;
        }

        var choice = DutchNumbersInText(decision.Choice)
            .Replace(
                "eligible pools sorted by expected total cost per place",
                "toegelaten pools gesorteerd op verwachte totale kosten per plek",
                StringComparison.Ordinal)
            .Replace(
                "target probability, then preferred pool list by order and amount before cost: ",
                "eerst doelkans, daarna voorkeurslijst in volgorde en hoeveelheid vóór de kosten: ",
                StringComparison.Ordinal)
            .Replace(
                "at least ",
                "minstens ",
                StringComparison.Ordinal)
            .Replace(
                " where capacity permits",
                " waar capaciteit beschikbaar is",
                StringComparison.Ordinal)
            .Replace(
                "extra VMs, target ",
                "extra VM's, doelkans ",
                StringComparison.Ordinal)
            .Replace(" places", " plekken", StringComparison.Ordinal)
            .Replace(" hosts each", " hosts per pool", StringComparison.Ordinal)
            .Replace("at most ", "hoogstens ", StringComparison.Ordinal)
            .Replace(" seconds via ", " seconden via ", StringComparison.Ordinal)
            .Replace(" buffer VMs", " buffer-VM's", StringComparison.Ordinal)
            .Replace("selected", "geselecteerd", StringComparison.Ordinal)
            .Replace("eligible", "toegelaten", StringComparison.Ordinal)
            .Replace(
                "excluded: ",
                "overgeslagen: ",
                StringComparison.Ordinal);

        subject = subject switch
        {
            "pool-order" => "poolvolgorde",
            "pool-share" => "poolaandeel",
            "pool-count" => "aantal pools",
            "buffer" => "buffer",
            "below-target-action" => "actie onder doelkans",
            "tranches" => "batches",
            "host-pools" => "host pools",
            "spread" => "spreiding",
            "start" => "startmoment",
            _ => subject,
        };
        return $"{subject}: {choice}";
    }

    private static string DutchRule(string rule)
    {
        return rule
            .Replace(
                "expected total cost per place",
                "verwachte totale kosten per plek",
                StringComparison.Ordinal)
            .Replace(
                "pool choice",
                "poolkeuze",
                StringComparison.Ordinal)
            .Replace(
                "throughput limits",
                "doorvoerlimieten",
                StringComparison.Ordinal)
            .Replace(
                "hard VM admission cap",
                "hard VM-toelatingsplafond",
                StringComparison.Ordinal)
            .Replace(
                " and ",
                " en ",
                StringComparison.Ordinal);
    }

    private static string DutchNumbersInText(string value)
    {
        return NumericToken().Replace(
            value,
            match =>
            {
                var token = match.Value;
                var decimals = token.IndexOf(
                    '.',
                    StringComparison.Ordinal);
                if (decimals >= 0)
                {
                    var precision = token.Length - decimals - 1;
                    return double.TryParse(
                        token,
                        NumberStyles.Float,
                        CultureInfo.InvariantCulture,
                        out var number)
                        ? number.ToString(
                            $"N{precision}",
                            DutchNumbers)
                        : token;
                }

                return long.TryParse(
                    token,
                    NumberStyles.Integer,
                    CultureInfo.InvariantCulture,
                    out var integer)
                    ? integer.ToString("N0", DutchNumbers)
                    : token;
            });
    }

    private static string DutchReason(string reason)
    {
        return reason switch
        {
            "NoEntitlement" => "geen recht",
            "Restricted" => "restrictie",
            "PolicyDenied" => "policy weigert",
            "RegionNotAllowed" => "regio niet toegestaan",
            "VmClassNotEquivalent" => "VM-klasse niet gelijkwaardig",
            "ResidencyMismatch" => "residency niet in orde",
            "ImageReplicaNotReady" => "image-replica niet gereed",
            "SubnetNotProven" => "geen geslaagde proefstart in het subnet",
            "NoQuotaCapacity" => "geen quota",
            "K1AnswerExpired" => "K1-antwoord niet meer geldig",
            _ => reason,
        };
    }

    private static string DutchFailureDomain(string domain)
    {
        return domain switch
        {
            "Zone" => "zone",
            "Region" => "regio",
            "Subscription" => "subscription",
            "VmFamily" => "VM-familie",
            _ => domain,
        };
    }

    [GeneratedRegex(
        @"(?<![A-Za-z0-9-])\d+(?:\.\d+)?(?![A-Za-z0-9-])")]
    private static partial Regex NumericToken();
}
