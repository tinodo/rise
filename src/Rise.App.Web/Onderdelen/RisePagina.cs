using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.Logging;
using Rise.App.Contracts;
using Rise.App.Design;
using Rise.App.Web.Services;

namespace Rise.App.Web.Onderdelen;

/// <summary>Wat er van een opdracht kwam: de zin van de server, of waarom het niet lukte.</summary>
public sealed record Terugkoppeling(bool Gelukt, BerichtDto? Bericht, LeesUitkomst Uitkomst);

/// <summary>
/// De basis van een pagina op gegevens van de API. Ze haalt <see cref="Pad"/> op, ververst elke vijf seconden en bij
/// een andere tijdkeuze, en houdt bij een storing de laatste goede waarde vast. Zonder toegang blijft er niets staan.
/// </summary>
public abstract class RisePagina<TGegevens> : ComponentBase, IDisposable
    where TGegevens : class
{
    private const int VerversSeconden = 5;

    private readonly CancellationTokenSource _stop = new();
    private ITimer? _timer;
    private string? _geladenPad;
    private int _tikken;
    private bool _bezig;
    private bool _nogEens;
    private bool _afgesloten;

    [Inject]
    protected IRiseGegevens Bron { get; set; } = default!;

    [Inject]
    protected ITeksten T { get; set; } = default!;

    [Inject]
    protected GebruikerInfo Gebruiker { get; set; } = default!;

    [Inject]
    private Tijdkeuze Tijdkeuze { get; set; } = default!;

    [Inject]
    private TimeProvider Klok { get; set; } = default!;

    [Inject]
    private ILoggerFactory Logboek { get; set; } = default!;

    /// <summary>Wat deze pagina ophaalt, zoals <c>api/rooster</c>.</summary>
    protected abstract string Pad { get; }

    protected Opmaak O => T.Opmaak;

    /// <summary>De laatste goede waarde.</summary>
    protected TGegevens? Waarde { get; private set; }

    /// <summary>De uitkomst van de laatste vraag; null zolang er nog niets is gevraagd.</summary>
    protected LeesUitkomst? Uitkomst { get; private set; }

    /// <summary>De melding bij de laatste vraag, als de server er een gaf.</summary>
    protected MeldingDto? Melding { get; private set; }

    protected Terugkoppeling? Terugkoppeling { get; private set; }

    /// <summary>Er loopt een opdracht: de knoppen zijn dan uit.</summary>
    protected bool Opdracht { get; private set; }

    protected override void OnInitialized()
    {
        Tijdkeuze.Gewijzigd += Opnieuw;
        Gebruiker.Gewijzigd += Herteken;
        _ = Gebruiker.LaadAsync();
        _timer = Klok.CreateTimer(Tik, null, TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(1));
    }

    protected override async Task OnParametersSetAsync()
    {
        if (string.Equals(Pad, _geladenPad, StringComparison.Ordinal))
        {
            return;
        }

        _geladenPad = Pad;
        Waarde = null;
        Uitkomst = null;
        Melding = null;
        Terugkoppeling = null;
        await VernieuwAsync();
    }

    /// <summary>Na elk geslaagd antwoord.</summary>
    protected virtual void Geladen()
    {
    }

    /// <summary>Stuurt een opdracht, toont wat ervan kwam en haalt de gegevens opnieuw op.</summary>
    protected async Task<UitkomstDto?> DoeAsync(string pad, object opdracht)
    {
        if (Opdracht)
        {
            return null;
        }

        Opdracht = true;
        Terugkoppeling = null;
        try
        {
            var antwoord = await Bron.DoeAsync<UitkomstDto>(pad, opdracht, _stop.Token);
            if (antwoord is not { Uitkomst: LeesUitkomst.Ok, Waarde: { } uitkomst })
            {
                Terugkoppeling = new(false, antwoord.Melding?.Bericht, antwoord.Uitkomst);
                return null;
            }

            Terugkoppeling = new(true, uitkomst.Bericht, LeesUitkomst.Ok);
            await VernieuwAsync();
            return uitkomst;
        }
        catch (OperationCanceledException) when (_stop.IsCancellationRequested)
        {
            return null;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            Logboek.CreateLogger(GetType()).LogError(ex, "De opdracht kon niet worden verstuurd.");
            Terugkoppeling = new(false, null, LeesUitkomst.Onverwacht);
            return null;
        }
        finally
        {
            Opdracht = false;
        }
    }

    /// <summary>Stuurt een vraag die niets verandert, zoals een schatting of het voorbeeld van een import.</summary>
    protected async Task<Antwoord<TAntwoord>?> VraagAsync<TAntwoord>(string pad, object vraag)
        where TAntwoord : class
    {
        try
        {
            return await Bron.DoeAsync<TAntwoord>(pad, vraag, _stop.Token);
        }
        catch (OperationCanceledException) when (_stop.IsCancellationRequested)
        {
            return null;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            Logboek.CreateLogger(GetType()).LogError(ex, "De vraag kon niet worden verstuurd.");
            return new(LeesUitkomst.Onverwacht, null, null, null);
        }
    }

    /// <summary>Een opdracht van een knop bij een examen.</summary>
    protected Task ActieAsync(RoosterActieDto actie) => DoeAsync("api/rooster/actie", actie);

    /// <summary>Haalt opnieuw op na een keuze op de pagina zelf; de vorige waarde blijft zichtbaar.</summary>
    protected Task HerlaadAsync()
    {
        OnthoudPad();
        return VernieuwAsync();
    }

    /// <summary>Het pad veranderde zonder dat wat er staat verouderd is, zoals na een keuze die de server zelf maakte.</summary>
    protected void OnthoudPad() => _geladenPad = Pad;

    /// <summary>Het token voor eigen vragen van een pagina; het vervalt als de pagina sluit.</summary>
    protected CancellationToken Stop => _stop.Token;

    private async Task VernieuwAsync()
    {
        if (_bezig)
        {
            _nogEens = true;
            return;
        }

        _bezig = true;
        try
        {
            // Verandert het pad of de tijdkeuze tijdens het wachten, dan volgt direct een nieuwe vraag.
            do
            {
                _nogEens = false;
                var pad = Pad;
                var antwoord = await Bron.LeesAsync<TGegevens>(pad, _stop.Token);
                if (pad == Pad)
                {
                    Verwerk(antwoord);
                }
                else
                {
                    _nogEens = true;
                }
            }
            while (_nogEens && !_afgesloten);
        }
        catch (OperationCanceledException) when (_stop.IsCancellationRequested)
        {
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            // Een onverwachte fout mag de app niet laten vallen: de laatste waarde blijft staan en de fout staat in het log.
            Logboek.CreateLogger(GetType()).LogError(ex, "De pagina kon niet worden ververst.");
            Uitkomst = LeesUitkomst.Onverwacht;
            Melding = null;
        }
        finally
        {
            _bezig = false;
        }
    }

    private void Verwerk(Antwoord<TGegevens> antwoord)
    {
        Uitkomst = antwoord.Uitkomst;
        Melding = antwoord.Melding;
        if (antwoord.Uitkomst == LeesUitkomst.Ok)
        {
            Waarde = antwoord.Waarde;
            Geladen();
        }
        else if (antwoord.Uitkomst is LeesUitkomst.NietIngelogd or LeesUitkomst.GeenToegang or LeesUitkomst.NietGevonden)
        {
            Waarde = null;
        }
    }

    private async void Tik(object? staat)
    {
        if (_afgesloten)
        {
            return;
        }

        try
        {
            await InvokeAsync(async () =>
            {
                if (_afgesloten || ++_tikken % VerversSeconden != 0)
                {
                    return;
                }

                await VernieuwAsync();
                StateHasChanged();
            });
        }
        catch (ObjectDisposedException) when (_afgesloten)
        {
            // De pagina is gesloten terwijl de tik nog liep.
        }
    }

    private async void Opnieuw()
    {
        if (_afgesloten)
        {
            return;
        }

        try
        {
            await InvokeAsync(async () =>
            {
                await VernieuwAsync();
                StateHasChanged();
            });
        }
        catch (ObjectDisposedException) when (_afgesloten)
        {
            // De pagina is gesloten terwijl de vraag nog liep.
        }
    }

    private void Herteken() => _ = InvokeAsync(StateHasChanged);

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
        Tijdkeuze.Gewijzigd -= Opnieuw;
        Gebruiker.Gewijzigd -= Herteken;
        _timer?.Dispose();

        // Alleen annuleren: een vraag die nog loopt leest daarna nog het token.
        _stop.Cancel();
    }
}
