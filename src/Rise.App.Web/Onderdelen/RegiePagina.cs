using Microsoft.AspNetCore.Components;
using Rise.App.Contracts;

namespace Rise.App.Web.Onderdelen;

/// <summary>
/// De basis van een scherm van de Regiekamer. De tijd komt van de server en loopt tussen twee antwoorden door, zodat
/// een scherm dat niet meer ververst vanzelf "Onbekend" toont.
/// </summary>
public abstract class RegiePagina<TGegevens> : RisePagina<TGegevens>
    where TGegevens : class
{
    private DateTimeOffset _serverNu;
    private DateTimeOffset _ontvangen;

    [Inject]
    private TimeProvider Tijdbron { get; set; } = default!;

    protected DateTimeOffset Nu => _serverNu == default ? Tijdbron.GetUtcNow() : _serverNu + (Tijdbron.GetUtcNow() - _ontvangen);

    protected override void Geladen()
    {
        if (Bron.Nu is { } nu)
        {
            _serverNu = nu;
            _ontvangen = Tijdbron.GetUtcNow();
        }
    }

    protected bool Mag(IReadOnlyList<string> rollen) => Gebruiker.Mag(rollen);

    protected Task<UitkomstDto?> VervangPlekAsync(string examen, string plek, GekozenReden reden) =>
        DoeAsync("api/regie/plek/vervangen", new VervangOpdrachtDto(examen, plek, reden.Code.GetValueOrDefault(), reden.Subcode));

    /// <summary>Hoe lang een vervanging duurt; zonder metingen is het een raming.</summary>
    protected string Vervangtijd(DuurDto duur) => duur.Pogingen > 0
        ? T["Regie_Vervangtijd", duur.MinMinuten, duur.MaxMinuten, duur.Pogingen]
        : T["Regie_VervangtijdRaming", duur.MinMinuten, duur.MaxMinuten];

    protected static string Adres(string pad, params (string Naam, string? Waarde)[] vragen)
    {
        var delen = vragen
            .Where(v => !string.IsNullOrEmpty(v.Waarde))
            .Select(v => $"{v.Naam}={Uri.EscapeDataString(v.Waarde!)}")
            .ToList();
        return delen.Count == 0 ? pad : $"{pad}?{string.Join('&', delen)}";
    }
}
