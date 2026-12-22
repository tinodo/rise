using System.Globalization;
using Rise.Core.Distribution;
using Rise.Core.Selection;

namespace Rise.Plan;

/// <summary>
/// The result of one run of the requirements mode: what the selection
/// left, and the plan.
/// </summary>
public sealed record RequirementsReport(
    RequirementsPlanInput Input,
    CandidateSet Candidates,
    CandidatePlan Plan)
{
    public static RequirementsReport Create(RequirementsPlanInput input)
    {
        ArgumentNullException.ThrowIfNull(input);
        var set = CandidateBuilder.Build(
            input.Requirements,
            input.Subnets,
            input.Catalogs,
            input.Quotas,
            input.Prices,
            subnetReserveMinimumIps: input.BudgetSettings.SubnetReserveMinimumIps,
            subnetReservePercent: input.BudgetSettings.SubnetReservePercent,
            images: input.Images);
        var (candidates, budgets) = PlanInputBuilder.Build(
            set,
            input.Quotas,
            input.Evidence,
            input.BudgetSettings);
        var plan = CandidatePlanner.Plan(new PlanRequest(
            input.RequiredVms,
            candidates,
            budgets,
            input.PlannerSettings));
        return new RequirementsReport(input, set, plan);
    }
}

public static class RequirementsReportFormatter
{
    private static readonly NumberFormatInfo DutchNumbers =
        CreateDutchNumberFormat();

