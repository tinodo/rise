using System.Globalization;

namespace Rise.App.Web.Services;

/// <summary>
/// Het moment waarop de pagina's kijken. Alleen bij voorbeeldgegevens kan de gebruiker een ander moment kiezen
/// (tijdreizen); die keuze gaat als <c>op</c> mee met elke vraag. Zonder keuze geldt de klok van de server.
/// </summary>
public sealed class Tijdkeuze
{
    public DateTimeOffset? Moment { get; private set; }

    public event Action? Gewijzigd;

    public void Kies(DateTimeOffset? moment)
    {
        if (Moment == moment)
        {
            return;
        }

        Moment = moment;
        Gewijzigd?.Invoke();
    }

    /// <summary>Het pad met het gekozen moment erachter, of het pad zelf als er niets is gekozen.</summary>
    public string Toevoegen(string pad)
    {
        ArgumentNullException.ThrowIfNull(pad);
        if (Moment is not { } moment)
        {
            return pad;
        }

        var waarde = Uri.EscapeDataString(moment.ToString("yyyy-MM-ddTHH:mm:sszzz", CultureInfo.InvariantCulture));
        return pad + (pad.Contains('?', StringComparison.Ordinal) ? "&" : "?") + "op=" + waarde;
    }
}
