using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Een vaste kopie van de wereld, zodat een verzoek overal hetzelfde ziet.</summary>
internal sealed record Momentopname(
    IReadOnlyList<Examen> Examens,
    IReadOnlyList<Voorziening> Voorzieningen,
    IReadOnlyList<Logregel> Logboek,
    IReadOnlyDictionary<string, DateTimeOffset> Aanwijzingen,
    IReadOnlyList<Netwerkverzoek> Netwerkverzoeken,
    RegieStaat Regie,
    AtelierStaat Atelier,
    BeheerStaat Beheer,
    InzichtStaat Inzicht);

/// <summary>De wereld zelf; alleen aanpassen binnen <see cref="DemoWereld.Wijzig{T}"/>.</summary>
internal sealed class Wereldstaat
{
    private int _examen;
    private int _voorziening = Voorbeeldinstelling.Voorzieningen.Count;
    private int _verzoek = 13;
    private int _regie;

    public List<Examen> Examens { get; } = [.. Voorbeeldinstelling.Examens];

    public List<Voorziening> Voorzieningen { get; } = [.. Voorbeeldinstelling.Voorzieningen];

    public List<Logregel> Logboek { get; } = [.. Voorbeeldinstelling.Logboek];

    /// <summary>Sinds wanneer de instelling een netwerk voor examens heeft aangewezen.</summary>
    public Dictionary<string, DateTimeOffset> Aanwijzingen { get; } = Voorbeeldinstelling.Netwerken
        .Where(n => n.Aangewezen)
        .ToDictionary(n => n.Id, _ => Demotijd.Op(new(2026, 9, 1), new(9, 0)), StringComparer.Ordinal);

    public List<Netwerkverzoek> Netwerkverzoeken { get; } = [];

    public Regieboek Regie { get; } = Beginregie();

    public Atelierboek Atelier { get; } = new();

    public Beheerboek Beheer { get; } = new();

    public string NieuwExamenId() => $"c-{++_examen}";

    public string NieuweVoorzieningId() => $"v-{++_voorziening}";

    public string NieuwVerzoekId(DateOnly dag) => FormattableString.Invariant($"NV-{dag.Year}-{++_verzoek:000}");

    public string NieuwRegieId() => $"r-{++_regie}";

    public Momentopname Kopie() => new(
        [.. Examens],
        [.. Voorzieningen],
        [.. Logboek],
        new Dictionary<string, DateTimeOffset>(Aanwijzingen, StringComparer.Ordinal),
        [.. Netwerkverzoeken],
        Regie.Kopie(),
        Atelier.Kopie(),
        Beheer.Kopie(),
        Beheer.Inzicht());

    // Donderdagochtend wordt één bureaublad vervangen: de plek die Mijn examen als voorbeeldstudent volgt.
    private static Regieboek Beginregie()
    {
        var regie = new Regieboek();
        regie.Vervangingen.Add(new(
            "r-0",
            IncidentDonderdag.ExamenId,
            DemoMijnExamen.Plek,
            RedenCode.StudentMeldtProbleem,
            null,
            Voorbeeldinstelling.Begeleider,
            Demotijd.Op(IncidentDonderdag.Dag, new(9, 19))));
        return regie;
    }
}

/// <summary>De geheugenstaat van de voorbeeldomgeving: het rooster plus wat je er zelf aan toevoegt.</summary>
public sealed class DemoWereld
{
    private readonly Lock _slot = new();
    private readonly Wereldstaat _staat = new();

    internal Momentopname Lees()
    {
        lock (_slot)
        {
            return _staat.Kopie();
        }
    }

    internal T Wijzig<T>(Func<Wereldstaat, T> wijziging)
    {
        lock (_slot)
        {
            return wijziging(_staat);
        }
    }
}
