using System.Globalization;
using System.Net;
using System.Net.Http.Json;
using Microsoft.AspNetCore.Components.WebAssembly.Http;
using Rise.App.Contracts;

namespace Rise.App.Web.Services;

public enum LeesUitkomst
{
    Ok,
    NietIngelogd,
    GeenToegang,
    NietGevonden,
    GeenGegevens,
    TeVeelVerzoeken,

    /// <summary>De server weigerde een opdracht; de melding zegt waarom.</summary>
    Geweigerd,

    Fout,

    /// <summary>De pagina zelf faalde, zonder antwoord van de server.</summary>
    Onverwacht,
}

/// <param name="Melding">Waarom de server weigerde, als de server dat zegt.</param>
/// <param name="ServerTijd">Het moment waarop de server rekende.</param>
public sealed record Antwoord<T>(LeesUitkomst Uitkomst, T? Waarde, MeldingDto? Melding, DateTimeOffset? ServerTijd)
    where T : class;

/// <summary>De ene weg van de pagina's naar de API.</summary>
public interface IRiseGegevens
{
    /// <summary>Het moment van de server bij het laatste antwoord.</summary>
    DateTimeOffset? Nu { get; }

    event Action? NuGewijzigd;

    Task<Antwoord<T>> LeesAsync<T>(string pad, CancellationToken cancellationToken)
        where T : class;

    /// <summary>Stuurt een opdracht en leest het antwoord.</summary>
    Task<Antwoord<T>> DoeAsync<T>(string pad, object opdracht, CancellationToken cancellationToken)
        where T : class;
}

/// <summary>
/// Haalt gegevens bij de API en stuurt opdrachten. Een antwoord 304 geeft de vorige waarde terug. De tijd komt uit de
/// kop <c>X-Rise-Nu</c>: het moment waarop de server rekende, ook bij tijdreizen.
/// </summary>
public sealed class RiseGegevens : IRiseGegevens
{
    private const string NuKop = "X-Rise-Nu";
    private const string TijdNotatie = "yyyy-MM-ddTHH:mm:sszzz";

    private readonly HttpClient _http;
    private readonly Tijdkeuze _tijdkeuze;
    private readonly Dictionary<string, (string ETag, object Waarde)> _geheugen = new(StringComparer.Ordinal);

    public RiseGegevens(HttpClient http, Tijdkeuze tijdkeuze)
    {
        ArgumentNullException.ThrowIfNull(http);
        ArgumentNullException.ThrowIfNull(tijdkeuze);
        _http = http;
        _tijdkeuze = tijdkeuze;
        tijdkeuze.Gewijzigd += _geheugen.Clear;
    }

    /// <summary>Een vraag die langer duurt is mislukt: zo blijft een hangende verbinding de pagina niet vasthouden.</summary>
    public TimeSpan Tijdslimiet { get; init; } = TimeSpan.FromSeconds(10);

    public DateTimeOffset? Nu { get; private set; }

    public event Action? NuGewijzigd;

    public Task<Antwoord<T>> LeesAsync<T>(string pad, CancellationToken cancellationToken)
        where T : class
    {
        var volledig = _tijdkeuze.Toevoegen(pad);
        var verzoek = new HttpRequestMessage(HttpMethod.Get, volledig);
        if (_geheugen.TryGetValue(volledig, out var bekend) && bekend.Waarde is T)
        {
            verzoek.Headers.TryAddWithoutValidation("If-None-Match", bekend.ETag);
        }

        return VerstuurAsync<T>(verzoek, volledig, cancellationToken);
    }

    public Task<Antwoord<T>> DoeAsync<T>(string pad, object opdracht, CancellationToken cancellationToken)
        where T : class
    {
        ArgumentNullException.ThrowIfNull(opdracht);
        var volledig = _tijdkeuze.Toevoegen(pad);
        var verzoek = new HttpRequestMessage(HttpMethod.Post, volledig)
        {
            Content = JsonContent.Create(opdracht, opdracht.GetType(), options: RiseJson.Opties),
        };
        verzoek.Headers.Add("X-Rise", "1");
        return VerstuurAsync<T>(verzoek, volledig, cancellationToken);
    }

