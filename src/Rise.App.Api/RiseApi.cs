using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using Rise.App.Contracts;
using Rise.App.Domain;

namespace Rise.App.Api;

public interface IEngineFeedBron
{
    /// <summary>De laatste feed van de engine, of null als er geen bron of geen gegevens zijn.</summary>
    ValueTask<EngineFeed?> LeesAsync(CancellationToken cancellationToken);
}

public sealed record ApiOpties
{
    /// <summary>Ouder dan dit is Onbekend (StaleSeconds uit het technisch ontwerp).</summary>
    public int StaleSeconden { get; init; } = 120;

    public int ToegestaneSchemaVersie { get; init; } = 1;

    public TimeOnly StandaardVan { get; init; } = new(9, 0);

    public TimeOnly StandaardTot { get; init; } = new(12, 0);

    public int VerzoekenPerMinuut { get; init; } = 120;
}

/// <summary>
/// De eindpunten als gewone C#: geen host, geen Azure. Elke host (Functions, ontwikkeling) roept deze
/// methoden aan. Volgorde per aanroep: snelheidsbegrenzing, beleid, dan pas de gegevens.
/// </summary>
public sealed class RiseApi
{
    private readonly IEngineFeedBron _bron;
    private readonly TimeProvider _tijd;
    private readonly ApiOpties _opties;
    private readonly SnelheidsBegrenzer _begrenzer;

    public RiseApi(IEngineFeedBron bron, TimeProvider tijd, ApiOpties opties)
    {
        _bron = bron;
        _tijd = tijd;
        _opties = opties;
        _begrenzer = new SnelheidsBegrenzer(opties.VerzoekenPerMinuut, TimeSpan.FromMinutes(1), tijd);
    }

    public ValueTask<ApiAntwoord> AgendaAsync(ApiVerzoek verzoek, CancellationToken cancellationToken) =>
        Beveiligd(Beleid.CapaciteitLezen, verzoek, () => Agenda(verzoek, cancellationToken));

    public ValueTask<ApiAntwoord> VerwachtingenAsync(ApiVerzoek verzoek, CancellationToken cancellationToken) =>
        Beveiligd(Beleid.CapaciteitLezen, verzoek, () => Verwachtingen(verzoek, cancellationToken));

    public ValueTask<ApiAntwoord> GezondheidAsync(ApiVerzoek verzoek, CancellationToken cancellationToken) =>
        Beveiligd(Beleid.Open, verzoek, () => Gezondheid(cancellationToken));

    private async ValueTask<ApiAntwoord> Beveiligd(
        Beleid beleid,
        ApiVerzoek verzoek,
        Func<ValueTask<ApiAntwoord>> uitvoeren)
    {
        if (_begrenzer.WachtSeconden(verzoek.ClientSleutel) is { } wacht)
        {
            return ApiAntwoord.Fout(
                429,
                "Te veel verzoeken. Probeer het over een paar seconden opnieuw.",
                new Dictionary<string, string> { ["Retry-After"] = wacht.ToString(CultureInfo.InvariantCulture) });
        }

        var uitkomst = beleid.Toets(verzoek.Gebruiker);
        return uitkomst == BeleidUitkomst.Toegestaan ? await uitvoeren() : Beleid.Weiger(uitkomst);
    }

    private async ValueTask<ApiAntwoord> Agenda(ApiVerzoek verzoek, CancellationToken cancellationToken)
    {
        var feed = await _bron.LeesAsync(cancellationToken);
        if (feed is null)
        {
            return ApiAntwoord.Fout(503, "Er zijn geen gegevens van de engine beschikbaar.");
        }

        if (feed.SchemaVersion != _opties.ToegestaneSchemaVersie)
        {
            // Een onbekende schemaversie geeft Onbekend en geen getal: liever niets dan een verkeerd getal.
            return ApiAntwoord.Ok(new AgendaAntwoordDto(false, $"De schemaversie van de engine ({feed.SchemaVersion}) is niet bekend.", null));
        }

        if (!TryVraag(verzoek, feed, out var vraag))
        {
            return ApiAntwoord.Fout(400, "De vraag klopt niet: controleer de dag, de tijden (in hele uren) en het profiel.");
        }

        // De ETag volgt de inhoud van het antwoord, niet alleen het bronmoment: een andere inhoud met hetzelfde
        // bronmoment (of een andere versie van de rekenkern) mag nooit een 304 geven.
        var agenda = AgendaBerekening.Bereken(feed, vraag.Dag, vraag.Van, vraag.Tot, vraag.Filter);
        var inhoud = new AgendaAntwoordDto(true, null, agenda);
        var etag = ETag(inhoud);
        return string.Equals(verzoek.IfNoneMatch, etag, StringComparison.Ordinal)
            ? ApiAntwoord.NietGewijzigd(etag)
            : ApiAntwoord.Ok(inhoud, etag);
    }

