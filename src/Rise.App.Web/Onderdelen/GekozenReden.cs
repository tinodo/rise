using Rise.App.Contracts;

namespace Rise.App.Web.Onderdelen;

/// <summary>Wat er in de redenkeuze staat: een reden en, alleen bij Anders, een subcode.</summary>
public readonly record struct GekozenReden(RedenCode? Code, SubRedenCode? Subcode = null)
{
    public bool Volledig => Code is { } code && RedenRegel.Klopt(code, Subcode);
}
