using Rise.App.Contracts;

namespace Rise.App.Design;

/// <summary>Een reden zoals hij in een logboek staat: bij Anders ook de subcode.</summary>
public static class RedenTekst
{
    public static string Reden(this ITeksten T, RedenCode reden, SubRedenCode? subreden) =>
        subreden is { } sub ? T["Regie_RedenMetSubcode", T.Woord(reden), T.Woord(sub)] : T.Woord(reden);
}