    public static string Format(RequirementsReport report)
    {
        ArgumentNullException.ThrowIfNull(report);
        var input = report.Input;
        var plan = report.Plan;
        var writer = new StringWriter(CultureInfo.InvariantCulture)
        {
            NewLine = "\n",
        };
        writer.WriteLine("RISE: keuze van VM-maten, zones en regio's");
        writer.WriteLine(DutchOutcome(plan));
        if (plan.Outcome == PlanOutcome.FeasibleWithTarget
            && !plan.CanStartWithoutDecision)
        {
            writer.WriteLine(
                "Het plan start pas na een besluit van een mens, met een kleine eerste tranche, "
                + "omdat dit aantal VM's nog niet is bewezen.");
        }

        foreach (var hint in MissingDataHints(report))
        {
            writer.WriteLine(hint);
        }

        writer.WriteLine();

        writer.WriteLine("Eisen");
        writer.WriteLine(
            $"- VM's die klaar moeten staan: {Integer(input.RequiredVms)}.");
        writer.WriteLine($"- Per VM: {DutchRequirements(input.Requirements)}.");
        writer.WriteLine(
            $"- Elke VM wordt {Decimal(input.PlannerSettings.BillableHours, 1)} uur gefactureerd.");
        writer.WriteLine(
            "- Bovengrens per regio: "
            + $"{Percent(input.PlannerSettings.MaxRegionShare)}; per maat: "
            + $"{Percent(input.PlannerSettings.MaxSizeShare)} (zacht: het plan zegt het als een grens niet kan worden aangehouden).");

        writer.WriteLine();
        writer.WriteLine("Aangewezen subnetten");
        foreach (var subnet in input.Subnets)
        {
            writer.WriteLine(
                $"- {subnet.ResourceGroup}/{subnet.VirtualNetwork}/{subnet.Subnet}: regio {subnet.Region}; uitgaand pad "
                + $"{subnet.EgressPath}; {DutchProof(subnet.Proof)}; "
                + $"{Integer(subnet.UsableIpAddresses(input.BudgetSettings.SubnetReserveMinimumIps, input.BudgetSettings.SubnetReservePercent))} "
                + "adressen bruikbaar.");
        }

        writer.WriteLine();
        writer.WriteLine("Aangewezen images");
        if (input.Images is not { Count: > 0 })
        {
            writer.WriteLine(
                "- Geen image aangewezen: RISE neemt alleen SCSI aan, zoals Azure doet bij een image "
                + "zonder NVMe-label. Wijs een image aan met tools\\Collect-AzureCatalog.ps1 -ImageReference.");
        }
        else
        {
            foreach (var image in input.Images)
            {
                writer.WriteLine(
                    $"- {ShortImage(image.Reference)}: schijfcontrollers "
                    + (image.SupportsScsi && image.SupportsNvme
                        ? "SCSI en NVMe"
                        : image.SupportsNvme ? "alleen NVMe" : "alleen SCSI")
                    + (image.Regions is { } regions
                        ? "; gerepliceerd naar " + string.Join(", ", regions)
                        : string.Empty)
                    + ".");
            }
        }

        writer.WriteLine();
        writer.WriteLine("Hoe de keuze versmalt (per abonnement en regio)");
        writer.WriteLine(
            "Regio | In catalogus | Passende maten | Regio dicht | Geen quota "
            + "| Geen prijs | Over na regio en quota | Zonder zones | Maat x zone");
        foreach (var summary in report.Candidates.Summaries
            .OrderBy(item => item.Region, StringComparer.Ordinal)
            .ThenBy(item => item.SubscriptionId, StringComparer.Ordinal))
        {
            writer.WriteLine(
                $"{summary.Region} | {Integer(summary.CatalogSizes)} | "
                + $"{Integer(summary.FitSizes)} | {Integer(summary.LocationRestricted)} | "
                + $"{Integer(summary.NoQuota)} | {Integer(summary.NoPrice)} | "
                + $"{Integer(summary.RemainingSizes)} | {Integer(summary.SizesWithoutZones)} | "
                + $"{Integer(summary.SizeZoneCandidates)}");
        }

        var excludedSubnets = report.Candidates.Exclusions
            .Where(item => item.SizeName == "*")
            .ToArray();
        foreach (var exclusion in excludedSubnets)
        {
            writer.WriteLine(
                $"Subnet {exclusion.SubnetId} doet niet mee: "
                + $"{DutchExclusion(exclusion.Reason)}.");
        }

        writer.WriteLine();
        writer.WriteLine("Het plan");
        if (plan.Outcome == PlanOutcome.Infeasible)
        {
            writer.WriteLine(
                plan.MaximumByFilling == plan.MaximumUpperBound
                    ? $"- Het meeste dat past: {Integer(plan.TotalVms)} VM's; nodig: "
                        + $"{Integer(plan.RequiredVms)}; tekort: {Integer(plan.ShortfallVms)}."
                    : $"- In de gevonden verdeling passen {Integer(plan.TotalVms)} VM's "
                        + $"(hooguit {Integer(plan.MaximumUpperBound)} kunnen passen); nodig: "
                        + $"{Integer(plan.RequiredVms)}; tekort in deze verdeling: "
                        + $"{Integer(plan.ShortfallVms)}.");
        }
        else
        {
            writer.WriteLine(
                $"- {Integer(plan.TotalVms)} VM's in totaal: {Integer(plan.RequiredVms)} nodig "
                + $"en {Integer(plan.ExtraVms)} extra.");
            writer.WriteLine(
                $"- Kans dat er genoeg VM's klaar zijn: {Probability(plan.Probability)}; "
                + $"doelkans: {Probability(plan.TargetProbability)}.");
        }
        if (plan.Allocations.Count > 0)
        {
            writer.WriteLine(
                $"- Verwachte kosten: {Decimal(plan.ExpectedCost, 2)} {plan.Currency} "
                + "(tarief van Linux-compute; Windows 11 op AVD hoort daar naar verwachting op uit te komen)"
                + (plan.ConservativeCost is { } conservative
                    ? $"; voorzichtige schatting {Decimal(conservative, 2)} {plan.Currency} (tarief van Windows-compute)."
                    : "; een voorzichtige schatting ontbreekt voor een gebruikte maat."));
        }

        if (plan.Outcome != PlanOutcome.Infeasible)
        {
            writer.WriteLine(
                plan.MaximumByFilling == plan.MaximumUpperBound
                    ? $"- Er passen precies {Integer(plan.MaximumByFilling)} VM's binnen de capaciteitsgrenzen."
                    : $"- Er passen minstens {Integer(plan.MaximumByFilling)} en hoogstens "
                        + $"{Integer(plan.MaximumUpperBound)} VM's binnen de capaciteitsgrenzen.");
        }

        if (plan.Allocations.Count > 0)
        {
            WriteGroup(
                writer,
                "Per regio",
                plan.Allocations.GroupBy(item => item.Candidate.Region));
            WriteGroup(
                writer,
                "Per maat",
                plan.Allocations.GroupBy(item => item.Candidate.VmSizeName));

            writer.WriteLine();
            writer.WriteLine("Verdeling, in de volgorde waarin RISE de VM's aanvraagt: de goedkoopste eerst");
            writer.WriteLine("Regio | Maat | Zone | VM's | Uurprijs | Schijfcontroller");
            foreach (var item in plan.Allocations)
            {
                writer.WriteLine(
                    $"{item.Candidate.Region} | {item.Candidate.VmSizeName} | "
                    + $"{DutchZone(item.Candidate.Zone)} | {Integer(item.Vms)} | "
                    + $"{Decimal(item.Candidate.ExpectedPricePerHour, 4)} | "
                    + item.Candidate.DiskController);
            }
        }

        if (plan.Scenarios.Count > 0)
        {
            writer.WriteLine();
            writer.WriteLine("Wat blijft er over als een domein helemaal uitvalt");
            writer.WriteLine(
                "Niveau | Domein | VM's weg | Blijven over | Ruimte erbuiten | "
                + "Genoeg zonder extra? | Herstelbaar binnen quota?");
            foreach (var scenario in plan.Scenarios)
            {
                writer.WriteLine(
                    $"{DutchLevel(scenario.Level)} | {DutchDomain(scenario.Domain)} | "
                    + $"{Integer(scenario.LostVms)} | {Integer(scenario.RemainingVms)} | "
                    + $"{Integer(scenario.HeadroomOutsideDomain)} | "
                    + $"{YesNo(scenario.SurvivesWithoutHeadroom)} | "
                    + $"{YesNo(scenario.RecoverableWithinQuota)}");
            }

            writer.WriteLine(
                "Een domein is een zone, een maat in een regio, of een hele regio. "
                + "De extra VM's dekken losse mislukkingen; een heel domein dekken ze "
                + "alleen als het eerste 'ja' hierboven staat. Anders hangt het herstel af "
                + "van ruimte buiten het domein.");
        }

        writer.WriteLine();
        writer.WriteLine("Bevindingen");
        if (plan.Findings.Count == 0)
        {
            writer.WriteLine("- Geen.");
        }

        foreach (var finding in plan.Findings)
        {
            writer.WriteLine($"- {DutchFinding(finding)}");
        }

        return writer.ToString();
    }

