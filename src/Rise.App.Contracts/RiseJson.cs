using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rise.App.Contracts;

/// <summary>
/// Eén afspraak voor het JSON-formaat tussen host en browser: camelCase, enums als tekst.
/// </summary>
public static class RiseJson
{
    public static JsonSerializerOptions Opties { get; } = Maak();

    private static JsonSerializerOptions Maak()
    {
        var opties = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        opties.Converters.Add(new JsonStringEnumConverter());
        opties.MakeReadOnly(populateMissingResolver: true);
        return opties;
    }
}
