using System.Text.Json.Serialization;

namespace Rise.App.Contracts;

/// <summary>Waarom een verzoek mislukte. Een code, geen tekst: de browser kiest de woorden per taal.</summary>
public enum MeldingCode
{
    NietIngelogd = 0,
    GeenRol = 1,
    TeVeelVerzoeken = 2,
    GeenGegevens = 3,
    VraagOnjuist = 4,
    OnbekendEindpunt = 5,
    NietGevonden = 6,

    /// <summary>De opdracht mag niet: een regel van RISE staat hem in de weg (zie het bericht).</summary>
    NietToegestaan = 7,
}

/// <param name="Veld">Het veld dat niet klopt, als de vraag onjuist is.</param>
/// <param name="Bericht">De regel die in de weg staat.</param>
public sealed record MeldingDto(
    MeldingCode Code,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Veld = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] BerichtDto? Bericht = null);
