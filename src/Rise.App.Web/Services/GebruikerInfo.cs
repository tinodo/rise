using Rise.App.Contracts;

namespace Rise.App.Web.Services;

/// <summary>Wie er is aangemeld: de rollen, de apps die daarbij horen en of de gegevens voorbeeldgegevens zijn.</summary>
public sealed class GebruikerInfo(IRiseGegevens gegevens)
{
    private Task<Antwoord<IkDto>>? _bezig;

    public IkDto? Ik { get; private set; }

    public event Action? Gewijzigd;

    /// <summary>Haalt de gebruiker één keer op; lukt dat niet, dan probeert de volgende vraag het opnieuw.</summary>
    public async Task<IkDto?> LaadAsync()
    {
        if (Ik is not null)
        {
            return Ik;
        }

        var bezig = _bezig ??= gegevens.LeesAsync<IkDto>("api/ik", CancellationToken.None);
        var antwoord = await bezig;
        if (ReferenceEquals(_bezig, bezig))
        {
            _bezig = null;
        }

        if (Ik is null && antwoord is { Uitkomst: LeesUitkomst.Ok, Waarde: { } ik })
        {
            Ik = ik;
            Gewijzigd?.Invoke();
        }

        return Ik;
    }

    /// <summary>Heeft de gebruiker een van deze rollen? Alleen voor het tonen van knoppen: de API handhaaft zelf.</summary>
    public bool Mag(IReadOnlyList<string> rollen)
    {
        ArgumentNullException.ThrowIfNull(rollen);
        return Ik is { } ik && ik.Rollen.Any(rollen.Contains);
    }
}
