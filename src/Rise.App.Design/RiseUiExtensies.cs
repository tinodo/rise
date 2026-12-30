using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;

namespace Rise.App.Design;

public static class RiseUiExtensies
{
    /// <summary>
    /// Zet de componenten van Fluent UI klaar met de taal van RISE: de taalkeuze, de teksten en de eigen teksten van Fluent.
    /// De taal zelf wordt later gezet op <paramref name="keuze"/>, als de host de opslag van de browser kan lezen.
    /// </summary>
    public static IServiceCollection AddRiseUi(this IServiceCollection services, TaalKeuze keuze)
    {
        ArgumentNullException.ThrowIfNull(services);
        ArgumentNullException.ThrowIfNull(keuze);
        services.AddSingleton(keuze);
        services.AddSingleton<Woordkeuze>();
        services.AddSingleton<ITeksten, Teksten>();
        services.AddFluentUIComponents(configuratie => configuratie.Localizer = new FluentTaal(keuze));
        return services;
    }
}
