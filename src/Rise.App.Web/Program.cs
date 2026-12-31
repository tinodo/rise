using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.AspNetCore.Components.WebAssembly.Hosting;
using Microsoft.JSInterop;
using Rise.App.Contracts;
using Rise.App.Design;
using Rise.App.Web;
using Rise.App.Web.Services;

var builder = WebAssemblyHostBuilder.CreateDefault(args);
builder.RootComponents.Add<App>("#app");
builder.RootComponents.Add<HeadOutlet>("head::after");

var taal = new TaalKeuze();
builder.Services.AddRiseUi(taal);
builder.Services.AddScoped(_ => new HttpClient { BaseAddress = new Uri(builder.HostEnvironment.BaseAddress) });
builder.Services.AddSingleton(TimeProvider.System);
builder.Services.AddScoped<IRiseClient, RiseClient>();
builder.Services.AddScoped<Tijdkeuze>();
builder.Services.AddScoped<IRiseGegevens, RiseGegevens>();
builder.Services.AddScoped<GebruikerInfo>();
builder.Services.AddScoped<Aanmelding>();

var host = builder.Build();

// De standaardtaal en de woorden van de instelling komen met "wie ben ik". Reageert de API niet snel, dan start de app
// met de gewone woorden; de woorden gelden zodra het antwoord er is.
var gebruiker = host.Services.GetRequiredService<GebruikerInfo>();
var laden = gebruiker.LaadAsync();
await Task.WhenAny(laden, Task.Delay(TimeSpan.FromSeconds(2)));
var standaard = gebruiker.Ik?.Weergave?.Taal == StandaardTaal.En ? Taal.En : Taal.Nl;

await TaalStart.ZetAsync(host.Services.GetRequiredService<IJSRuntime>(), taal, host.Services.GetRequiredService<NavigationManager>().Uri, standaard);
await host.RunAsync();
