namespace Rise.Simulation;

public static class FuzzFaultClassifier
{
    public static IReadOnlyList<FuzzFaultClassSummary> Classify(
        IReadOnlyList<FuzzSeedReport> reports)
    {
        var assignments = reports
            .SelectMany(report =>
                report.Violations.Select(violation => (
                    Report: report,
                    Violation: violation,
                    Descriptor: Describe(report, violation))))
            .Where(item => item.Descriptor is not null)
            .ToArray();
        var total = Math.Max(
            1L,
            assignments.LongCount());
        return assignments
            .GroupBy(
                item => item.Descriptor!.Code,
                StringComparer.Ordinal)
            .Select(group =>
            {
                var descriptor = group.First().Descriptor!;
                var failingReports = group
                    .Select(item => item.Report)
                    .DistinctBy(report => report.Seed)
                    .OrderBy(report => report.Seed)
                    .ToArray();
                var exampleRun = failingReports
                    .OrderBy(report =>
                        report.Scenario.Scenario.RequiredPlaces)
                    .ThenBy(report =>
                        report.Scenario.Scenario.Pools.Count)
                    .ThenBy(report =>
                        report.Scenario.Scenario.Specification
                            .PlacesPerHost)
                    .ThenBy(report => report.CrashCount)
                    .ThenBy(report => report.Seed)
                    .First();
                var example = new FuzzFaultClassExample(
                    exampleRun.Seed,
                    exampleRun.Scenario.Scenario.RequiredPlaces,
                    exampleRun.Scenario.Scenario.Specification
                        .PlacesPerHost,
                    exampleRun.Scenario.Scenario.Pools.Count,
                    checked((int)exampleRun.CrashCount),
                    exampleRun.TraceHash,
                    exampleRun.Trace
                        .Where(entry =>
                            entry.Category
                                is "crash"
                                    or "restart"
                                    or "fault"
                                    or "definitive"
                                    or "action"
                                    or "unexpected")
                        .Take(35)
                        .ToArray());
                var count = group.LongCount();
                return new FuzzFaultClassSummary(
                    descriptor.Code,
                    descriptor.Invariant,
                    descriptor.Name,
                    descriptor.Description,
                    count,
                    failingReports.Length,
                    (double)count / total,
                    failingReports
                        .Take(20)
                        .Select(report => report.Seed)
                        .ToArray(),
                    example,
                    descriptor.CoreHypothesis);
            })
            .OrderByDescending(summary => summary.Share)
            .ThenBy(summary => summary.Code, StringComparer.Ordinal)
            .ToArray();
    }

