using System.Net;
using System.Net.Http.Json;
using Microsoft.AspNetCore.Components.WebAssembly.Http;
using Rise.App.Contracts;

namespace Rise.App.Web.Services;

public enum AgendaUitkomst
{
    Ok,
    NietIngelogd,
    GeenToegang,
    GeenGegevens,
    TeVeelVerzoeken,
    Fout,
}

public sealed record AgendaVraag(DateOnly? Dag, TimeOnly Van, TimeOnly Tot, ProfielFilter Filter);

/// <param name="ServerTijd">De tijd van de server uit het antwoord, voor het verschil met de klok van de browser.</param>
public sealed record AgendaResultaat(
    AgendaUitkomst Uitkomst,
    AgendaAntwoordDto? Antwoord,
    string? Melding,
    DateTimeOffset? ServerTijd);

public interface IRiseClient
{
    Task<AgendaResultaat> AgendaAsync(AgendaVraag vraag, CancellationToken cancellationToken);

    Task<IReadOnlyList<VerwachtingDto>?> VerwachtingenAsync(CancellationToken cancellationToken);
}

/// <summary>
/// Haalt gegevens bij de API. Een antwoord 304 geeft het vorige antwoord terug, ongewijzigd: de leeftijd van
/// een waarde komt uit het bronmoment, dus een herhaalde 304 maakt een waarde nooit vers.
/// </summary>
public sealed class RiseClient(HttpClient http) : IRiseClient
{
    private readonly Dictionary<string, (string ETag, AgendaResultaat Resultaat)> _geheugen = new(StringComparer.Ordinal);

    /// <summary>Een vraag die langer duurt is mislukt: zo blijft een hangende verbinding de pagina niet vasthouden.</summary>
    public TimeSpan Tijdslimiet { get; init; } = TimeSpan.FromSeconds(10);

    public async Task<AgendaResultaat> AgendaAsync(AgendaVraag vraag, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(vraag);
        var pad = Pad(vraag);
        using var verzoek = new HttpRequestMessage(HttpMethod.Get, pad);

        // De browser mag er niet zelf een cache tussen zetten: de ETag en het bronmoment lopen alleen via deze client.
        verzoek.SetBrowserRequestCache(BrowserRequestCache.NoStore);
        if (_geheugen.TryGetValue(pad, out var bekend))
        {
            verzoek.Headers.TryAddWithoutValidation("If-None-Match", bekend.ETag);
        }

        using var tijdslimiet = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        tijdslimiet.CancelAfter(Tijdslimiet);
        var token = tijdslimiet.Token;

        try
        {
            using var antwoord = await http.SendAsync(verzoek, token);
            var serverTijd = antwoord.Headers.Date;
            switch (antwoord.StatusCode)
            {
                case HttpStatusCode.NotModified when bekend.Resultaat is not null:
                    // Een 304 zonder tijd van de server is geen nieuwe klokmeting: het oude moment zou de waarde ten onrechte vers maken.
                    return bekend.Resultaat with { ServerTijd = serverTijd };
                case HttpStatusCode.OK:
                    var inhoud = await antwoord.Content.ReadFromJsonAsync<AgendaAntwoordDto>(RiseJson.Opties, token);
                    if (inhoud is null)
                    {
                        return Fout(serverTijd);
                    }

                    var resultaat = new AgendaResultaat(AgendaUitkomst.Ok, inhoud, null, serverTijd);
                    if (antwoord.Headers.ETag is { } etag && inhoud.Bekend)
                    {
                        _geheugen[pad] = (etag.ToString(), resultaat);
                    }

                    return resultaat;
                case HttpStatusCode.Unauthorized:
                    _geheugen.Clear();
                    return Weiger(AgendaUitkomst.NietIngelogd, await Melding(antwoord, token), serverTijd);
                case HttpStatusCode.Forbidden:
                    _geheugen.Clear();
                    return Weiger(AgendaUitkomst.GeenToegang, await Melding(antwoord, token), serverTijd);
                case HttpStatusCode.ServiceUnavailable:
                    return Weiger(AgendaUitkomst.GeenGegevens, await Melding(antwoord, token), serverTijd);
                case HttpStatusCode.TooManyRequests:
                    return Weiger(AgendaUitkomst.TeVeelVerzoeken, await Melding(antwoord, token), serverTijd);
                default:
                    return Fout(serverTijd);
            }
        }
        catch (Exception ex) when (OnderbrokenDoorHetNetwerk(ex, cancellationToken))
        {
            return Fout(null);
        }
    }

    public async Task<IReadOnlyList<VerwachtingDto>?> VerwachtingenAsync(CancellationToken cancellationToken)
    {
        try
        {
            return await http.GetFromJsonAsync<List<VerwachtingDto>>("api/verwachtingen", RiseJson.Opties, cancellationToken);
        }
        catch (Exception ex) when (OnderbrokenDoorHetNetwerk(ex, cancellationToken))
        {
            return null;
        }
    }

    /// <summary>Een netwerkfout, een onleesbaar antwoord of een time-out is een fout; een annulering door de pagina zelf niet.</summary>
    private static bool OnderbrokenDoorHetNetwerk(Exception ex, CancellationToken cancellationToken) =>
        ex is HttpRequestException or System.Text.Json.JsonException or NotSupportedException ||
        (ex is OperationCanceledException && !cancellationToken.IsCancellationRequested);

    private static string Pad(AgendaVraag vraag)
    {
        var profiel = vraag.Filter switch
        {
            ProfielFilter.MetGpu => "met-gpu",
            ProfielFilter.Alles => "alles",
            _ => "zonder-gpu",
        };
        var dag = vraag.Dag is { } d ? $"dag={d:yyyy-MM-dd}&" : string.Empty;
        return $"api/agenda?{dag}van={Uri.EscapeDataString(vraag.Van.ToString("HH:mm", System.Globalization.CultureInfo.InvariantCulture))}" +
               $"&tot={Uri.EscapeDataString(vraag.Tot.ToString("HH:mm", System.Globalization.CultureInfo.InvariantCulture))}&profiel={profiel}";
    }

    private static async Task<string?> Melding(HttpResponseMessage antwoord, CancellationToken cancellationToken)
    {
        try
        {
            var melding = await antwoord.Content.ReadFromJsonAsync<MeldingTekst>(RiseJson.Opties, cancellationToken);
            return melding?.Melding;
        }
        catch (Exception ex) when (ex is System.Text.Json.JsonException or NotSupportedException)
        {
            return null;
        }
    }

    private static AgendaResultaat Weiger(AgendaUitkomst uitkomst, string? melding, DateTimeOffset? serverTijd) =>
        new(uitkomst, null, melding, serverTijd);

    private static AgendaResultaat Fout(DateTimeOffset? serverTijd) =>
        new(AgendaUitkomst.Fout, null, "De server is niet bereikbaar of gaf een onverwacht antwoord. Probeer het zo opnieuw.", serverTijd);

    private sealed record MeldingTekst(string? Melding);
}
