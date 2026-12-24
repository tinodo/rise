using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rise.App.Contracts;

/// <summary>
/// Eén afspraak voor het JSON-formaat tussen host en browser: camelCase, enums als tekst.
/// </summary>
public static class RiseJson
{
    private static readonly Lazy<JsonSerializerOptions> Feed = new(() => Maak(streng: true));

    public static JsonSerializerOptions Opties { get; } = Maak(streng: false);

    /// <summary>
    /// Voor het lezen van de feed van de engine: precies wat het schema eist. Een ontbrekend of leeg verplicht veld,
    /// een getal waar een code hoort of een code die de app niet kent is een fout (een <see cref="JsonException"/>);
    /// de bron geeft dan "geen gegevens" in plaats van dat de app iets raadt of een interne sleutel toont.
    /// </summary>
    public static JsonSerializerOptions FeedOpties => Feed.Value;

    private static JsonSerializerOptions Maak(bool streng)
    {
        var opties = new JsonSerializerOptions(JsonSerializerDefaults.Web);

        // Een enum is altijd tekst: een getal waar een code hoort zou een waarde zijn die niemand heeft benoemd.
        opties.Converters.Add(new JsonStringEnumConverter(allowIntegerValues: false));
        if (streng)
        {
            opties.NumberHandling = JsonNumberHandling.Strict;
            opties.RespectNullableAnnotations = true;
            opties.RespectRequiredConstructorParameters = true;
        }

        opties.MakeReadOnly(populateMissingResolver: true);
        return opties;
    }
}
