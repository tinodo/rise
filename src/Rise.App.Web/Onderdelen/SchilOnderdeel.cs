using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Routing;
using Rise.App.Design;
using Rise.App.Web.Services;

namespace Rise.App.Web.Onderdelen;

/// <summary>Een onderdeel van de schil: het tekent opnieuw als de gebruiker bekend wordt of de pagina wisselt.</summary>
public abstract class SchilOnderdeel : ComponentBase, IDisposable
{
    private bool _afgesloten;

    [Inject]
    protected ITeksten T { get; set; } = default!;

    [Inject]
    protected GebruikerInfo Gebruiker { get; set; } = default!;

    [Inject]
    protected NavigationManager Navigatie { get; set; } = default!;

    /// <summary>De app van de pagina die openstaat, als die bij een app hoort.</summary>
    protected Rise.App.Contracts.RiseApp? HuidigeApp => Paden.AppVan(Navigatie.ToBaseRelativePath(Navigatie.Uri));

    protected override void OnInitialized()
    {
        Gebruiker.Gewijzigd += Herteken;
        Navigatie.LocationChanged += Verplaatst;
    }

    protected void Herteken()
    {
        if (!_afgesloten)
        {
            _ = InvokeAsync(StateHasChanged);
        }
    }

    private void Verplaatst(object? sender, LocationChangedEventArgs e) => Herteken();

    public void Dispose()
    {
        Dispose(true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing)
    {
        if (_afgesloten || !disposing)
        {
            return;
        }

        _afgesloten = true;
        Gebruiker.Gewijzigd -= Herteken;
        Navigatie.LocationChanged -= Verplaatst;
    }
}