    public static string FormatJson(RequirementsReport report)
    {
        ArgumentNullException.ThrowIfNull(report);
        var plan = report.Plan;
        var value = new
        {
            outcome = plan.Outcome,
            requiredVms = plan.RequiredVms,
            totalVms = plan.TotalVms,
            extraVms = plan.ExtraVms,
            shortfallVms = plan.ShortfallVms,
            canStartWithoutDecision = plan.CanStartWithoutDecision,
            probability = plan.Probability,
            targetProbability = plan.TargetProbability,
            billableHours = report.Input.PlannerSettings.BillableHours,
            currency = plan.Currency,
            expectedCost = plan.ExpectedCost,
            conservativeCost = plan.ConservativeCost,
            maximumByFilling = plan.MaximumByFilling,
            maximumUpperBound = plan.MaximumUpperBound,
            allocations = plan.Allocations.Select(item => new
            {
                subnet = item.Candidate.SubnetId,
                subscription = item.Candidate.SubscriptionId,
                region = item.Candidate.Region,
                zone = item.Candidate.Zone,
                vmSize = item.Candidate.VmSizeName,
                family = item.Candidate.Family,
                vCpus = item.Candidate.VCpus,
                vms = item.Vms,
                expectedPricePerHour = item.Candidate.ExpectedPricePerHour,
                conservativePricePerHour = item.Candidate.ConservativePricePerHour,
                image = item.Candidate.ImageReference.Length == 0
                    ? null
                    : item.Candidate.ImageReference,
                diskControllerType = item.Candidate.DiskController,
            }),
            summaries = report.Candidates.Summaries,
            excluded = report.Candidates.Exclusions
                .GroupBy(item => item.Reason)
                .OrderBy(group => group.Key)
                .Select(group => new { reason = group.Key, count = group.Count() }),
            scenarios = plan.Scenarios,
            findings = plan.Findings,
        };
        return PlanJson.SerializeValue(value);
    }

