using System.Text.Json;

namespace Rise.App.Web.Services;

public sealed record Account(string Naam, string Gebruikersnaam);

/// <summary>
/// Vraagt Static Web Apps wie er is ingelogd (/.auth/me), alleen om dat in de kop te tonen: de API gebruikt dit niet.
/// Zonder login, zoals bij lokaal draaien, is er geen account.
/// </summary>
public sealed class Aanmelding(HttpClient http)
{
    private Task<Account?>? _bezig;

    public Task<Account?> LeesAsync() => _bezig ??= HaalAsync();

    private async Task<Account?> HaalAsync()
    {
        try
        {
            using var antwoord = await http.GetAsync("/.auth/me");
            if (!antwoord.IsSuccessStatusCode)
            {
                return null;
            }

            using var json = JsonDocument.Parse(await antwoord.Content.ReadAsStringAsync());
            return Lees(json.RootElement);
        }
        catch (Exception fout) when (fout is HttpRequestException or JsonException or OperationCanceledException)
        {
            return null;
        }
    }

    private static Account? Lees(JsonElement wortel)
    {
        if (wortel.ValueKind != JsonValueKind.Object
            || !wortel.TryGetProperty("clientPrincipal", out var wie)
            || wie.ValueKind != JsonValueKind.Object
            || Tekst(wie, "userDetails") is not { Length: > 0 } gebruikersnaam)
        {
            return null;
        }

        var naam = wie.TryGetProperty("claims", out var claims) && claims.ValueKind == JsonValueKind.Array
            ? claims.EnumerateArray()
                .Where(c => c.ValueKind == JsonValueKind.Object && Tekst(c, "typ") == "name")
                .Select(c => Tekst(c, "val"))
                .FirstOrDefault(v => !string.IsNullOrWhiteSpace(v))
            : null;
        return new(naam ?? gebruikersnaam, gebruikersnaam);
    }

    private static string? Tekst(JsonElement element, string naam) =>
        element.TryGetProperty(naam, out var waarde) && waarde.ValueKind == JsonValueKind.String ? waarde.GetString() : null;
}
