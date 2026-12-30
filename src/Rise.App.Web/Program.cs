using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.AspNetCore.Components.WebAssembly.Hosting;
using Microsoft.JSInterop;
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

var host = builder.Build();
await TaalStart.ZetAsync(host.Services.GetRequiredService<IJSRuntime>(), taal, host.Services.GetRequiredService<NavigationManager>().Uri);
await host.RunAsync();
