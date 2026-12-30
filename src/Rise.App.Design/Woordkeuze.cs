using System.Globalization;
using System.Text.RegularExpressions;
using Rise.App.Contracts;

namespace Rise.App.Design;

/// <summary>
/// De woorden van de instelling voor "groep" en "plek" (Beheer, Taal en weergave). De taalbestanden gebruiken de gewone
/// woorden; hier worden ze als heel woord vervangen, met behoud van de hoofdletter. Gegevens zoals examennamen komen
/// pas daarna in de zin en veranderen dus niet mee.
/// </summary>
public sealed partial class Woordkeuze
{
    public GroepWoord Groep { get; private set; } = GroepWoord.Groep;

    public PlekWoord Plek { get; private set; } = PlekWoord.Plek;

    public void Zet(GroepWoord groep, PlekWoord plek) => (Groep, Plek) = (groep, plek);

    public string Pas(string tekst, Taal taal)
    {
        ArgumentNullException.ThrowIfNull(tekst);
        if (Groep == GroepWoord.Groep && Plek == PlekWoord.Plek)
        {
            return tekst;
        }

        return taal == Taal.En
            ? Engels().Replace(tekst, m => MetHoofdletter(m.Value, Engels(m.Value.ToLowerInvariant())))
            : Nederlands().Replace(tekst, m => MetHoofdletter(m.Value, Nederlands(m.Value.ToLowerInvariant())));
    }

    private string Nederlands(string woord)
    {
        var (groep, groepen) = Groep switch
        {
            GroepWoord.Zaal => ("zaal", "zalen"),
            GroepWoord.Klas => ("klas", "klassen"),
            _ => ("groep", "groepen"),
        };
        var (plek, plekken) = Plek switch
        {
            PlekWoord.Stoel => ("stoel", "stoelen"),
            PlekWoord.Werkplek => ("werkplek", "werkplekken"),
            _ => ("plek", "plekken"),
        };
        return woord switch
        {
            "groep" => groep,
            "groepen" => groepen,
            "plek" => plek,
            "plekken" => plekken,
            "plekcode" => plek + "code",
            "plekcodes" => plek + "codes",
            "reserveplek" => "reserve" + plek,
            "reserveplekken" => "reserve" + plekken,
            _ => woord,
        };
    }

    private string Engels(string woord)
    {
        var (groep, groepen) = Groep switch
        {
            GroepWoord.Zaal => ("room", "rooms"),
            GroepWoord.Klas => ("class", "classes"),
            _ => ("group", "groups"),
        };
        var (plek, plekken) = Plek switch
        {
            PlekWoord.Stoel => ("place", "places"),
            PlekWoord.Werkplek => ("desk", "desks"),
            _ => ("seat", "seats"),
        };
        return woord switch
        {
            "group" => groep,
            "groups" => groepen,
            "seat" => plek,
            "seats" => plekken,
            _ => woord,
        };
    }

    private static string MetHoofdletter(string gevonden, string nieuw) =>
        char.IsUpper(gevonden[0]) ? char.ToUpper(nieuw[0], CultureInfo.InvariantCulture) + nieuw[1..] : nieuw;

    [GeneratedRegex(@"\b(?:reserveplekken|reserveplek|plekcodes|plekcode|plekken|plek|groepen|groep)\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Nederlands();

    [GeneratedRegex(@"\b(?:groups|group|seats|seat)\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Engels();
}