    private static void WriteGroup(
        StringWriter writer,
        string title,
        IEnumerable<IGrouping<string, CandidateAllocation>> groups)
    {
        writer.WriteLine();
        writer.WriteLine(title);
        foreach (var group in groups.OrderBy(item => item.Key, StringComparer.Ordinal))
        {
            writer.WriteLine($"- {group.Key}: {Integer(group.Sum(item => item.Vms))} VM's");
        }
    }

    private static string ShortImage(string reference)
    {
        // A gallery image is a resource ID with the subscription in it: the
        // report shows the gallery, the definition and the version only.
        const string galleries = "/galleries/";
        var index = reference.IndexOf(galleries, StringComparison.OrdinalIgnoreCase);
        return reference.StartsWith("/subscriptions/", StringComparison.OrdinalIgnoreCase)
            && index >= 0
            ? "..." + reference[index..]
            : reference;
    }

    private static string DutchOutcome(CandidatePlan plan)
    {
        return plan.Outcome switch
        {
            PlanOutcome.FeasibleWithTarget =>
                "Uitkomst: het plan past binnen de quota, de subnetten en de andere "
                + "capaciteitsgrenzen en haalt de doelkans.",
            PlanOutcome.FeasibleBelowTarget =>
                "Uitkomst: het plan past binnen de quota, de subnetten en de andere "
                + "capaciteitsgrenzen, maar haalt de doelkans niet of kost meer dan het "
                + "plafond. Een mens beslist (zie de bevindingen).",
            PlanOutcome.NotQualified =>
                "Uitkomst: het plan kan nog niet starten, omdat er bewijs of een gegeven "
                + "ontbreekt (zie de bevindingen).",
            PlanOutcome.Infeasible when plan.MaximumUpperBound >= plan.RequiredVms =>
                "Uitkomst: er is geen verdeling gevonden voor "
                + $"{Integer(plan.RequiredVms)} VM's. Of die bestaat, is niet vast te "
                + $"stellen: er passen zeker {Integer(plan.MaximumByFilling)} en "
                + $"hooguit {Integer(plan.MaximumUpperBound)} VM's.",
            PlanOutcome.Infeasible =>
                $"Uitkomst: het kan niet. Binnen de quota, de subnetten en de andere "
                + $"grenzen passen hooguit {Integer(plan.MaximumUpperBound)} VM's; "
                + $"nodig zijn er {Integer(plan.RequiredVms)}.",
            _ => plan.Outcome.ToString(),
        };
    }

    private static string DutchRequirements(WorkloadRequirements requirements)
    {
        var parts = new List<string>
        {
            $"{Integer(requirements.MinVCpus)} tot {Integer(requirements.MaxVCpus)} vCPU",
            $"{Decimal(requirements.MinMemoryGiB, 0)} tot {Decimal(requirements.MaxMemoryGiB, 0)} GiB geheugen",
            requirements.Gpu.Required
                ? $"minstens {Decimal(requirements.Gpu.MinimumGpuCount, 0)} GPU"
                : "geen GPU",
        };
        if (requirements.RequireGeneration2)
        {
            parts.Add("generatie 2");
        }

        if (requirements.RequireTrustedLaunch)
        {
            parts.Add("Trusted Launch");
        }

        if (requirements.RequireX64)
        {
            parts.Add("x64");
        }

        if (requirements.RequirePremiumDisk)
        {
            parts.Add("Premium SSD");
        }

        parts.Add(requirements.ZonePolicy switch
        {
            ZonePolicy.ZonalOnly => "alleen zonale plaatsing",
            ZonePolicy.ZonalOrRegional => "zonaal, of regionaal als een maat geen zones heeft",
            _ => "zones niet vereist",
        });
        return string.Join(", ", parts);
    }

    private static string DutchProof(SubnetProof proof)
    {
        return proof switch
        {
            SubnetProof.Proven => "proefstart geslaagd",
            SubnetProof.Failed => "proefstart mislukt",
            _ => "nog geen proefstart",
        };
    }

