using System.Text.Json.Serialization;

namespace Rise.App.Contracts;

/// <summary>
/// Een waarde in een bericht; precies een veld is gevuld. De app maakt hem op in de taal van de gebruiker.
/// Namen (netwerk, examen, licentie) zijn gegevens van de instelling en worden niet vertaald.
/// </summary>
public sealed record Argument
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Naam { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? Aantal { get; init; }

    /// <summary>Een kans of aandeel tussen 0 en 1; de app toont het als percentage.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? Kans { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? Getal { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public decimal? Euro { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public DateOnly? Dag { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public TimeOnly? Tijd { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public DateTimeOffset? Moment { get; init; }

    public static implicit operator Argument(string naam) => new() { Naam = naam };

    public static implicit operator Argument(int aantal) => new() { Aantal = aantal };

    public static implicit operator Argument(decimal euro) => new() { Euro = euro };

    public static implicit operator Argument(DateOnly dag) => new() { Dag = dag };

    public static implicit operator Argument(TimeOnly tijd) => new() { Tijd = tijd };

    public static implicit operator Argument(DateTimeOffset moment) => new() { Moment = moment };

    public static Argument Procent(double kans) => new() { Kans = kans };

    public static Argument Decimaal(double getal) => new() { Getal = getal };
}

/// <summary>Een bericht als code met waarden: de app kiest de woorden (sleutel <c>BerichtSoort_Waarde</c>).</summary>
public sealed record BerichtDto(BerichtSoort Soort, IReadOnlyList<Argument> Argumenten)
{
    public static BerichtDto Van(BerichtSoort soort, params Argument[] argumenten) => new(soort, argumenten);
}
