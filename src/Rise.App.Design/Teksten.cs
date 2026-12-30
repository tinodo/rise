using System.Globalization;
using System.Resources;

namespace Rise.App.Design;

/// <summary>
/// De teksten van de app in de gekozen taal. Elke tekst staat in een taalbestand (<c>Resources\Teksten_nl.resx</c> en
/// <c>Resources\Teksten_en.resx</c>) onder een sleutel; een tekst met een getal, tijd of naam krijgt die als argument,
/// al opgemaakt met <see cref="Opmaak"/>.
/// </summary>
public interface ITeksten
{
    Taal Taal { get; }

    Opmaak Opmaak { get; }

    /// <summary>De tekst bij een sleutel. Een ontbrekende sleutel geeft de sleutel zelf, zodat de fout zichtbaar is.</summary>
    string this[string sleutel] { get; }

    /// <summary>De tekst bij een sleutel met argumenten op de plaatsen {0}, {1}, ...</summary>
    string this[string sleutel, params object?[] argumenten] { get; }

    /// <summary>Het woord bij een waarde van een enum: de sleutel is de naam van het type, een streepje onder en de waarde.</summary>
    string Woord<TEnum>(TEnum waarde)
        where TEnum : struct, Enum;

    /// <summary>Als <see cref="Woord{TEnum}(TEnum)"/>, met argumenten.</summary>
    string Woord<TEnum>(TEnum waarde, params object?[] argumenten)
        where TEnum : struct, Enum;

    /// <summary>Een opsomming in gewone woorden: "a", "a en b", "a, b en c".</summary>
    string Lijst(IEnumerable<string> delen);
}

public sealed class Teksten(TaalKeuze keuze, Woordkeuze? woorden = null) : ITeksten
{
    // De talen staan als aparte taalbestanden in dit assembly, niet als satellietassembly's: zo hangt de taal niet af
    // van cultuurgegevens of van welke bestanden de browser bij het starten ophaalt.
    private static readonly ResourceManager Nederlands = new("Rise.App.Design.Resources.Teksten_nl", typeof(Teksten).Assembly);
    private static readonly ResourceManager Engels = new("Rise.App.Design.Resources.Teksten_en", typeof(Teksten).Assembly);

    private readonly Opmaak _nl = new(Taal.Nl);
    private readonly Opmaak _en = new(Taal.En);

    public Taal Taal => keuze.Huidig;

    public Opmaak Opmaak => Taal == Taal.En ? _en : _nl;

    public string this[string sleutel] => Zoek(sleutel);

    public string this[string sleutel, params object?[] argumenten] =>
        string.Format(CultureInfo.InvariantCulture, Zoek(sleutel), argumenten);

    public string Woord<TEnum>(TEnum waarde)
        where TEnum : struct, Enum =>
        Zoek(Sleutel(waarde));

    public string Woord<TEnum>(TEnum waarde, params object?[] argumenten)
        where TEnum : struct, Enum =>
        string.Format(CultureInfo.InvariantCulture, Zoek(Sleutel(waarde)), argumenten);

    public string Lijst(IEnumerable<string> delen)
    {
        ArgumentNullException.ThrowIfNull(delen);
        var lijst = delen.ToList();
        return lijst.Count switch
        {
            0 => string.Empty,
            1 => lijst[0],
            _ => string.Join(Zoek("Lijst_Scheiding"), lijst.Take(lijst.Count - 1)) + Zoek("Lijst_Laatste") + lijst[^1],
        };
    }

    /// <summary>De sleutel van een enumwaarde; de tests lopen langs alle waarden van de enums in de contracten.</summary>
    public static string Sleutel<TEnum>(TEnum waarde)
        where TEnum : struct, Enum =>
        string.Create(CultureInfo.InvariantCulture, $"{typeof(TEnum).Name}_{waarde}");

    private string Zoek(string sleutel)
    {
        var tekst = (Taal == Taal.En ? Engels : Nederlands).GetString(sleutel, CultureInfo.InvariantCulture)
            ?? Nederlands.GetString(sleutel, CultureInfo.InvariantCulture)
            ?? sleutel;

        // Op de pagina waar je de woorden kiest, moeten de keuzes zelf de gewone woorden houden.
        var keuzeTekst = sleutel.StartsWith("GroepWoord_", StringComparison.Ordinal)
            || sleutel.StartsWith("PlekWoord_", StringComparison.Ordinal)
            || sleutel.StartsWith("Weergave_", StringComparison.Ordinal);
        return woorden is null || keuzeTekst ? tekst : woorden.Pas(tekst, Taal);
    }
}