    private static string DutchExclusion(CandidateExclusionReason reason)
    {
        return reason switch
        {
            CandidateExclusionReason.NoCatalog => "geen SKU-lijst voor dit abonnement en deze regio",
            CandidateExclusionReason.NoQuotaSnapshot => "geen quotagegevens voor dit abonnement en deze regio",
            CandidateExclusionReason.SubnetFailed => "de intake of de proefstart van het subnet is mislukt",
            CandidateExclusionReason.SubnetFull => "het subnet heeft geen vrije adressen",
            CandidateExclusionReason.LocationRestricted => "de regio is dicht voor dit abonnement",
            CandidateExclusionReason.AllZonesRestricted => "alle zones zijn dicht",
            CandidateExclusionReason.RegionalNotAllowed => "de maat heeft geen zones en er mag alleen zonaal worden geplaatst",
            CandidateExclusionReason.NoRegionalQuota => "geen regionale vCPU-quota",
            CandidateExclusionReason.NoFamilyQuota => "geen quota voor de maatfamilie",
            CandidateExclusionReason.NoPrice => "geen uurprijs bekend",
            CandidateExclusionReason.NoCompatibleImage => "geen van de aangewezen images past bij de schijfcontroller van deze maat",
            CandidateExclusionReason.NoImageInRegion => "geen aangewezen image is naar deze regio gerepliceerd",
            _ => reason.ToString(),
        };
    }

    private static IEnumerable<string> MissingDataHints(
        RequirementsReport report)
    {
        if (report.Plan.Outcome != PlanOutcome.Infeasible)
        {
            yield break;
        }

        var noPrice = report.Candidates.Exclusions.Count(item =>
            item.Reason == CandidateExclusionReason.NoPrice);
        var noData = report.Candidates.Exclusions.Count(item =>
            item.Reason is CandidateExclusionReason.NoCatalog
                or CandidateExclusionReason.NoQuotaSnapshot);
        var noImage = report.Candidates.Exclusions.Count(item =>
            item.Reason == CandidateExclusionReason.NoImageInRegion);
        if (noPrice > 0)
        {
            yield return $"Let op: {Integer(noPrice)} maten deden niet mee, omdat er geen uurprijs van bekend is. Haal de prijzen opnieuw op.";
        }

        if (noData > 0)
        {
            yield return $"Let op: {Integer(noData)} subnetten deden niet mee, omdat er geen SKU-lijst of quotagegevens van zijn.";
        }

        if (noImage > 0)
        {
            yield return $"Let op: {Integer(noImage)} subnetten deden niet mee, omdat geen aangewezen image naar hun regio is gerepliceerd.";
        }
    }

    private static string DutchDomain(string domain)
    {
        return domain.EndsWith("|?", StringComparison.Ordinal)
            ? domain[..^2] + " (zones onbekend)"
            : domain;
    }

    private static string DutchLevel(ScenarioLevel level)
    {
        return level switch
        {
            ScenarioLevel.Zone => "zone",
            ScenarioLevel.SizeInRegion => "maat in een regio",
            ScenarioLevel.Region => "regio",
            _ => level.ToString(),
        };
    }

    private static string DutchZone(string zone)
    {
        return zone == Candidate.RegionalZone ? "geen (regionaal)" : zone;
    }

