using Microsoft.JSInterop;
using Rise.App.Design;

namespace Rise.App.Web.Services;

public static class TaalStart
{
    /// <summary>
    /// Bepaalt de taal van de pagina en zet het lang-attribuut. Een geldige <c>?taal=nl</c> of <c>?taal=en</c> in het adres
    /// gaat voor (zo kan de keuze ook als de opslag van de browser geblokkeerd is), dan de keuze in de opslag. Staat er
    /// niets of is de opslag niet te gebruiken, dan geldt de standaardtaal van de instelling, en anders Nederlands.
    /// </summary>
    public static async Task ZetAsync(IJSRuntime js, TaalKeuze keuze, string? adres = null, Taal standaard = Taal.Nl)
    {
        ArgumentNullException.ThrowIfNull(js);
        ArgumentNullException.ThrowIfNull(keuze);

        if (UitAdres(adres) is { } uitAdres)
        {
            keuze.Huidig = uitAdres;
        }
        else
        {
            try
            {
                var opgeslagen = await js.InvokeAsync<string?>("localStorage.getItem", TaalKeuze.OpslagSleutel);
                keuze.Huidig = string.IsNullOrWhiteSpace(opgeslagen) ? standaard : TaalCodes.Uit(opgeslagen);
            }
            catch (JSException)
            {
                keuze.Huidig = standaard;
            }
        }

        try
        {
            await js.InvokeVoidAsync("document.documentElement.setAttribute", "lang", keuze.Huidig.Code());
        }
        catch (JSException)
        {
            // Zonder dit attribuut blijft de pagina op de taal van index.html staan; er valt niets te herstellen.
        }
    }

    /// <summary>De taal uit <c>?taal=</c> in een adres. Alleen nl en en (ook met een regio, zoals en-GB) tellen; al het andere is geen keuze.</summary>
    public static Taal? UitAdres(string? adres)
    {
        if (!Uri.TryCreate(adres, UriKind.Absolute, out var uri))
        {
            return null;
        }

        foreach (var deel in uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            var gelijk = deel.IndexOf('=', StringComparison.Ordinal);
            if (gelijk <= 0 || !string.Equals(Uri.UnescapeDataString(deel[..gelijk]), TaalKeuze.AdresSleutel, StringComparison.Ordinal))
            {
                continue;
            }

            var hoofdtaal = Uri.UnescapeDataString(deel[(gelijk + 1)..]).Trim().Split('-')[0];
            if (string.Equals(hoofdtaal, "nl", StringComparison.OrdinalIgnoreCase))
            {
                return Taal.Nl;
            }

            if (string.Equals(hoofdtaal, "en", StringComparison.OrdinalIgnoreCase))
            {
                return Taal.En;
            }
        }

        return null;
    }
}
