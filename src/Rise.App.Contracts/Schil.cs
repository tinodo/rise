namespace Rise.App.Contracts;

/// <summary>Wie de gebruiker is voor de schil: zijn rollen en de apps die daarbij horen.</summary>
/// <param name="Voorbeeld">De app toont voorbeeldgegevens: er wordt niets in Azure gedaan.</param>
/// <param name="Weergave">De woordkeuze en standaardtaal van de instelling, als die bekend zijn.</param>
public sealed record IkDto(
    string Code,
    IReadOnlyList<string> Rollen,
    IReadOnlyList<RiseApp> Apps,
    bool Voorbeeld,
    TaalWeergaveDto? Weergave = null);

public enum ZoekSoort
{
    Examen = 0,
    Groep = 1,
    Netwerk = 2,
    Plek = 3,
}

/// <param name="Pad">Het pad in de app waar de treffer staat.</param>
public sealed record ZoekTrefferDto(ZoekSoort Soort, string Naam, string Pad);

public sealed record ZoekResultaatDto(IReadOnlyList<ZoekTrefferDto> Treffers);

public sealed record NotificatieDto(string Id, DateTimeOffset Tijdstip, BerichtDto Bericht, string Pad);

public sealed record NotificatiesDto(IReadOnlyList<NotificatieDto> Notificaties);
