using System.Collections.Concurrent;

namespace Rise.App.Api;

/// <summary>
/// Een eenvoudige snelheidsbegrenzing per sleutel (vaste periode, in het geheugen). Bedoeld om raden en
/// overbelasting af te remmen; de echte begrenzing per instantie komt met de host.
/// </summary>
public sealed class SnelheidsBegrenzer
{
    private readonly int _limiet;
    private readonly TimeSpan _periode;
    private readonly TimeProvider _tijd;
    private readonly ConcurrentDictionary<string, (DateTimeOffset Begin, int Aantal)> _teller = new(StringComparer.Ordinal);

    /// <summary>Boven dit aantal sleutels worden verlopen vensters opgeruimd, zodat het geheugen niet blijft groeien.</summary>
    private const int OpruimDrempel = 1024;

    public SnelheidsBegrenzer(int limiet, TimeSpan periode, TimeProvider tijd)
    {
        ArgumentOutOfRangeException.ThrowIfLessThan(limiet, 1);
        _limiet = limiet;
        _periode = periode;
        _tijd = tijd;
    }

    /// <summary>Het aantal bijgehouden sleutels, voor controle en tests.</summary>
    public int AantalSleutels => _teller.Count;

    /// <summary>Geeft null als de aanroep mag, anders het aantal seconden dat de beller moet wachten.</summary>
    public int? WachtSeconden(string sleutel)
    {
        var nu = _tijd.GetUtcNow();
        if (_teller.Count > OpruimDrempel)
        {
            Opruimen(nu);
        }

        var nieuw = _teller.AddOrUpdate(
            sleutel,
            _ => (nu, 1),
            (_, oud) => nu - oud.Begin >= _periode ? (nu, 1) : (oud.Begin, oud.Aantal + 1));
        if (nieuw.Aantal <= _limiet)
        {
            return null;
        }

        var resterend = _periode - (nu - nieuw.Begin);
        return Math.Max(1, (int)Math.Ceiling(resterend.TotalSeconds));
    }

    private void Opruimen(DateTimeOffset nu)
    {
        foreach (var vermelding in _teller)
        {
            if (nu - vermelding.Value.Begin >= _periode)
            {
                _teller.TryRemove(vermelding);
            }
        }
    }
}