    private static FaultDescriptor? Describe(
        FuzzSeedReport report,
        FuzzViolation violation)
    {
        var detail = violation.Detail;
        var crashed = report.CrashCount > 0;
        return violation.Invariant switch
        {
            FuzzInvariant.AttemptIdentity when detail.Contains(
                "decreased highest attempt",
                StringComparison.Ordinal) =>
                Descriptor(
                    "I1-ATTEMPT-REGRESSION",
                    violation.Invariant,
                    "Pogingsnummer loopt terug",
                    "Een plek krijgt na een crash of meerdere acties een "
                    + "lager hoogste pogingsnummer.",
                    "Rise.Core.Seats.SeatStateMachine/Seat: attempt identity "
                    + "persistence or conditional replacement."),
            FuzzInvariant.AttemptIdentity when detail.Contains(
                "reused VM name",
                StringComparison.Ordinal)
                || detail.Contains(
                    "shared by seats",
                    StringComparison.Ordinal) =>
                Descriptor(
                    "I1-NAME-COLLISION",
                    violation.Invariant,
                    "VM-naam wordt hergebruikt of gedeeld",
                    "Een nieuwe poging hergebruikt een naam of twee plekken "
                    + "verwijzen naar dezelfde VM-naam.",
                    "Rise.Core.NamingPolicy or SeatStateMachine.")
            ,
            FuzzInvariant.AttemptIdentity when detail.Contains(
                "has ",
                StringComparison.Ordinal)
                && detail.Contains(
                    " VM names",
                    StringComparison.Ordinal) =>
                Descriptor(
                    "I1-DUPLICATE-VM-ATTEMPT",
                    violation.Invariant,
                    "Twee VM's voor een poging",
                    "Eén plek en poging heeft tegelijk meerdere bestaande "
                    + "VM-namen.",
                    "TickRunner.ExecuteExternalAsync and late-success adoption.")
            ,
            FuzzInvariant.AttemptIdentity =>
                Descriptor(
                    "I1-OWNERSHIP-MISMATCH",
                    violation.Invariant,
                    "VM-eigenaarschap wijkt af",
                    "Een bestaande VM kan niet eenduidig aan de actieve of "
                    + "opgeslagen schoonmaakpoging worden gekoppeld.",
                    "Reconciler cleanup/adoption or TickRunner observations."),
            FuzzInvariant.ReadyVmPreservation when detail.Contains(
                "lost VM",
                StringComparison.Ordinal)
                || detail.Contains(
                    "left Ready",
                    StringComparison.Ordinal) =>
                Descriptor(
                    "I2-READY-VM-LOST",
                    violation.Invariant,
                    "Ready-plek verliest haar VM",
                    "Werk aan een andere plek veroorzaakt dat een Ready-plek "
                    + "haar operationele VM verliest.",
                    "Reconciler.ProcessSeat/Ready protection or cleanup routing."),
            FuzzInvariant.ReadyVmPreservation =>
                Descriptor(
                    "I2-READY-VM-DELETED",
                    violation.Invariant,
                    "Ready-VM wordt verwijderd",
                    "TickRunner vraagt verwijdering van de actieve VM van een "
                    + "Ready-plek.",
                    "TickRunner.ExecuteExternalAsync/DeleteCleanup selection."),
            FuzzInvariant.CreationBound =>
                Descriptor(
                    "I3-CREATION-BOUND",
                    violation.Invariant,
                    "Aanmaakgrens wordt overschreden",
                    "Het aantal werkelijk aangemaakte VM's overschrijdt de "
                    + "examengrens of de poginggebonden bovengrens.",
                    "Reconciler issuance ceiling or TickRunner claim revalidation."),
            FuzzInvariant.NoUnexpectedException =>
                Descriptor(
                    "I4-UNEXPECTED-EXCEPTION",
                    violation.Invariant,
                    "Onverwachte exception ontsnapt",
                    "TickRunner laat een fout anders dan SimulatedCrash naar "
                    + "het harnas ontsnappen.",
                    "TickRunner.RunAsync or the called Reconciler/store branch."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "Azure VM ",
                StringComparison.Ordinal)
                && detail.Contains(
                    " leaked",
                    StringComparison.Ordinal) =>
                Descriptor(
                    "I5-ORPHAN-VM",
                    violation.Invariant,
                    "Bestaande VM blijft zonder Ready-eigenaar",
                    "Na een stille periode bestaat er nog een VM die niet door "
                    + "een Ready-plek wordt bezeten en niet is verwijderd.",
                    "TickRunner/Reconciler late-success cleanup and "
                    + "SeatCleanupIntent retention."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "ended Creating",
                StringComparison.Ordinal) =>
                crashed
                    ? Descriptor(
                        "I5-RESTART-CREATING-STALL",
                        violation.Invariant,
                        "Herstart laat een plek in Creating vastlopen",
                        "Na een geinjecteerde crash blijft een BeforeCreate- of "
                        + "retry-plek Creating en wordt er geen nieuwe PUT of "
                        + "menselijke melding geproduceerd.",
                        "TickRunner.ReserveProbeBatchAsync discards a denied "
                        + "governor state; ObserveAsync then stays incomplete "
                        + "and Reconciler.ProcessExam exits after Observe.")
                    : Descriptor(
                        "I5-CREATING-STALL",
                        violation.Invariant,
                        "Plek blijft in Creating",
                        "Na de stille periode blijft een create actief zonder "
                        + "latere waarneming, retry of menselijke escalatie.",
                        "TickRunner operation recovery and Reconciler.ProcessTimeout."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "ended Planned",
                StringComparison.Ordinal) =>
                report.Trace.Any(entry =>
                        entry.Detail.Contains(
                            "ReplanBatch",
                            StringComparison.Ordinal)
                        || entry.Detail.Contains(
                            "explicitly excluded",
                            StringComparison.Ordinal)
                        || entry.Detail.Contains(
                            "FR-K1-04",
                            StringComparison.Ordinal))
                    ? Descriptor(
                        "I5-BLOCKED-PLANNED-NO-HUMAN",
                        violation.Invariant,
                        "Geblokkeerde pool laat plekken stil Planned",
                        "Een batch of pool wordt uitgesloten, maar de "
                        + "bijbehorende exam-plekken blijven Planned zonder "
                        + "shift, bufferpromotie of een terminale menselijke "
                        + "beslissing.",
                        "Reconciler.ReleaseEligibleBatches and "
                        + "ShiftOutOfFailedRegions.")
                    : crashed
                        ? Descriptor(
                            "I5-RESTART-PLANNED-STALL",
                            violation.Invariant,
                            "Herstart laat geplande plekken stil staan",
                            "Na een geinjecteerde crash blijven Planned-plekken "
                            + "staan terwijl de tick alleen waarnemingsacties "
                            + "uitvoert en geen terminale voortzetting geeft.",
                            "TickRunner empty-governor refill plus the "
                            + "incomplete observation early return in "
                            + "Reconciler.ProcessExam.")
                        : Descriptor(
                            "I5-PLANNED-NO-ESCALATION",
                            violation.Invariant,
                            "Geplande plek krijgt geen vervolg",
                            "Na de stille periode staat een exam-plek nog Planned "
                            + "zonder create, terminale toestand of escalatie.",
                            "Reconciler.ReleaseEligibleBatches/ProcessSeat."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "ended Failed",
                StringComparison.Ordinal) =>
                Descriptor(
                    "I5-FAILED-NO-HUMAN",
                    violation.Invariant,
                    "Failed-plek zonder melding",
                    "Een definitief mislukt examenwerkstuk blijft Failed zonder "
                    + "een vastgelegde menselijke beslisoptie.",
                    "Ladder.NotifyHuman and Reconciler failure handling."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "ended Abandoned",
                StringComparison.Ordinal) =>
                Descriptor(
                    "I5-ABANDONED-NO-HUMAN",
                    violation.Invariant,
                    "Abandoned-plek zonder melding",
                    "Een plek is Abandoned maar heeft geen bewaarbare melding "
                    + "die het tekort of de operatorkeuze uitlegt.",
                    "Reconciler buffer promotion/abandon path."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "ended Released",
                StringComparison.Ordinal) =>
                Descriptor(
                    "I5-RELEASED-NO-HUMAN",
                    violation.Invariant,
                    "Plek eindigt Released zonder verklaring",
                    "Een examenplek eindigt Released, buiten de toegestane "
                    + "Ready/Abandoned/Failed-uitkomst en zonder een "
                    + "gemelde operatorbeslissing.",
                    "Reconciler release/cleanup path and ReconcileBatch "
                    + "disposition handling."),
            FuzzInvariant.QuiescentCompletion when detail.Contains(
                "ended Provisioned",
                StringComparison.Ordinal)
                || detail.Contains(
                    "ended Registering",
                    StringComparison.Ordinal)
                || detail.Contains(
                    "ended Probing",
                    StringComparison.Ordinal)
                || detail.Contains(
                    "ended Degraded",
                    StringComparison.Ordinal) =>
                Descriptor(
                    "I5-READINESS-STALL",
                    violation.Invariant,
                    "Gereedheidsfase blijft hangen",
                    "Een VM blijft in registratie, probe, Degraded of "
                    + "Provisioned zonder tijdige overgang of escalatie.",
                    "TickRunner readiness observations and Reconciler "
                    + "timeout transitions."),
            FuzzInvariant.QuiescentCompletion =>
                Descriptor(
                    "I5-NONTERMINAL-END",
                    violation.Invariant,
                    "Niet-terminale toestand aan het eind",
                    "De stille-periode-invariant eindigt in een niet-terminale "
                    + "toestand zonder bewijs aan een mens.",
                    "Reconciler state transitions and batch release."),
            FuzzInvariant.DefinitivePoolRejection =>
                Descriptor(
                    "I6-CREATE-AFTER-REFUSAL",
                    violation.Invariant,
                    "Nieuwe create na definitieve weigering",
                    "Na een bevestigde quota-, policy- of SKU-weigering wordt "
                    + "toch opnieuw in dezelfde pool aangemaakt.",
                    "Reconciler pool blocking and TickRunner live pre-PUT check."),
            FuzzInvariant.GovernorPrevents429 =>
                Descriptor(
                    "I7-NATURAL-429",
                    violation.Invariant,
                    "Governor laat Azure 429 door",
                    "De simulator geeft een 100%-limiet-429 terug terwijl de "
                    + "governor op 80% had moeten blijven.",
                    "Governor limits or TickRunner Reserve/EvaluateReserved."),
            FuzzInvariant.DeterministicTrace =>
                Descriptor(
                    "I8-NONDETERMINISTIC",
                    violation.Invariant,
                    "Dezelfde seed wijkt af",
                    "Twee runs met dezelfde seed en invoer leveren een "
                    + "verschillende spoorhash.",
                    "Simulator ordering or core state iteration."),
            FuzzInvariant.TickBudget =>
                Descriptor(
                    "I9-TICK-BUDGET",
                    violation.Invariant,
                    "Tick overschrijdt tijdbudget",
                    "De virtuele duur van een tick is groter dan het "
                    + "geconfigureerde budget plus de kleine marge.",
                    "TickRunner budget checks and action scheduling."),
            _ => null,
        };
    }

    private static FaultDescriptor Descriptor(
        string code,
        FuzzInvariant invariant,
        string name,
        string description,
        string coreHypothesis) =>
        new(
            code,
            invariant,
            name,
            description,
            coreHypothesis);

    private sealed record FaultDescriptor(
        string Code,
        FuzzInvariant Invariant,
        string Name,
        string Description,
        string CoreHypothesis);
}
