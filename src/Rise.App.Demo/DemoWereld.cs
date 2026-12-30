namespace Rise.App.Demo;

/// <summary>Een vaste kopie van de wereld, zodat een verzoek overal hetzelfde ziet.</summary>
internal sealed record Momentopname(
    IReadOnlyList<Examen> Examens,
    IReadOnlyList<Voorziening> Voorzieningen,
    IReadOnlyList<Logregel> Logboek);

/// <summary>De wereld zelf; alleen aanpassen binnen <see cref="DemoWereld.Wijzig{T}"/>.</summary>
internal sealed class Wereldstaat
{
    private int _examen;
    private int _voorziening = Voorbeeldinstelling.Voorzieningen.Count;

    public List<Examen> Examens { get; } = [.. Voorbeeldinstelling.Examens];

    public List<Voorziening> Voorzieningen { get; } = [.. Voorbeeldinstelling.Voorzieningen];

    public List<Logregel> Logboek { get; } = [.. Voorbeeldinstelling.Logboek];

    public string NieuwExamenId() => $"c-{++_examen}";

    public string NieuweVoorzieningId() => $"v-{++_voorziening}";

    public Momentopname Kopie() => new([.. Examens], [.. Voorzieningen], [.. Logboek]);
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
