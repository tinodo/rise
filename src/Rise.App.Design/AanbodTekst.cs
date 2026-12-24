using Rise.App.Contracts;

namespace Rise.App.Design;

/// <summary>
/// Wat "aanbod" betekent hangt af van de soort plekken: gewone plekken komen van bewezen netwerken, GPU-plekken uit
/// de pool van het profiel. Elke plek waar het woord staat (kaart, legenda, kolomkop) vraagt de naam hier.
/// De parameter heet T zodat de test die de sleutels bewaakt ze hier ook vindt.
/// </summary>
public static class AanbodTekst
{
    /// <summary>De naam met een hoofdletter, voor een kaart of een kolomkop.</summary>
    public static string Kop(this ITeksten T, ProfielFilter soort) => soort switch
    {
        ProfielFilter.MetGpu => T["Aanbod_Kop_MetGpu"],
        ProfielFilter.Alles => T["Aanbod_Kop_Alles"],
        _ => T["Aanbod_Kop_ZonderGpu"],
    };

    /// <summary>De naam in lopende tekst, voor een legenda.</summary>
    public static string Legenda(this ITeksten T, ProfielFilter soort) => soort switch
    {
        ProfielFilter.MetGpu => T["Aanbod_Legenda_MetGpu"],
        ProfielFilter.Alles => T["Aanbod_Legenda_Alles"],
        _ => T["Aanbod_Legenda_ZonderGpu"],
    };
}
