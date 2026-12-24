namespace Rise.App.Domain;

/// <param name="GemetenP95RondeInterval">De p95 van het gemeten interval tussen rondes van de engine (uit Meta).</param>
/// <param name="Bouwduur">De p90 van eerdere pogingen in dat netwerk en die hardwareklasse.</param>
/// <param name="Hercontrole">De proef van laag 2 en 3 opnieuw.</param>
/// <param name="HerstelPlekken">Het aantal plekken dat uit drain mode komt en waarvan de koppeling wordt teruggelezen.</param>
/// <param name="RollenKlaar">De rollen voor de groep of het uitwijknetwerk staan al klaar (stap 1 van de toelating).</param>
public sealed record TijdsbudgetInvoer(
    TimeSpan GemetenP95RondeInterval,
    TimeSpan Bouwduur,
    TimeSpan Hercontrole,
    int HerstelPlekken,
    bool RollenKlaar);

/// <summary>
/// De uiterste keuzetijd van een optie die bouwt:
/// start - (opname + bouwduur + hercontrole + vrijgave + rolwachttijd).
/// </summary>
public static class BesluitTijdsbudget
{
    /// <summary>Hoogstens een timerinterval (15 s) plus de lopende ronde (25 s).</summary>
    public static readonly TimeSpan OpnameMinimum = TimeSpan.FromSeconds(40);

    /// <summary>Een roltoewijzing kan tot 10 minuten duren (engine-ontwerp).</summary>
    public static readonly TimeSpan RolWachttijd = TimeSpan.FromMinutes(10);

    public const double SchrijfaanroepenPerSeconde = 10;

    public static readonly TimeSpan RondeBudget = TimeSpan.FromSeconds(25);

    public static TimeSpan Opname(TimeSpan gemetenP95RondeInterval) =>
        OpAMinuutAfgerond(gemetenP95RondeInterval > OpnameMinimum ? gemetenP95RondeInterval : OpnameMinimum);

    public static TimeSpan Vrijgave(int herstelPlekken)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(herstelPlekken);
        var schrijven = TimeSpan.FromSeconds(herstelPlekken / SchrijfaanroepenPerSeconde);
        return OpAMinuutAfgerond(schrijven + RondeBudget);
    }

    public static TimeSpan Totaal(TijdsbudgetInvoer invoer)
    {
        ArgumentNullException.ThrowIfNull(invoer);
        return Opname(invoer.GemetenP95RondeInterval)
            + invoer.Bouwduur
            + invoer.Hercontrole
            + Vrijgave(invoer.HerstelPlekken)
            + (invoer.RollenKlaar ? TimeSpan.Zero : RolWachttijd);
    }

    public static DateTimeOffset UiterlijkeKeuzetijd(DateTimeOffset start, TijdsbudgetInvoer invoer) =>
        start - Totaal(invoer);

    private static TimeSpan OpAMinuutAfgerond(TimeSpan duur) =>
        TimeSpan.FromMinutes(Math.Ceiling(duur.TotalMinutes));
}
