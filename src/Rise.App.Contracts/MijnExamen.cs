namespace Rise.App.Contracts;

/// <summary>Wat een student op een moment ziet.</summary>
public enum StudentStand
{
    GeenExamen = 0,
    Straks = 1,
    Klaar = 2,
    Bezig = 3,
    WordtVervangen = 4,
    Voorbij = 5,
}

/// <summary>Het eigen examen van een student: geen namen van anderen, geen techniek en geen foutcodes.</summary>
public sealed record MijnExamenDto(
    DateTimeOffset Berekend,
    StudentStand Stand,
    string? ExamenNaam,
    DateOnly? Dag,
    TimeOnly? Start,
    TimeOnly? Einde,
    string? Plek,
    string? Groep,
    string? VerbindLink,
    bool WerkBevestigd,
    DuurDto? NieuwePlek,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);
