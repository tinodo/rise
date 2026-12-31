using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>De voorbeeldomgeving zoals elke host hem opbouwt: een wereld in het geheugen, niets in Azure.</summary>
public static class Voorbeeldomgeving
{
    /// <summary>De rollen van de voorbeeldgebruiker als er niets is ingesteld: genoeg om alle schermen te zien.</summary>
    public const string StandaardRollen = "Platformbeheerder,ApplicatieBeheerder,SecurityPrivacy,Examinator";

    public static RiseApi Api(TimeProvider tijd, ApiOpties opties)
    {
        var wereld = new DemoWereld();
        var klok = new DemoKlok(tijd);
        return new RiseApi(
            new DemoFeedBron(wereld, klok, tijd),
            tijd,
            opties,
            klok,
            new DemoRooster(wereld),
            new DemoSchil(wereld),
            new DemoCapaciteit(wereld),
            new DemoRegie(wereld),
            new DemoAtelier(wereld),
            new DemoMijnExamen(wereld),
            new DemoInzicht(wereld),
            new DemoBeheer(wereld));
    }

    /// <summary>Er is nog geen aanmelding: iedereen is dezelfde voorbeeldgebruiker met de ingestelde rollen.</summary>
    public static Gebruiker Gebruiker(IEnumerable<string> rollen) =>
        new("M-DEV00000", new HashSet<string>(rollen, StringComparer.Ordinal));

    /// <param name="rollen">Komma-gescheiden rollen. Leeg betekent <see cref="StandaardRollen"/>, "-" betekent geen rol.</param>
    public static Gebruiker Gebruiker(string? rollen)
    {
        var tekst = string.IsNullOrWhiteSpace(rollen) ? StandaardRollen : rollen.Trim();
        var namen = tekst == "-" ? [] : tekst.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (namen.FirstOrDefault(naam => !Rollen.Alle.Contains(naam, StringComparer.Ordinal)) is { } onbekend)
        {
            throw new ArgumentException($"Onbekende rol '{onbekend}'. Kies uit: {string.Join(", ", Rollen.Alle)}.", nameof(rollen));
        }

        return Gebruiker(namen.AsEnumerable());
    }
}