    private async Task<Antwoord<T>> VerstuurAsync<T>(HttpRequestMessage verzoek, string pad, CancellationToken cancellationToken)
        where T : class
    {
        using (verzoek)
        {
            // De browser mag er niet zelf een cache tussen zetten: de ETag loopt alleen via deze klasse.
            verzoek.SetBrowserRequestCache(BrowserRequestCache.NoStore);
            using var tijdslimiet = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            tijdslimiet.CancelAfter(Tijdslimiet);
            var token = tijdslimiet.Token;

            try
            {
                using var antwoord = await _http.SendAsync(verzoek, token);
                var nu = ServerNu(antwoord);
                switch (antwoord.StatusCode)
                {
                    case HttpStatusCode.OK:
                        var waarde = await antwoord.Content.ReadFromJsonAsync<T>(RiseJson.Opties, token);
                        if (waarde is null)
                        {
                            return new(LeesUitkomst.Fout, null, null, nu);
                        }

                        if (verzoek.Method == HttpMethod.Get && antwoord.Headers.ETag is { } etag)
                        {
                            _geheugen[pad] = (etag.ToString(), waarde);
                        }

                        return new(LeesUitkomst.Ok, waarde, null, nu);
                    case HttpStatusCode.NotModified when _geheugen.TryGetValue(pad, out var bekend) && bekend.Waarde is T oud:
                        return new(LeesUitkomst.Ok, oud, null, nu);
                    case HttpStatusCode.Unauthorized:
                        _geheugen.Clear();
                        return new(LeesUitkomst.NietIngelogd, null, null, nu);
                    case HttpStatusCode.Forbidden:
                        _geheugen.Clear();
                        return new(LeesUitkomst.GeenToegang, null, await MeldingAsync(antwoord, token), nu);
                    case HttpStatusCode.NotFound:
                        return new(LeesUitkomst.NietGevonden, null, await MeldingAsync(antwoord, token), nu);
                    case HttpStatusCode.Conflict:
                        return new(LeesUitkomst.Geweigerd, null, await MeldingAsync(antwoord, token), nu);
                    case HttpStatusCode.ServiceUnavailable:
                        return new(LeesUitkomst.GeenGegevens, null, null, nu);
                    case HttpStatusCode.TooManyRequests:
                        return new(LeesUitkomst.TeVeelVerzoeken, null, null, nu);
                    default:
                        return new(LeesUitkomst.Fout, null, await MeldingAsync(antwoord, token), nu);
                }
            }
            catch (Exception ex) when (OnderbrokenDoorHetNetwerk(ex, cancellationToken))
            {
                return new(LeesUitkomst.Fout, null, null, null);
            }
        }
    }

    private DateTimeOffset? ServerNu(HttpResponseMessage antwoord)
    {
        if (antwoord.Headers.TryGetValues(NuKop, out var waarden)
            && DateTimeOffset.TryParseExact(waarden.FirstOrDefault(), TijdNotatie, CultureInfo.InvariantCulture, DateTimeStyles.None, out var nu))
        {
            Nu = nu;
            NuGewijzigd?.Invoke();
            return nu;
        }

        return null;
    }

    // Een foutantwoord heeft vaak een melding, maar niet altijd (een proxy of een lege 404).
    private static async Task<MeldingDto?> MeldingAsync(HttpResponseMessage antwoord, CancellationToken cancellationToken)
    {
        try
        {
            return await antwoord.Content.ReadFromJsonAsync<MeldingDto>(RiseJson.Opties, cancellationToken);
        }
        catch (Exception ex) when (ex is System.Text.Json.JsonException or NotSupportedException)
        {
            return null;
        }
    }

    /// <summary>Een netwerkfout, een onleesbaar antwoord of een time-out is een fout; een annulering door de pagina zelf niet.</summary>
    private static bool OnderbrokenDoorHetNetwerk(Exception ex, CancellationToken cancellationToken) =>
        ex is HttpRequestException or System.Text.Json.JsonException or NotSupportedException ||
        (ex is OperationCanceledException && !cancellationToken.IsCancellationRequested);
}
