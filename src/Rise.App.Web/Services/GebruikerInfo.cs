using Rise.App.Contracts;
using Rise.App.Design;

namespace Rise.App.Web.Services;

/// <summary>Wie er is aangemeld: de rollen, de apps die daarbij horen en of de gegevens voorbeeldgegevens zijn.</summary>
public sealed class GebruikerInfo(IRiseGegevens gegevens, Woordkeuze? woorden = null)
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
            PasWoorden(ik.Weergave);
            Gewijzigd?.Invoke();
        }

        return Ik;
    }

    /// <summary>Na een gewijzigde weergave: de nieuwe woorden gelden meteen.</summary>
    public void ZetWeergave(TaalWeergaveDto weergave)
    {
        PasWoorden(weergave);
        if (Ik is { } ik)
        {
            Ik = ik with { Weergave = weergave };
        }

        Gewijzigd?.Invoke();
    }

    /// <summary>Heeft de gebruiker een van deze rollen? Alleen voor het tonen van knoppen: de API handhaaft zelf.</summary>
    public bool Mag(IReadOnlyList<string> rollen)
    {
        ArgumentNullException.ThrowIfNull(rollen);
        return Ik is { } ik && ik.Rollen.Any(rollen.Contains);
    }

    private void PasWoorden(TaalWeergaveDto? weergave)
    {
        if (weergave is not null)
        {
            woorden?.Zet(weergave.Groep, weergave.Plek);
        }
    }
}
