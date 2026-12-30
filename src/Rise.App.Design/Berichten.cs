using Rise.App.Contracts;

namespace Rise.App.Design;

/// <summary>Maakt van een bericht uit de contracten een zin in de taal van de gebruiker.</summary>
public static class Berichten
{
    /// <summary>De zin bij <c>BerichtSoort_Waarde</c>, met de waarden van het bericht al opgemaakt.</summary>
    public static string Bericht(this ITeksten teksten, BerichtDto bericht)
    {
        ArgumentNullException.ThrowIfNull(teksten);
        ArgumentNullException.ThrowIfNull(bericht);
        object?[] argumenten = [.. bericht.Argumenten.Select(a => Waarde(teksten.Opmaak, a))];
        return teksten.Woord(bericht.Soort, argumenten);
    }

    private static string Waarde(Opmaak opmaak, Argument argument) => argument switch
    {
        { Naam: { } naam } => naam,
        { Aantal: { } aantal } => opmaak.Aantal(aantal),
        { Kans: { } kans } => opmaak.Procent(kans),
        { Getal: { } getal } => opmaak.Getal(getal, 1),
        { Euro: { } euro } => opmaak.Euro(euro),
        { Dag: { } dag } => opmaak.Datum(dag),
        { Tijd: { } tijd } => opmaak.Tijd(tijd),
        { Moment: { } moment } => opmaak.TijdKort(moment),
        _ => string.Empty,
    };
}
