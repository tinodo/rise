using System.Text.RegularExpressions;
using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Domain;

namespace Rise.App.Demo;

/// <summary>
/// De Regiekamer van de voorbeeldomgeving. Een examen loopt vanaf een uur voor de start tot een kwartier na het laatste
/// einde; een student wordt nergens bewaard.
/// </summary>
public sealed partial class DemoRegie(DemoWereld wereld) : IRegieBron
{
    private const int MaximaalVerlengen = 60;
    private const int Regels = 10;

    private sealed record Lopende(Examen Examen, IReadOnlyList<PlekStand> Plekken);

    public ValueTask<RegieNuDto> NuAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var lopend = Lopend(stand);
        return ValueTask.FromResult(new RegieNuDto(
            stand.Beeld.Beheer.Vangrails.Autopilot,
            [.. lopend.Select(l => Kaart(stand, l))],
            Uitzonderingen(stand, lopend),
            OpenBesluiten(stand),
            Incidenten(stand),
            Voorstellen(stand, lopend),
            Hulpvragen(stand, lopend),
            Gedaan(stand, lopend),
            GemetenOp(stand),
            lopend.Count == 0 ? EerstvolgendeDag(stand) : null,
            Voorbeeldmomenten()));
    }

    public ValueTask<RegieZaalDto> ZaalAsync(string? examenId, string? groep, bool lijst, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var lopend = Lopend(stand);
        var uitzonderingen = Uitzonderingen(stand, lopend);
        var gekozen = lopend.FirstOrDefault(l => l.Examen.Id == examenId)
            ?? lopend.FirstOrDefault(l => groep is not null && l.Plekken.Any(p => p.Stoel.Groep == groep))
            ?? lopend.FirstOrDefault(l => uitzonderingen.Count > 0 && l.Examen.Id == uitzonderingen[0].ExamenId)
            ?? lopend.FirstOrDefault();
        var keuzes = lopend.Select(l => new RegieExamenKeuzeDto(l.Examen.Id, l.Examen.Naam, Start(l))).ToList();
        if (gekozen is null)
        {
            return ValueTask.FromResult(new RegieZaalDto(
                null, keuzes, [], [], null, null, null, GemetenOp(stand), EerstvolgendeDag(stand), Voorbeeldmomenten()));
        }

        var examen = gekozen.Examen;
        var duren = Duren(stand);
        var groepen = gekozen.Plekken
            .GroupBy(p => p.Stoel.Groep)
            .Select(g => new RegieGroepDto(g.Key, stand.Netwerk(g.First().Stoel.NetwerkId).Naam, Tel(g), g.First().Stoel.Reserve))
            .ToList();
        var netwerken = gekozen.Plekken
            .GroupBy(p => p.Stoel.NetwerkId)
            .Select(g => new RegieNetwerkDto(stand.Netwerk(g.Key).Naam, stand.Netwerk(g.Key).Regio, Tel(g), duren[g.Key]))
            .ToList();
        var naam = groepen.Any(g => g.Naam == groep)
            ? groep!
            : uitzonderingen.FirstOrDefault(u => u.ExamenId == examen.Id)?.Groep ?? groepen[0].Naam;
        var stoelen = gekozen.Plekken.Where(p => p.Stoel.Groep == naam).ToList();
        var (einde, later, laterEinde) = Eindtijden(stoelen);
        var detail = new RegieGroepDetailDto(
            naam,
            stand.Netwerk(stoelen[0].Stoel.NetwerkId).Naam,
            stoelen.Count,
            einde,
            later,
            laterEinde,
            [.. ProblemenEerst(stoelen).Select(p => Plek(stand, duren, p))]);
        return ValueTask.FromResult(new RegieZaalDto(
            Kaart(stand, gekozen),
            keuzes,
            groepen,
            netwerken,
            detail,
            lijst ? [.. ProblemenEerst(gekozen.Plekken).Select(p => Plek(stand, duren, p))] : null,
            IncidentExamen(stand)?.Id == examen.Id ? Incident(stand, examen) : null,
            GemetenOp(stand),
            null,
            Voorbeeldmomenten()));
    }

    public ValueTask<RegieBesluitenDto> BesluitAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        return ValueTask.FromResult(new RegieBesluitenDto(
            TekortExamen(stand) is { } examen ? Besluit(stand, examen) : null,
            GemetenOp(stand),
            Voorbeeldmomenten()));
    }

    public ValueTask<RegieGroepStandDto> GroepAsync(string? examenId, string? groep, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var lopend = Lopend(stand);
        var keuzes = lopend
            .SelectMany(l => Draaiboek.Groepen(l.Examen)
                .Select(g => new ZaalGroepKeuzeDto(l.Examen.Id, l.Examen.Naam, g.Naam, Start(l))))
            .ToList();
        var gekozen = keuzes.FirstOrDefault(k => k.ExamenId == examenId && k.Groep == groep)
            ?? keuzes.FirstOrDefault(k => k.ExamenId == examenId)
            ?? keuzes.FirstOrDefault(k => k.Groep == groep)
            ?? keuzes.FirstOrDefault();
        return ValueTask.FromResult(new RegieGroepStandDto(
            keuzes,
            gekozen is null ? null : Zaalstand(stand, lopend.First(l => l.Examen.Id == gekozen.ExamenId), gekozen.Groep),
            GemetenOp(stand),
            Voorbeeldmomenten()));
    }

    public ValueTask<RegieMuurDto> MuurAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var lopend = Lopend(stand);
        var telling = Tel(lopend.SelectMany(l => l.Plekken));
        return ValueTask.FromResult(new RegieMuurDto(
            [
                .. lopend.Select(l => new MuurExamenDto(
                    l.Examen.Naam,
                    l.Plekken.Count(p => p.Toestand == PlekToestand.Bezig),
                    l.Examen.Studenten,
                    stand.Bewijs(l.Examen).BewezenGereed)),
            ],
            telling.Aandacht,
            telling.Probleem,
            Uitzonderingen(stand, lopend).FirstOrDefault(),
            OpenBesluiten(stand).Count,
            GemetenOp(stand),
            Voorbeeldmomenten()));
    }

    public ValueTask<RegieZoekenDto> ZoekenAsync(string? plek, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var gezocht = plek?.Trim();
        var uitslag = Lopend(stand)
            .SelectMany(l => l.Plekken.Select(p => (l.Examen, Plek: p)))
            .Where(x => x.Plek.Code.Equals(gezocht, StringComparison.OrdinalIgnoreCase))
            .Select(x => new ZoekUitslagDto(x.Examen.Id, x.Examen.Naam, Plek(stand, Duren(stand), x.Plek), stand.Nu.AddSeconds(-20)))
            .FirstOrDefault();
        var kenmerk = stand.Beeld.Beheer.Vangrails.ZoekKenmerk;
        return ValueTask.FromResult(new RegieZoekenDto(
            kenmerk is not null,
            kenmerk ?? ZoekKenmerk.Studentnummer,
            stand.Beeld.Beheer.Vangrails.LogboekDagen,
            [
                .. stand.Beeld.Regie.Zoeklog
                    .Where(r => r.Tijdstip <= stand.Nu && Demotijd.Dag(r.Tijdstip) == stand.Vandaag)
                    .OrderByDescending(r => r.Tijdstip)
                    .Select(r => new ZoekLogregelDto(r.Tijdstip, r.Door, r.Plek, r.Handeling, r.Reden, r.Subreden)),
            ],
            uitslag,
            Voorbeeldmomenten()));
    }

    public ValueTask<RegieExamenmapDto> ExamenmapAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var dagen = stand.Gepubliceerd.Select(e => e.Dag).Distinct().Order().ToList();
        var dag = dagen.Any(d => d >= stand.Vandaag) ? dagen.First(d => d >= stand.Vandaag) : dagen.LastOrDefault();
        var examens = stand.Gepubliceerd
            .Where(e => e.Dag == dag)
            .OrderBy(e => e.Begin)
            .Select(e =>
            {
                var plekken = Draaiboek.Plekken(stand.Beeld, e, stand.Nu);
                var bevestiging = Bevestiging(stand, e.Id);
                return new MapExamenDto(e.Id, e.Naam, e.Start, e.Einde, e.Reserve,
                [
                    .. Draaiboek.Groepen(e).Select(g => new MapGroepDto(
                        g.Naam,
                        stand.Netwerk(g.NetwerkId).Naam,
                        g.Plekken,
                        Klok(plekken.Where(p => p.Stoel.Groep == g.Naam).Max(p => p.Einde)))),
                ],
                VersieT60(e),
                bevestiging is null && stand.Nu >= VersieT60(e) && stand.Nu < e.Eind,
                bevestiging?.Tijdstip,
                bevestiging?.Door);
            });
        return ValueTask.FromResult(new RegieExamenmapDto(dag, [.. examens], Voorbeeldmomenten()));
    }

    public ValueTask<OpdrachtResultaat> BevestigExamenmapAsync(MapBevestigenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (stand.Gepubliceerd.FirstOrDefault(e => e.Id == opdracht.ExamenId) is not { } examen)
        {
            return ValueTask.FromResult(OpdrachtResultaat.NietGevonden);
        }

        if (stand.Nu < VersieT60(examen))
        {
            return Weiger(BerichtSoort.RegelExamenmapTeVroeg, null, Klok(VersieT60(examen)));
        }

        if (stand.Nu >= examen.Eind)
        {
            return Weiger(BerichtSoort.RegelExamenmapVoorbij, null, Klok(examen.Eind));
        }

        var nieuw = wereld.Wijzig(staat =>
        {
            if (staat.Regie.Mapbevestigingen.Any(b => b.ExamenId == examen.Id && b.Tijdstip <= stand.Nu))
            {
                return false;
            }

            staat.Regie.Mapbevestigingen.Add(new(examen.Id, door.Code, stand.Nu));
            return true;
        });
        return nieuw ? Klaar(examen.Id, BerichtSoort.GedaanExamenmap) : Weiger(BerichtSoort.RegelAlGedaan, null);
    }

    private static DateTimeOffset VersieT60(Examen examen) => examen.Begin.AddMinutes(-60);

    private static Mapbevestiging? Bevestiging(Examenstand stand, string examenId) => stand.Beeld.Regie.Mapbevestigingen
        .Where(b => b.ExamenId == examenId && b.Tijdstip <= stand.Nu)
        .MinBy(b => b.Tijdstip);

    public ValueTask<OpdrachtResultaat> VervangAsync(VervangOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (ZoekPlek(stand, opdracht.ExamenId, opdracht.Plek) is not { } plek)
        {
            return Weiger(BerichtSoort.RegelPlekOnbekend, "plek");
        }

        if (!RedenRegel.Klopt(opdracht.Reden, opdracht.Subreden))
        {
            return Weiger(BerichtSoort.RegelReden, "reden");
        }

        if (plek.Punt == PlekPunt.WordtVervangen)
        {
            return Weiger(BerichtSoort.RegelAlVervangen, "plek");
        }

        if (!plek.Vervangbaar)
        {
            return Weiger(BerichtSoort.RegelNietVervangbaar, "plek");
        }

        wereld.Wijzig(staat =>
        {
            staat.Regie.Vervangingen.Add(new(
                staat.NieuwRegieId(), opdracht.ExamenId, plek.Code, opdracht.Reden, opdracht.Subreden, door.Code, stand.Nu));
            staat.Regie.Zoeklog.Add(new(stand.Nu, door.Code, plek.Code, ZoekHandeling.Vervangen, opdracht.Reden, opdracht.Subreden));
            return true;
        });
        return Klaar(plek.Code, BerichtSoort.GedaanVervangen, plek.Code);
    }

    public ValueTask<OpdrachtResultaat> VerlengAsync(VerlengOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (ControleerVerlengen(stand, opdracht, out var plek) is { } weigering)
        {
            return ValueTask.FromResult(weigering);
        }

        wereld.Wijzig(staat =>
        {
            staat.Regie.Verlengingen.Add(new(
                staat.NieuwRegieId(), opdracht.ExamenId, plek!.Code, opdracht.Minuten, opdracht.Reden, opdracht.Subreden, door.Code, stand.Nu));
            staat.Regie.Zoeklog.Add(new(stand.Nu, door.Code, plek.Code, ZoekHandeling.Verlengd, opdracht.Reden, opdracht.Subreden));
            return true;
        });
        return Klaar(plek!.Code, BerichtSoort.GedaanVerlengd, plek.Code, opdracht.Minuten);
    }

    public ValueTask<OpdrachtResultaat> StelVerlengingVoorAsync(VerlengOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (ControleerVerlengen(stand, opdracht, out var plek) is { } weigering)
        {
            return ValueTask.FromResult(weigering);
        }

        wereld.Wijzig(staat =>
        {
            staat.Regie.Voorstellen.Add(new(
                staat.NieuwRegieId(), opdracht.ExamenId, plek!.Code, opdracht.Minuten, opdracht.Reden, opdracht.Subreden, door.Code, stand.Nu));
            staat.Regie.Zoeklog.Add(new(
                stand.Nu, door.Code, plek.Code, ZoekHandeling.VerlengingVoorgesteld, opdracht.Reden, opdracht.Subreden));
            return true;
        });
        return Klaar(plek!.Code, BerichtSoort.GedaanVoorstel, plek.Code);
    }

    public ValueTask<OpdrachtResultaat> KenVoorstelToeAsync(VoorstelToekennenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var regie = stand.Beeld.Regie;
        if (regie.Voorstellen.FirstOrDefault(v => v.Id == opdracht.Id && v.Tijdstip <= stand.Nu) is not { } voorstel
            || ZoekPlek(stand, voorstel.ExamenId, voorstel.Plek) is not { } plek)
        {
            return ValueTask.FromResult(OpdrachtResultaat.NietGevonden);
        }

        if (regie.Verlengingen.FirstOrDefault(v => v.VoorstelId == voorstel.Id && v.Tijdstip <= stand.Nu) is { } toegekend)
        {
            return Weiger(BerichtSoort.RegelAlGekozen, null, toegekend.Door, Klok(toegekend.Tijdstip));
        }

        if (plek.Toestand == PlekToestand.Afgelopen)
        {
            return Weiger(BerichtSoort.RegelTeLaat, null, Klok(plek.Einde));
        }

        wereld.Wijzig(staat =>
        {
            staat.Regie.Verlengingen.Add(new(
                staat.NieuwRegieId(), voorstel.ExamenId, voorstel.Plek, voorstel.Minuten, voorstel.Reden, voorstel.Subreden,
                door.Code, stand.Nu, voorstel.Id));
            staat.Regie.Zoeklog.Add(new(stand.Nu, door.Code, voorstel.Plek, ZoekHandeling.Verlengd, voorstel.Reden, voorstel.Subreden));
            return true;
        });
        return Klaar(voorstel.Plek, BerichtSoort.GedaanVerlengd, voorstel.Plek, voorstel.Minuten);
    }

    public ValueTask<OpdrachtResultaat> VraagHulpAsync(HulpOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var plekken = Lopend(stand)
            .FirstOrDefault(l => l.Examen.Id == opdracht.ExamenId)?.Plekken
            .Where(p => p.Stoel.Groep == opdracht.Groep)
            .ToList();
        if (plekken is not { Count: > 0 } || (opdracht.Plek is { } code && plekken.All(p => p.Code != code)))
        {
            return Weiger(BerichtSoort.RegelPlekOnbekend, "plek");
        }

        var id = wereld.Wijzig(staat =>
        {
            var nieuw = staat.NieuwRegieId();
            staat.Regie.Hulpvragen.Add(new(nieuw, opdracht.ExamenId, opdracht.Groep, opdracht.Plek, stand.Nu));
            return nieuw;
        });
        return Klaar(id, BerichtSoort.GedaanHulp);
    }

    public ValueTask<OpdrachtResultaat> MarkeerGezienAsync(GezienOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (!stand.Beeld.Regie.Hulpvragen.Any(h => h.Id == opdracht.Id && h.Tijdstip <= stand.Nu))
        {
            return ValueTask.FromResult(OpdrachtResultaat.NietGevonden);
        }

        wereld.Wijzig(staat =>
        {
            if (!staat.Regie.Gezien.Any(g => g.HulpId == opdracht.Id))
            {
                staat.Regie.Gezien.Add(new(opdracht.Id, stand.Nu));
            }

            return true;
        });
        return Klaar(opdracht.Id, BerichtSoort.GedaanGezien);
    }

    public ValueTask<OpdrachtResultaat> KiesBesluitAsync(BesluitKeuzeDto keuze, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (keuze.Id != TekortDinsdag.Id || TekortExamen(stand) is not { } examen || !Enum.IsDefined(keuze.Optie))
        {
            return ValueTask.FromResult(OpdrachtResultaat.NietGevonden);
        }

        if (Draaiboek.Keuze(stand.Beeld.Regie, examen, stand.Nu) is { } eerder)
        {
            return Weiger(BerichtSoort.RegelAlGekozen, null, eerder.Door, Klok(eerder.Tijdstip));
        }

        var optie = Opties(examen, stand.Nu, stand.Nu).Single(o => o.Optie == keuze.Optie);
        if (!optie.Mogelijk)
        {
            return Weiger(BerichtSoort.RegelTeLaat, null, Klok(optie.UiterlijkeKeuzetijd));
        }

        wereld.Wijzig(staat =>
        {
            staat.Regie.Keuzes.Add(new(TekortDinsdag.Id, keuze.Optie, door.Code, stand.Nu));
            return true;
        });
        return Klaar(TekortDinsdag.Id, BerichtSoort.GedaanBesluit);
    }

    public ValueTask<OpdrachtResultaat> StuurZaalberichtAsync(ZaalberichtOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (opdracht.Id != TekortDinsdag.Id
            || TekortExamen(stand) is not { } examen
            || Draaiboek.Keuze(stand.Beeld.Regie, examen, stand.Nu) is null)
        {
            return ValueTask.FromResult(OpdrachtResultaat.NietGevonden);
        }

        wereld.Wijzig(staat =>
        {
            if (!staat.Regie.Zaalberichten.Any(z => z.BesluitId == TekortDinsdag.Id))
            {
                staat.Regie.Zaalberichten.Add(new(TekortDinsdag.Id, stand.Nu));
            }

            return true;
        });
        return Klaar(TekortDinsdag.Id, BerichtSoort.GedaanZaalbericht);
    }

    public ValueTask<OpdrachtResultaat> KiesIncidentAsync(IncidentKeuzeDto keuze, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (keuze.Id != IncidentDonderdag.Id || IncidentExamen(stand) is not { } examen || !Enum.IsDefined(keuze.Optie))
        {
            return ValueTask.FromResult(OpdrachtResultaat.NietGevonden);
        }

        if (Draaiboek.IncidentKeuze(stand.Beeld.Regie, examen, stand.Nu) is { } eerder)
        {
            return Weiger(BerichtSoort.RegelAlGekozen, null, eerder.Door, Klok(eerder.Tijdstip));
        }

        wereld.Wijzig(staat =>
        {
            staat.Regie.Incidentkeuzes.Add(new(IncidentDonderdag.Id, keuze.Optie, door.Code, stand.Nu));
            return true;
        });
        return Klaar(IncidentDonderdag.Id, BerichtSoort.GedaanBesluit);
    }

    public ValueTask<OpdrachtResultaat> ZoekStudentAsync(ZoekOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var waarde = opdracht.Waarde?.Trim().ToLowerInvariant() ?? string.Empty;
        var stand = Stand(nu);
        if (stand.Beeld.Beheer.Vangrails.ZoekKenmerk is not { } kenmerk)
        {
            return Weiger(BerichtSoort.RegelZoekenUit, "waarde");
        }

        if (!Zoekpatroon(kenmerk).IsMatch(waarde))
        {
            return Weiger(BerichtSoort.RegelZoekwaarde, "waarde");
        }

        if (!RedenRegel.Klopt(opdracht.Reden, opdracht.Subreden))
        {
            return Weiger(BerichtSoort.RegelReden, "reden");
        }

        var bezet = Lopend(stand)
            .SelectMany(l => l.Plekken)
            .Where(p => !p.Stoel.Reserve && p.Begin <= stand.Nu && stand.Nu < p.Einde)
            .ToList();
        if (bezet.Count == 0)
        {
            return Weiger(BerichtSoort.RegelNietGevonden, "waarde");
        }

        var plek = bezet[(int)(Hash(waarde) % (uint)bezet.Count)].Code;
        Log(stand.Nu, door, plek, ZoekHandeling.Gezocht, opdracht.Reden, opdracht.Subreden);
        return Klaar(plek, BerichtSoort.GedaanGevonden, plek);
    }

    public ValueTask<IdentiteitDto?> IdentiteitAsync(IdentiteitOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        if (!RedenRegel.Klopt(opdracht.Reden, opdracht.Subreden)
            || ZoekPlek(stand, opdracht.ExamenId, opdracht.Plek) is not { Stoel.Reserve: false } plek)
        {
            return ValueTask.FromResult<IdentiteitDto?>(null);
        }

        Log(stand.Nu, door, plek.Code, ZoekHandeling.IdentiteitGetoond, opdracht.Reden, opdracht.Subreden);
        return ValueTask.FromResult<IdentiteitDto?>(new(BerichtDto.Van(BerichtSoort.RegieVoorbeeldStudent, plek.Code)));
    }

    private static Regex Zoekpatroon(ZoekKenmerk kenmerk) => kenmerk switch
    {
        ZoekKenmerk.Aanmeldnaam => Aanmeldnaam(),
        ZoekKenmerk.MedewerkerId => MedewerkerId(),
        _ => Studentnummer(),
    };

    [GeneratedRegex("^s[0-9]{7}$")]
    private static partial Regex Studentnummer();

    [GeneratedRegex("^[a-z][a-z0-9._-]{2,63}(@[a-z0-9-]+(\\.[a-z0-9-]+)+)?$")]
    private static partial Regex Aanmeldnaam();

    [GeneratedRegex("^[a-z]{0,2}-?[0-9]{3,10}$")]
    private static partial Regex MedewerkerId();

    private Examenstand Stand(DateTimeOffset nu) => new(wereld.Lees(), nu.ToOffset(Demotijd.Offset));

    private void Log(DateTimeOffset nu, Gebruiker door, string plek, ZoekHandeling handeling, RedenCode reden, SubRedenCode? subreden) =>
        wereld.Wijzig(staat =>
        {
            staat.Regie.Zoeklog.Add(new(nu, door.Code, plek, handeling, reden, subreden));
            return true;
        });

    private static ValueTask<OpdrachtResultaat> Klaar(string? id, BerichtSoort soort, params Argument[] argumenten) =>
        ValueTask.FromResult(OpdrachtResultaat.Klaar(BerichtDto.Van(soort, argumenten), id));

    private static ValueTask<OpdrachtResultaat> Weiger(BerichtSoort regel, string? veld, params Argument[] argumenten) =>
        ValueTask.FromResult(OpdrachtResultaat.Weiger(BerichtDto.Van(regel, argumenten), veld));

    private static OpdrachtResultaat? ControleerVerlengen(Examenstand stand, VerlengOpdrachtDto opdracht, out PlekStand? plek)
    {
        plek = ZoekPlek(stand, opdracht.ExamenId, opdracht.Plek);
        if (plek is null)
        {
            return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelPlekOnbekend), "plek");
        }

        if (opdracht.Minuten is < 1 or > MaximaalVerlengen)
        {
            return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelMinuten, 1, MaximaalVerlengen), "minuten");
        }

        if (!RedenRegel.Klopt(opdracht.Reden, opdracht.Subreden))
        {
            return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelReden), "reden");
        }

        return plek.Toestand == PlekToestand.Afgelopen
            ? OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelTeLaat, Klok(plek.Einde)), "plek")
            : null;
    }

    private static PlekStand? ZoekPlek(Examenstand stand, string? examenId, string? code) =>
        Lopend(stand)
            .FirstOrDefault(l => l.Examen.Id == examenId)?.Plekken
            .FirstOrDefault(p => p.Code.Equals(code?.Trim(), StringComparison.OrdinalIgnoreCase));

    private static List<Lopende> Lopend(Examenstand stand) =>
    [
        .. stand.Gepubliceerd
            .Where(e => e.Dag == stand.Vandaag && stand.Nu >= e.Begin.AddMinutes(-60))
            .Select(e => new Lopende(e, Draaiboek.Plekken(stand.Beeld, e, stand.Nu)))
            .Where(l => stand.Nu < l.Plekken.Max(p => p.Einde).AddMinutes(15))
            .OrderBy(l => l.Examen.Begin),
    ];

    private static DateOnly? EerstvolgendeDag(Examenstand stand) =>
        stand.Gepubliceerd
            .Where(e => e.Begin.AddMinutes(-60) > stand.Nu)
            .Select(e => (DateOnly?)e.Dag)
            .Min();

    private static DateTimeOffset GemetenOp(Examenstand stand) => stand.Nu.AddSeconds(-35);

    private static TimeOnly Klok(DateTimeOffset moment) => TimeOnly.FromDateTime(moment.ToOffset(Demotijd.Offset).DateTime);

    private static TimeOnly Start(Lopende lopende) => Klok(lopende.Plekken.Min(p => p.Begin));

    private static RegieExamenDto Kaart(Examenstand stand, Lopende lopende)
    {
        var examen = lopende.Examen;
        var begin = lopende.Plekken.Min(p => p.Begin);
        var bewijs = stand.Bewijs(examen);
        var fase = stand.Fase(examen);
        if (fase == ExamenFase.Live && stand.Nu < begin)
        {
            fase = bewijs.BewezenGereed ? ExamenFase.BewezenGereed : ExamenFase.Opbouw;
        }

        return new(
            examen.Id,
            examen.Naam,
            Klok(begin),
            Klok(begin.AddMinutes(examen.DuurMinuten)),
            examen.Studenten,
            stand.Gpu(examen),
            fase,
            bewijs.NaarDto(),
            Tel(lopende.Plekken));
    }

    private static PlekTellingDto Tel(IEnumerable<PlekStand> plekken)
    {
        var lijst = plekken.ToList();
        return new(
            Aantal(PlekToestand.Bezig),
            Aantal(PlekToestand.Klaar),
            Aantal(PlekToestand.Aandacht),
            Aantal(PlekToestand.Probleem),
            Aantal(PlekToestand.Reserve),
            Aantal(PlekToestand.NietKlaar));

        int Aantal(PlekToestand toestand) => lijst.Count(p => p.Toestand == toestand);
    }

    private static IEnumerable<PlekStand> ProblemenEerst(IEnumerable<PlekStand> plekken) =>
        plekken
            .OrderBy(p => p.Toestand switch
            {
                PlekToestand.Probleem => 0,
                PlekToestand.Aandacht => 1,
                PlekToestand.NietKlaar => 2,
                _ => 3,
            })
            .ThenBy(p => p.Stoel.Nummer);

    private static (TimeOnly Einde, int Later, TimeOnly? LaterEinde) Eindtijden(IReadOnlyList<PlekStand> plekken)
    {
        var vroegst = plekken.Min(p => p.Einde);
        var later = plekken.Where(p => p.Einde > vroegst).ToList();
        return (Klok(vroegst), later.Count, later.Count > 0 ? Klok(later.Max(p => p.Einde)) : null);
    }

    /// <summary>Hoe lang vervangen in een netwerk duurde: de eerdere pogingen plus wat er intussen is vervangen.</summary>
    internal static Dictionary<string, DuurDto> Duren(Examenstand stand)
    {
        var gedaan = stand.Beeld.Regie.Vervangingen
            .Where(v => v.Tijdstip.AddMinutes(Draaiboek.Vervangminuten) <= stand.Nu)
            .Select(v => stand.Gepubliceerd.FirstOrDefault(e => e.Id == v.ExamenId) is { } examen
                ? Draaiboek.Stoelen(examen).FirstOrDefault(s => s.Code == v.Plek)?.NetwerkId
                : null)
            .ToList();
        return Voorbeeldinstelling.Netwerken.ToDictionary(
            n => n.Id,
            n =>
            {
                var (min, max, pogingen) = n.Id switch
                {
                    "n-west" => (4, 9, 12),
                    "n-noord" => (5, 10, 7),
                    _ => (6, 12, 0),
                };
                return new DuurDto(min, max, pogingen + gedaan.Count(id => id == n.Id));
            },
            StringComparer.Ordinal);
    }

    private static RegiePlekDto Plek(Examenstand stand, IReadOnlyDictionary<string, DuurDto> duren, PlekStand plek) => new(
        plek.Code,
        plek.Toestand,
        plek.Punt,
        plek.Stoel.Groep,
        stand.Netwerk(plek.Stoel.NetwerkId).Naam,
        Klok(plek.Einde),
        plek.Sinds,
        plek.Gemaakt,
        plek.Vervangbaar,
        duren[plek.Stoel.NetwerkId]);

    private static List<UitzonderingDto> Uitzonderingen(Examenstand stand, IReadOnlyList<Lopende> lopend)
    {
        var duren = Duren(stand);
        var lijst = new List<UitzonderingDto>();
        foreach (var (examen, plekken) in lopend)
        {
            var groepen = plekken
                .Where(p => p.Toestand is PlekToestand.Aandacht or PlekToestand.Probleem && p.Punt != PlekPunt.ToepassingStartNiet)
                .GroupBy(p => p.Stoel.Groep);
            foreach (var groep in groepen)
            {
                var eerste = ProblemenEerst(groep).First();
                lijst.Add(new(
                    examen.Id,
                    examen.Naam,
                    eerste.Code,
                    groep.Key,
                    stand.Netwerk(eerste.Stoel.NetwerkId).Naam,
                    eerste.Toestand,
                    eerste.Punt,
                    eerste.Sinds ?? stand.Nu,
                    groep.Count() - 1,
                    eerste.Vervangbaar ? duren[eerste.Stoel.NetwerkId] : null));
            }
        }

        return [.. lijst.OrderByDescending(u => u.Toestand == PlekToestand.Probleem).ThenBy(u => u.Sinds)];
    }

    private static List<VoorstelDto> Voorstellen(Examenstand stand, IReadOnlyList<Lopende> lopend)
    {
        var regie = stand.Beeld.Regie;
        return
        [
            .. from voorstel in regie.Voorstellen
               join lopende in lopend on voorstel.ExamenId equals lopende.Examen.Id
               where voorstel.Tijdstip <= stand.Nu
                   && !regie.Verlengingen.Any(v => v.VoorstelId == voorstel.Id && v.Tijdstip <= stand.Nu)
               orderby voorstel.Tijdstip
               select new VoorstelDto(
                   voorstel.Id, voorstel.ExamenId, lopende.Examen.Naam, voorstel.Plek, voorstel.Minuten, voorstel.Reden,
                   voorstel.Door, voorstel.Tijdstip, voorstel.Subreden),
        ];
    }

    private static List<HulpvraagDto> Hulpvragen(Examenstand stand, IReadOnlyList<Lopende> lopend)
    {
        var regie = stand.Beeld.Regie;
        return
        [
            .. from hulp in regie.Hulpvragen
               join lopende in lopend on hulp.ExamenId equals lopende.Examen.Id
               where hulp.Tijdstip <= stand.Nu
               let gezien = regie.Gezien.FirstOrDefault(g => g.HulpId == hulp.Id && g.Tijdstip <= stand.Nu)?.Tijdstip
               orderby gezien.HasValue, hulp.Tijdstip
               select new HulpvraagDto(
                   hulp.Id, hulp.ExamenId, lopende.Examen.Naam, hulp.Groep, hulp.Plek, hulp.Tijdstip, gezien),
        ];
    }

    private static List<RegieRegelDto> Gedaan(Examenstand stand, IReadOnlyList<Lopende> lopend)
    {
        var regie = stand.Beeld.Regie;
        var regels = new List<RegieRegelDto>();
        foreach (var (examen, _) in lopend)
        {
            Voeg(examen.Begin.AddMinutes(-80), BerichtSoort.RegieNetwerkproefGeslaagd, examen.Naam);
            if (Draaiboek.Gereedtijden(examen, regie, stand.Nu).Toegang is { } toegang)
            {
                Voeg(toegang, BerichtSoort.RegieBewezenGereed, examen.Naam);
            }

            foreach (var storing in Draaiboek.StoringenVan(examen).Where(s => s.Punt == PlekPunt.VerbindingVerbroken))
            {
                Voeg(examen.Begin.AddMinutes(storing.Minuten), BerichtSoort.RegieVerbindingVerbroken, storing.Plek);
            }

            if (Draaiboek.TekortSpeelt(examen))
            {
                Voeg(TekortDinsdag.Gezien(examen), BerichtSoort.RegieTekortGezien, TekortDinsdag.Plekken, TekortDinsdag.Groep);
                if (Draaiboek.Keuze(regie, examen, stand.Nu) is { } keuze)
                {
                    var soort = keuze.Optie switch
                    {
                        BesluitOptie.ReserveInzetten => BerichtSoort.RegieKeuzeReserve,
                        BesluitOptie.ElderVersnellen => BerichtSoort.RegieKeuzeElders,
                        BesluitOptie.StartUitstellen => BerichtSoort.RegieKeuzeUitstel,
                        _ => BerichtSoort.RegieKeuzeSplitsen,
                    };
                    Voeg(keuze.Tijdstip, soort, examen.Naam);
                }
            }

            if (Draaiboek.IncidentSpeelt(examen))
            {
                Voeg(IncidentDonderdag.Gezien(examen), BerichtSoort.RegieIncidentGezien, IncidentDonderdag.Plekken, "MATLAB");
                if (Draaiboek.IncidentKeuze(regie, examen, stand.Nu) is { } keuze)
                {
                    switch (keuze.Optie)
                    {
                        case IncidentOptie.PlekkenVervangen:
                            Voeg(keuze.Tijdstip, BerichtSoort.RegieIncidentVervangen, examen.Naam, IncidentDonderdag.Plekken);
                            break;
                        case IncidentOptie.VorigeVersie:
                            Voeg(keuze.Tijdstip, BerichtSoort.RegieIncidentVorigeVersie, examen.Naam);
                            break;
                        default:
                            Voeg(keuze.Tijdstip, BerichtSoort.RegieIncidentReserve, examen.Naam);
                            break;
                    }
                }
            }

            foreach (var vervanging in regie.Vervangingen.Where(v => v.ExamenId == examen.Id))
            {
                Voeg(vervanging.Tijdstip, BerichtSoort.RegieVervangen, vervanging.Plek);
            }

            foreach (var verlenging in regie.Verlengingen.Where(v => v.ExamenId == examen.Id))
            {
                Voeg(verlenging.Tijdstip, BerichtSoort.RegieVerlengd, verlenging.Plek, verlenging.Minuten);
            }
        }

        return [.. regels.OrderByDescending(r => r.Tijdstip).Take(Regels)];

        void Voeg(DateTimeOffset tijdstip, BerichtSoort soort, params Argument[] argumenten)
        {
            if (tijdstip <= stand.Nu)
            {
                regels.Add(new(tijdstip, BerichtDto.Van(soort, argumenten)));
            }
        }
    }

    private static Examen? TekortExamen(Examenstand stand) =>
        stand.Gepubliceerd.FirstOrDefault(Draaiboek.TekortSpeelt) is { } examen
        && stand.Nu >= TekortDinsdag.Gezien(examen)
        && stand.Nu < examen.Begin.AddMinutes(60)
            ? examen
            : null;

    private static List<OpenBesluitDto> OpenBesluiten(Examenstand stand)
    {
        if (TekortExamen(stand) is not { } examen || Draaiboek.Keuze(stand.Beeld.Regie, examen, stand.Nu) is not null)
        {
            return [];
        }

        var besluit = Besluit(stand, examen);
        return besluit.Opties.Any(o => o.Mogelijk)
            ? [new(besluit.Id, besluit.Examen, besluit.Tekort, besluit.Eigenaar, besluit.UiterlijkeKeuzetijd)]
            : [];
    }

    private static RegieBesluitDto Besluit(Examenstand stand, Examen examen)
    {
        var regie = stand.Beeld.Regie;
        var keuze = Draaiboek.Keuze(regie, examen, stand.Nu);
        var opties = Opties(examen, keuze?.Tijdstip ?? stand.Nu, stand.Nu);
        var leidend = opties.FirstOrDefault(o => o.Advies && o.Mogelijk)
            ?? opties.Where(o => o.Mogelijk).MaxBy(o => o.UiterlijkeKeuzetijd)
            ?? opties.MaxBy(o => o.UiterlijkeKeuzetijd)!;
        var tekortGroep = Draaiboek.Groepen(examen).First(g => g.Naam == TekortDinsdag.Groep);
        var netwerk = stand.Netwerk(tekortGroep.NetwerkId).Naam;
        var plekken = Draaiboek.Plekken(stand.Beeld, examen, stand.Nu);
        var klaarOm = Draaiboek.Gereedtijden(examen, regie, stand.Nu).Klaar;
        var groepen = Draaiboek.Groepen(examen).Select(g =>
        {
            var bewezen = g.Naam == TekortDinsdag.Groep ? klaarOm : examen.Begin.AddMinutes(-30);
            return new BesluitGroepDto(
                g.Naam,
                stand.Netwerk(g.NetwerkId).Naam,
                g.Plekken,
                plekken.Count(p => p.Stoel.Groep == g.Naam && p.Toestand is PlekToestand.Klaar or PlekToestand.Bezig),
                bewezen <= stand.Nu ? bewezen : null);
        });
        var zaalbericht = regie.Zaalberichten.FirstOrDefault(z => z.BesluitId == TekortDinsdag.Id && z.Tijdstip <= stand.Nu);
        return new(
            TekortDinsdag.Id,
            examen.Id,
            examen.Naam,
            examen.Start,
            TekortDinsdag.Groep,
            netwerk,
            TekortDinsdag.Plekken,
            [
                BerichtDto.Van(BerichtSoort.RegieOorzaakNietKlaar, TekortDinsdag.Plekken, TekortDinsdag.Groep),
                BerichtDto.Van(BerichtSoort.RegieOorzaakGeenCapaciteit, 2, netwerk),
                BerichtDto.Van(BerichtSoort.RegieOorzaakQuotum, netwerk, 120, "Noord", 40),
            ],
            examen.Eigenaar,
            leidend.UiterlijkeKeuzetijd,
            opties,
            [.. groepen],
            keuze?.Optie,
            keuze?.Door,
            keuze?.Tijdstip,
            zaalbericht?.Tijdstip);
    }

    /// <summary>De opties voor het tekort, gerekend vanaf het moment van kiezen.</summary>
    private static List<BesluitOptieDto> Opties(Examen examen, DateTimeOffset gekozenOp, DateTimeOffset nu)
    {
        var start = examen.Begin;
        var bouwen = BesluitTijdsbudget.UiterlijkeKeuzetijd(start, new TijdsbudgetInvoer(
            TimeSpan.FromSeconds(40), TimeSpan.FromMinutes(9), TimeSpan.FromMinutes(2), TekortDinsdag.Plekken, RollenKlaar: true));
        var uitstellen = start.AddMinutes(-10);
        var later = examen.Start.AddMinutes(15);
        var opTijd = BerichtDto.Van(BerichtSoort.ConceptOpTijd, examen.Naam, examen.Start);
        return
        [
            Optie(
                BesluitOptie.ReserveInzetten, 30, 0, gekozenOp.AddMinutes(8), gekozenOp.AddMinutes(13), bouwen, 3.10m, opTijd,
                BerichtDto.Van(BerichtSoort.GevolgReserveEnNieuw, examen.Reserve, TekortDinsdag.Plekken - examen.Reserve, 3),
                BerichtDto.Van(BerichtSoort.GevolgHercontrole),
                BerichtDto.Van(BerichtSoort.GevolgGeenBericht)),
            Optie(
                BesluitOptie.ElderVersnellen, 10, 20, gekozenOp.AddMinutes(8), gekozenOp.AddMinutes(12), bouwen, 1.70m, opTijd,
                BerichtDto.Van(BerichtSoort.GevolgElders, 10, "Noord", 40),
                BerichtDto.Van(BerichtSoort.GevolgRestBlijft, 20)),
            Optie(
                BesluitOptie.StartUitstellen, 30, 0, gekozenOp.AddMinutes(12), gekozenOp.AddMinutes(15), uitstellen, null,
                BerichtDto.Van(BerichtSoort.ConceptUitgesteld, examen.Naam, later),
                BerichtDto.Van(BerichtSoort.GevolgLaterStarten, later),
                BerichtDto.Van(BerichtSoort.GevolgExamenbureau)),
            Optie(
                BesluitOptie.GroepSplitsen, 18, 30, start.AddMinutes(30), start.AddMinutes(30), uitstellen, 0m,
                BerichtDto.Van(BerichtSoort.ConceptGesplitst, examen.Naam, examen.Start.AddMinutes(30), TekortDinsdag.Groep),
                BerichtDto.Van(BerichtSoort.GevolgSplitsen, 18, 30)),
        ];

        BesluitOptieDto Optie(
            BesluitOptie optie,
            int plekken,
            int rest,
            DateTimeOffset vroegst,
            DateTimeOffset laatst,
            DateTimeOffset uiterlijk,
            decimal? raming,
            BerichtDto concept,
            params BerichtDto[] gevolgen)
        {
            var nieuweStart = optie == BesluitOptie.StartUitstellen ? start.AddMinutes(15) : start;
            return new(
                optie,
                optie == BesluitOptie.ReserveInzetten,
                optie is BesluitOptie.ElderVersnellen or BesluitOptie.GroepSplitsen,
                plekken,
                rest,
                vroegst,
                laatst,
                uiterlijk,
                nu < uiterlijk,
                optie != BesluitOptie.GroepSplitsen && laatst > nieuweStart,
                raming,
                gevolgen,
                concept);
        }
    }

    private static Examen? IncidentExamen(Examenstand stand) =>
        stand.Gepubliceerd.FirstOrDefault(Draaiboek.IncidentSpeelt) is { } examen
        && stand.Nu >= IncidentDonderdag.Gezien(examen)
        && stand.Nu < examen.Eind
            ? examen
            : null;

    private static List<RegieIncidentKortDto> Incidenten(Examenstand stand) =>
        IncidentExamen(stand) is { } examen
            ?
            [
                new(
                    IncidentDonderdag.Id,
                    examen.Id,
                    examen.Naam,
                    IncidentDonderdag.Groep,
                    Omschrijving(),
                    IncidentDonderdag.Plekken,
                    IncidentDonderdag.Gezien(examen),
                    Draaiboek.IncidentKeuze(stand.Beeld.Regie, examen, stand.Nu) is not null),
            ]
            : [];

    private static BerichtDto Omschrijving() =>
        BerichtDto.Van(BerichtSoort.IncidentStartNiet, IncidentDonderdag.Plekken, "MATLAB");

    private static RegieIncidentDto Incident(Examenstand stand, Examen examen)
    {
        var keuze = Draaiboek.IncidentKeuze(stand.Beeld.Regie, examen, stand.Nu);
        var groep = Draaiboek.Groepen(examen).First(g => g.Naam == IncidentDonderdag.Groep);
        var netwerk = stand.Netwerk(groep.NetwerkId).Naam;
        var reserve = stand.Netwerk(examen.Netwerken[0]).Naam;
        var fout = IncidentDonderdag.Plekken;
        var goed = groep.Plekken - fout;
        var versie = stand.Atelier.VersieVan(stand.Atelier.Profiel(examen.ProfielId), examen.Begin);
        return new(
            IncidentDonderdag.Id,
            Omschrijving(),
            IncidentDonderdag.Gezien(examen),
            fout,
            [
                new(BerichtDto.Van(BerichtSoort.KenmerkHardware, "AMD", "NVMe"), fout, fout, 0, goed),
                new(BerichtDto.Van(BerichtSoort.KenmerkHardware, "Intel", "SCSI"), 0, fout, goed, goed),
                new(BerichtDto.Van(BerichtSoort.KenmerkGroep, groep.Naam, netwerk), fout, fout, goed, goed),
                new(BerichtDto.Van(BerichtSoort.KenmerkImageversie, versie), fout, fout, goed, goed),
            ],
            [
                new(IncidentOptie.PlekkenVervangen, true, fout, 0, Duren(stand)[groep.NetwerkId], 3.10m, BerichtDto.Van(BerichtSoort.GevolgAndereHardware)),
                new(IncidentOptie.VorigeVersie, false, fout, 0, null, null, BerichtDto.Van(BerichtSoort.GevolgVorigeVersie, stand.Atelier.Vorige(versie) ?? versie, Voorbeeldinstelling.Security)),
                new(IncidentOptie.NaarReserve, false, examen.Reserve, fout - examen.Reserve, null, null, BerichtDto.Van(BerichtSoort.GevolgNaarReserve, examen.Reserve, reserve)),
            ],
            keuze?.Optie,
            keuze?.Door,
            keuze?.Tijdstip);
    }

    private static ZaalstandDto Zaalstand(Examenstand stand, Lopende lopende, string groep)
    {
        var examen = lopende.Examen;
        var regie = stand.Beeld.Regie;
        var plekken = lopende.Plekken.Where(p => p.Stoel.Groep == groep).ToList();
        var (einde, later, laterEinde) = Eindtijden(plekken);
        var bewezen = Draaiboek.TekortSpeelt(examen) && groep != TekortDinsdag.Groep
            ? examen.Begin.AddMinutes(-16)
            : Draaiboek.Gereedtijden(examen, regie, stand.Nu).Toegang;
        return new(
            examen.Id,
            examen.Naam,
            groep,
            plekken.Count,
            einde,
            later,
            laterEinde,
            bewezen <= stand.Nu ? bewezen : null,
            Tel(plekken),
            [.. plekken.Select(p => new ZaalPlekDto(p.Code, p.Toestand))],
            [.. Hulpvragen(stand, [lopende]).Where(h => h.Groep == groep)],
            Zaalbericht(stand, examen));
    }

    private static ZaalberichtDto? Zaalbericht(Examenstand stand, Examen examen)
    {
        var regie = stand.Beeld.Regie;
        if (!Draaiboek.TekortSpeelt(examen)
            || Draaiboek.Keuze(regie, examen, stand.Nu) is not { } keuze
            || regie.Zaalberichten.FirstOrDefault(z => z.BesluitId == TekortDinsdag.Id && z.Tijdstip <= stand.Nu) is not { } bericht)
        {
            return null;
        }

        return new(Opties(examen, keuze.Tijdstip, stand.Nu).Single(o => o.Optie == keuze.Optie).Conceptbericht, bericht.Tijdstip);
    }

    private static IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten() =>
    [
        new(BerichtDto.Van(BerichtSoort.VoorbeeldRustig), Demotijd.Op(IncidentDonderdag.Dag, new(9, 12))),
        new(BerichtDto.Van(BerichtSoort.VoorbeeldBesluit), Demotijd.Op(TekortDinsdag.Dag, new(8, 41))),
        new(BerichtDto.Van(BerichtSoort.VoorbeeldIncident), Demotijd.Op(IncidentDonderdag.Dag, new(9, 21))),
    ];

    private static uint Hash(string waarde)
    {
        var hash = 2166136261u;
        foreach (var teken in waarde)
        {
            hash = unchecked((hash ^ teken) * 16777619u);
        }

        return hash;
    }
}
