using Rise.App.Api;

namespace Rise.App.Demo;

/// <summary>Tijden in de voorbeeldomgeving (winter, UTC+1).</summary>
public static class Demotijd
{
    public static readonly TimeSpan Offset = TimeSpan.FromHours(1);

    /// <summary>Het moment waarop de voorbeeldomgeving begint: de donderdag voor week 2 van 2027.</summary>
    public static readonly DateTimeOffset Start = new(2026, 12, 31, 10, 20, 0, Offset);

    public static DateTimeOffset Op(DateOnly dag, TimeOnly tijd) => new(dag.ToDateTime(tijd), Offset);

    public static DateOnly Dag(DateTimeOffset moment) => DateOnly.FromDateTime(moment.ToOffset(Offset).DateTime);
}

/// <summary>
/// De klok van de voorbeeldomgeving: begint op het startmoment en loopt mee met de echte tijd. Een verzoek mag een ander
/// moment vragen (de tijdschuif).
/// </summary>
public sealed class DemoKlok(TimeProvider tijd, DateTimeOffset? start = null) : IPlanningsklok
{
    private readonly DateTimeOffset _begin = start ?? Demotijd.Start;
    private readonly DateTimeOffset _gestart = tijd.GetUtcNow();

    public DateTimeOffset Nu(DateTimeOffset? gevraagd) =>
        (gevraagd ?? _begin + (tijd.GetUtcNow() - _gestart)).ToOffset(Demotijd.Offset);
}
