using Rise.App.Contracts;

namespace Rise.App.Demo;

internal sealed record Vervanging(string Id, string ExamenId, string Plek, RedenCode Reden, SubRedenCode? Subreden, string Door, DateTimeOffset Tijdstip);

internal sealed record Verlenging(
    string Id,
    string ExamenId,
    string Plek,
    int Minuten,
    RedenCode Reden,
    SubRedenCode? Subreden,
    string Door,
    DateTimeOffset Tijdstip,
    string? VoorstelId = null);

internal sealed record Verlengvoorstel(
    string Id, string ExamenId, string Plek, int Minuten, RedenCode Reden, SubRedenCode? Subreden, string Door, DateTimeOffset Tijdstip);

internal sealed record Hulp(string Id, string ExamenId, string Groep, string? Plek, DateTimeOffset Tijdstip);

internal sealed record Gezien(string HulpId, DateTimeOffset Tijdstip);

internal sealed record Besluitkeuze(string Id, BesluitOptie Optie, string Door, DateTimeOffset Tijdstip);

internal sealed record Incidentkeuze(string Id, IncidentOptie Optie, string Door, DateTimeOffset Tijdstip);

internal sealed record Zaalbericht(string BesluitId, DateTimeOffset Tijdstip);

internal sealed record Mapbevestiging(string ExamenId, string Door, DateTimeOffset Tijdstip);

internal sealed record Zoekregel(
    DateTimeOffset Tijdstip,
    string Door,
    string Plek,
    ZoekHandeling Handeling,
    RedenCode Reden,
    SubRedenCode? Subreden);

/// <summary>Wat er in de Regiekamer is gedaan; een handeling telt vanaf het moment waarop zij is gedaan.</summary>
internal sealed record RegieStaat(
    IReadOnlyList<Vervanging> Vervangingen,
    IReadOnlyList<Verlenging> Verlengingen,
    IReadOnlyList<Verlengvoorstel> Voorstellen,
    IReadOnlyList<Hulp> Hulpvragen,
    IReadOnlyList<Gezien> Gezien,
    IReadOnlyList<Besluitkeuze> Keuzes,
    IReadOnlyList<Incidentkeuze> Incidentkeuzes,
    IReadOnlyList<Zaalbericht> Zaalberichten,
    IReadOnlyList<Zoekregel> Zoeklog,
    IReadOnlyList<Mapbevestiging> Mapbevestigingen);

internal sealed class Regieboek
{
    public List<Vervanging> Vervangingen { get; } = [];

    public List<Verlenging> Verlengingen { get; } = [];

    public List<Verlengvoorstel> Voorstellen { get; } = [];

    public List<Hulp> Hulpvragen { get; } = [];

    public List<Gezien> Gezien { get; } = [];

    public List<Besluitkeuze> Keuzes { get; } = [];

    public List<Incidentkeuze> Incidentkeuzes { get; } = [];

    public List<Zaalbericht> Zaalberichten { get; } = [];

    public List<Zoekregel> Zoeklog { get; } = [];

    public List<Mapbevestiging> Mapbevestigingen { get; } = [];

    public RegieStaat Kopie() => new(
        [.. Vervangingen],
        [.. Verlengingen],
        [.. Voorstellen],
        [.. Hulpvragen],
        [.. Gezien],
        [.. Keuzes],
        [.. Incidentkeuzes],
        [.. Zaalberichten],
        [.. Zoeklog],
        [.. Mapbevestigingen]);
}
