using Microsoft.Azure.Functions.Worker.Builder;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Rise.App.Api;
using Rise.App.Demo;

var builder = FunctionsApplication.CreateBuilder(args);

// De hosting toont alleen voorbeeldgegevens: er is nog geen aanmelding en deze host doet niets in Azure.
builder.Services.AddSingleton(TimeProvider.System);
builder.Services.AddSingleton(diensten =>
{
    var configuratie = diensten.GetRequiredService<IConfiguration>();
    var opties = configuratie.GetSection("Api").Get<ApiOpties>() ?? new ApiOpties();
    return opties with { Voorbeeldgegevens = true, TijdreizenToegestaan = configuratie.GetValue("Api:TijdreizenToegestaan", true) };
});
builder.Services.AddSingleton(diensten => Voorbeeldomgeving.Gebruiker(diensten.GetRequiredService<IConfiguration>()["Demo:Rollen"]));
builder.Services.AddSingleton(diensten =>
    Voorbeeldomgeving.Api(diensten.GetRequiredService<TimeProvider>(), diensten.GetRequiredService<ApiOpties>()));

builder.Build().Run();
