using System.Globalization;
using System.Resources;
using Microsoft.FluentUI.AspNetCore.Components;

namespace Rise.App.Design;

/// <summary>
/// De eigen teksten van Fluent UI (bijvoorbeeld "Hide this message") in de gekozen taal. Voor Engels geldt de standaard van
/// Fluent; voor Nederlands staan de vertalingen in <c>Resources\Fluent_nl.resx</c>. Een sleutel zonder vertaling valt
/// terug op het Engels van Fluent.
/// </summary>
public sealed class FluentTaal(TaalKeuze keuze) : IFluentLocalizer
{
    private static readonly ResourceManager Nederlands = new("Rise.App.Design.Resources.Fluent_nl", typeof(FluentTaal).Assembly);

    public string this[string key, params object[] arguments]
    {
        get
        {
            if (keuze.Huidig == Taal.Nl && Nederlands.GetString(key, CultureInfo.InvariantCulture) is { } tekst)
            {
                return arguments.Length == 0 ? tekst : string.Format(CultureInfo.InvariantCulture, tekst, arguments);
            }

            return ((IFluentLocalizer)this).GetDefault(key, arguments);
        }
    }
}
