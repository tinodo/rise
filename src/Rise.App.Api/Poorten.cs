using Rise.App.Contracts;

namespace Rise.App.Api;

/// <summary>
/// Het moment waarop de schermen worden berekend. In productie de systeemklok; de voorbeeldomgeving heeft een eigen
/// moment, en een verzoek mag daar een ander moment vragen (de tijdschuif).
/// </summary>
public interface IPlanningsklok
{
    DateTimeOffset Nu(DateTimeOffset? gevraagd);
}

public sealed class SysteemKlok(TimeProvider tijd) : IPlanningsklok
{
    public DateTimeOffset Nu(DateTimeOffset? gevraagd) => tijd.GetUtcNow();
}

/// <summary>Het resultaat van een opdracht: gedaan, geweigerd door een regel, of het onderwerp bestaat niet.</summary>
public sealed record OpdrachtResultaat(UitkomstDto? Gedaan, BerichtDto? Geweigerd, string? Veld = null)
{
    public static OpdrachtResultaat Klaar(BerichtDto bericht, string? id = null) => new(new UitkomstDto(bericht, id), null);

    public static OpdrachtResultaat Weiger(BerichtDto regel, string? veld = null) => new(null, regel, veld);

    public static readonly OpdrachtResultaat NietGevonden = new(null, null);
}

/// <summary>De gegevens en opdrachten van de app Rooster. Elke methode krijgt het moment waarop wordt gekeken.</summary>
public interface IRoosterBron
{
    ValueTask<RoosterOverzichtDto> OverzichtAsync(int? week, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<ExamenDetailDto?> ExamenAsync(string id, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RoosterKeuzesDto> KeuzesAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<SchattingDto?> SchattingAsync(NieuwExamenDto examen, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<WatAlsDto?> WatAlsAsync(string examenId, int minuten, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<VoorzieningenDto> VoorzieningenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<ImportVoorbeeldDto> ImportVoorbeeldAsync(string tekst, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> MaakExamenAsync(NieuwExamenDto examen, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> ImporteerAsync(ImportOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VoegVoorzieningToeAsync(NieuweVoorzieningDto voorziening, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VoerActieUitAsync(RoosterActieDto actie, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>Zoeken en meldingen voor de balk bovenin.</summary>
public interface ISchilBron
{
    ValueTask<IReadOnlyList<ZoekTrefferDto>> ZoekAsync(string vraag, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<IReadOnlyList<NotificatieDto>> NotificatiesAsync(DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>Netwerken en quotum van de app Capaciteit. RISE maakt of wijzigt zelf geen netwerken en dient geen quotum in.</summary>
public interface ICapaciteitBron
{
    ValueTask<NetwerkenDto> NetwerkenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<NetwerkverzoekDto?> VerzoekAsync(string id, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<QuotumDto> QuotumAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> WijsAanAsync(NetwerkOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> MaakVerzoekAsync(NetwerkOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}