    private static string DutchFinding(PlanFinding finding)
    {
        return finding.Kind switch
        {
            PlanFindingKind.SubnetNotProven =>
                $"Subnet {finding.Subject} heeft nog geen geslaagde proefstart (canary).",
            PlanFindingKind.EgressEnvelopeMissing =>
                $"Voor het uitgaande pad {finding.Subject} heeft het netwerkteam niet alle drie de grenzen opgegeven (gelijktijdige VM's, nieuwe VM's per minuut en registraties per minuut).",
            PlanFindingKind.MissingPrerequisite =>
                $"Er ontbreekt een gegeven: {finding.Subject}.",
            PlanFindingKind.RegionShareLapsed =>
                "De bovengrens per regio kon niet worden aangehouden, omdat het plan anders niet paste.",
            PlanFindingKind.SizeShareLapsed =>
                "De bovengrens per maat kon niet worden aangehouden, omdat het plan anders niet paste.",
            PlanFindingKind.PackingOrderFallback =>
                "De goedkoopste volgorde paste niet; het plan gebruikt de volgorde die de meeste VM's kwijt kan.",
            PlanFindingKind.NotProvenAtScale when finding.OtherValue == 0 =>
                $"Er is nog geen proef op schaal gedaan. Een plan van {Integer(finding.Value)} VM's is daarom niet bewezen.",
            PlanFindingKind.NotProvenAtScale =>
                $"Het plan telt {Integer(finding.Value)} VM's en is bewezen tot {Integer(finding.OtherValue)} VM's.",
            PlanFindingKind.BelowTargetByCapacity =>
                "De doelkans is niet gehaald, omdat er niet meer VM's binnen de grenzen passen.",
            PlanFindingKind.BelowTargetByCost =>
                "De doelkans is niet gehaald, omdat het kostenplafond de extra VM's tegenhoudt.",
            PlanFindingKind.CostCeilingLimitsExtraVms =>
                $"Het kostenplafond laat {Integer(finding.Value)} VM's toe en het bufferbeleid wilde er {Integer(finding.OtherValue)}. Het plan haalt de doelkans toch.",
            PlanFindingKind.CostCeilingExceeded =>
                $"De benodigde VM's kosten alleen al {Decimal(finding.Value / 100m, 2)} tegen een plafond van {Decimal(finding.OtherValue / 100m, 2)}. Een mens beslist.",
            PlanFindingKind.UnqualifiedCandidatesLeftOut =>
                (finding.Value == 1
                    ? "1 subnet doet niet mee"
                    : $"{Integer(finding.Value)} subnetten doen niet mee")
                + $" ({finding.Subject}): er is nog geen geslaagde proefstart of de envelop van het uitgaande pad is niet compleet. De andere subnetten zijn genoeg voor dit plan.",
            PlanFindingKind.NoObservations =>
                $"Voor {Integer(finding.Value)} van de {Integer(finding.OtherValue)} gekozen combinaties van regio en maat zijn er nog geen waarnemingen. Voor die combinaties gebruikt RISE de vooraf ingestelde uitvalkans.",
            PlanFindingKind.ZoneMappingUnknown =>
                "Zonenummers kunnen per abonnement naar een andere fysieke zone wijzen. Doen in een regio zones van meer dan één abonnement mee, ook zonder VM's, dan rekent de zonetabel met het slechtste geval.",
            PlanFindingKind.ImageLimitPerRegion =>
                $"In {finding.Subject} staan {Integer(finding.Value)} VM's van dezelfde imageversie. Het ontwerp rekent met ongeveer {Integer(finding.OtherValue)} per regio en imageversie; daarboven zijn meer tranches of extra imageversies nodig.",
            PlanFindingKind.BelowTargetByBufferPolicy =>
                "De doelkans is niet gehaald, omdat het gekozen bufferbeleid minder extra VM's geeft dan nodig is.",
            PlanFindingKind.ConservativePriceMissing =>
                $"Voor {Integer(finding.Value)} gebruikte maat of maten ontbreekt de voorzichtige prijs: {finding.Subject}.",
            PlanFindingKind.MaximumUndetermined =>
                $"Het maximum is niet exact vast te stellen: er passen zeker {Integer(finding.Value)} en hooguit {Integer(finding.OtherValue)} VM's.",
            PlanFindingKind.MaximumBelowRequired =>
                $"Er passen hooguit {Integer(finding.Value)} VM's; nodig zijn er {Integer(finding.OtherValue)}.",
            _ => finding.Kind.ToString(),
        };
    }

    private static string YesNo(bool value) => value ? "ja" : "nee";

    private static string Integer(long value) =>
        value.ToString("N0", DutchNumbers);

    private static string Decimal(decimal value, int decimals) =>
        value.ToString($"N{decimals}", DutchNumbers);

    private static string Decimal(double value, int decimals) =>
        value.ToString($"N{decimals}", DutchNumbers);

    private static string Percent(double value) =>
        value.ToString("P2", DutchNumbers);

    private static string Probability(double value) =>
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
}