    private static string ETag(object inhoud)
    {
        var hash = SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(inhoud, RiseJson.Opties));
        return $"W/\"{Convert.ToHexString(hash.AsSpan(0, 12)).ToLowerInvariant()}\"";
    }

    private async ValueTask<ApiAntwoord> Verwachtingen(ApiVerzoek verzoek, CancellationToken cancellationToken)
    {
        var feed = await _bron.LeesAsync(cancellationToken);
        if (feed is null)
        {
            return ApiAntwoord.Fout(503, "Er zijn geen gegevens van de engine beschikbaar.");
        }

        if (feed.SchemaVersion != _opties.ToegestaneSchemaVersie)
        {
            return ApiAntwoord.Ok(Array.Empty<VerwachtingDto>());
        }

        var dag = verzoek.Waarde("dag") is { } tekst
            ? DateOnly.TryParseExact(tekst, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var gelezen) ? gelezen : (DateOnly?)null
            : feed.Exams.Select(e => e.Dag).DefaultIfEmpty().Min();
        if (dag is null)
        {
            return ApiAntwoord.Fout(400, "De vraag klopt niet: controleer de dag.");
        }

        var verouderd = _tijd.GetUtcNow() - feed.GeneratedAt > TimeSpan.FromSeconds(_opties.StaleSeconden);
        var lijst = feed.Exams
            .Where(e => e.Dag == dag.Value)
            .OrderBy(e => e.Start)
            .ThenBy(e => e.Naam, StringComparer.Ordinal)
            .Select(e => VerwachtingsBeoordelaar.Maak(e, verouderd))
            .ToList();
        return ApiAntwoord.Ok(lijst);
    }

    /// <summary>
    /// De gezondheid is voor iedereen te lezen en noemt daarom alleen de staat van de bron, in een paar woorden:
    /// geen schemaversie of tijdstip van de feed.
    /// </summary>
    private async ValueTask<ApiAntwoord> Gezondheid(CancellationToken cancellationToken)
    {
        var feed = await _bron.LeesAsync(cancellationToken);
        var status = feed switch
        {
            null => "geen bron",
            _ when feed.SchemaVersion != _opties.ToegestaneSchemaVersie => "onbekende schemaversie",
            _ when _tijd.GetUtcNow() - feed.GeneratedAt > TimeSpan.FromSeconds(_opties.StaleSeconden) => "verouderd",
            _ => "ok",
        };
        return ApiAntwoord.Ok(new HealthDto(status));
    }

    private readonly record struct AgendaVraag(DateOnly Dag, TimeOnly Van, TimeOnly Tot, ProfielFilter Filter);

    private bool TryVraag(ApiVerzoek verzoek, EngineFeed feed, out AgendaVraag vraag)
    {
        vraag = default;
        DateOnly dag;
        if (verzoek.Waarde("dag") is { } dagTekst)
        {
            if (!DateOnly.TryParseExact(dagTekst, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out dag))
            {
                return false;
            }
        }
        else if (feed.Exams.Count > 0)
        {
            dag = feed.Exams.Min(e => e.Dag);
        }
        else
        {
            // Een feed zonder examens is geldig: de agenda toont dan de dag van het bronmoment, zonder vraag.
            dag = DateOnly.FromDateTime(feed.GeneratedAt.DateTime);
        }

        var van = _opties.StandaardVan;
        var tot = _opties.StandaardTot;
        if (verzoek.Waarde("van") is { } vanTekst && !TimeOnly.TryParseExact(vanTekst, "HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out van))
        {
            return false;
        }

        if (verzoek.Waarde("tot") is { } totTekst && !TimeOnly.TryParseExact(totTekst, "HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out tot))
        {
            return false;
        }

        // De agenda rekent per uur: een venster met minuten zou half-uurs overlap suggereren die niet wordt gerekend.
        if (tot <= van || van.Minute != 0 || tot.Minute != 0)
        {
            return false;
        }

        var filter = verzoek.Waarde("profiel") switch
        {
            null or "zonder-gpu" => ProfielFilter.ZonderGpu,
            "met-gpu" => ProfielFilter.MetGpu,
            "alles" => ProfielFilter.Alles,
            _ => (ProfielFilter?)null,
        };
        if (filter is null)
        {
            return false;
        }

        vraag = new AgendaVraag(dag, van, tot, filter.Value);
        return true;
    }
}
