using System.Net;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Rise.App.Api;

namespace Rise.App.Host.Swa;

/// <summary>
/// De ene functie van de hosting: elk verzoek onder /api gaat naar de API. De host bevat geen eigen logica; de
/// vertaling staat in <see cref="HttpVertaling"/>.
/// </summary>
public sealed class ApiFunctie(RiseApi api, Gebruiker gebruiker)
{
    [Function("api")]
    public async Task<HttpResponseData> Uitvoeren(
        [HttpTrigger(AuthorizationLevel.Anonymous, "get", "post", Route = "{*pad}")] HttpRequestData verzoek,
        CancellationToken cancellationToken)
    {
        var invoer = await HttpVertaling.VerzoekAsync(
            verzoek.Method, verzoek.Url, naam => Kop(verzoek, naam), verzoek.Body, gebruiker, cancellationToken);
        var bericht = HttpVertaling.Antwoord(await api.VerwerkAsync(invoer, cancellationToken));

        var antwoord = verzoek.CreateResponse((HttpStatusCode)bericht.Status);
        foreach (var (naam, waarde) in bericht.Koppen)
        {
            antwoord.Headers.TryAddWithoutValidation(naam, waarde);
        }

        if (bericht.Inhoud is not null)
        {
            await antwoord.Body.WriteAsync(bericht.Inhoud, cancellationToken);
        }

        return antwoord;
    }

    private static string? Kop(HttpRequestData verzoek, string naam) =>
        verzoek.Headers.TryGetValues(naam, out var waarden) ? string.Join(",", waarden) : null;
}
