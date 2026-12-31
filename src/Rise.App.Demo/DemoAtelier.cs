using System.Globalization;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Het Atelier van de voorbeeldomgeving: examenprofielen, apps, imageversies en proefzittingen.</summary>
public sealed class DemoAtelier(DemoWereld wereld) : IAtelierBron
{
    private const int SchijfGb = 128;
    private const int MaxTekst = Grenzen.MaxToelichting;
    private const int MaxVersie = Grenzen.MaxVersie;
    private const int MaxAantal = Grenzen.MaxLicentieAantal;

    private static readonly IReadOnlyList<ProfielRegel> Regels = [.. Enum.GetValues<ProfielRegel>()];

    public ValueTask<AtelierProfielenDto> ProfielenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var atelier = stand.Atelier;
        var profielen = atelier.Profielen
            .Select(p => Kaart(stand, p))
            .OrderByDescending(p => p.Ontbreekt is not null)
            .ToList();
        var images = atelier.Versies
            .Where(v => atelier.Replicas(v) == Atelierstand.Regios)
            .Select(v => new ImageKeuzeDto(
                v.Versie,
                [.. AppsIn(atelier, v).Select(a => new KiesbareAppDto(a.Volledig, a.VoertCodeUit, a.Licentie, a.Licentieserver, a.Poort))]))
            .ToList();
        return ValueTask.FromResult(new AtelierProfielenDto(
            stand.Vandaag,
            profielen,
            profielen.Any(p => p.Vriesdatum == stand.Vandaag),
            images,
            [Hardware(gpu: false), Hardware(gpu: true)]));
    }

    private static HardwareKeuzeDto Hardware(bool gpu) => new(gpu, Vcpu: 4, GeheugenGb: gpu ? 28 : 16, SchijfGb);

    public ValueTask<AtelierVersiesDto> VersiesAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var atelier = stand.Atelier;
        var versies = atelier.Versies;
        return ValueTask.FromResult(new AtelierVersiesDto(
            [.. versies.Select(v => Regel(stand, v))],
            [.. atelier.Profielen.Select(p => ProfielVersie(atelier, p))],
            versies.FirstOrDefault(atelier.InBehandeling)?.Versie));
    }

    public ValueTask<AtelierAppsDto> AppsAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var atelier = Stand(nu).Atelier;
        var apps = atelier.Staat.Apps.Where(a => a.Aangevraagd is null || a.Aangevraagd <= atelier.Nu).ToList();
        return ValueTask.FromResult(new AtelierAppsDto(
            [.. apps.Select(a => Catalogus(atelier, a))],
            [.. apps.Select(a => a.LicentieNaam).OfType<string>().Distinct().Select(atelier.Licentie)]));
    }

    public ValueTask<AtelierAanvragenDto> AanvragenAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = Stand(nu);
        var atelier = stand.Atelier;
        var versies = atelier.Versies;
        var komende = atelier.Profielen
            .Select(p => (Profiel: p, Examens: atelier.Komende(p.Id).ToList()))
            // Een nieuw profiel vraagt om akkoorden voordat er een examen op staat.
            .Where(p => p.Examens.Count > 0 || p.Profiel.Aangemaakt is not null)
            .OrderBy(p => atelier.Vriesdatum(p.Profiel.Id) ?? DateOnly.MaxValue)
            .ThenBy(p => p.Profiel.Naam, StringComparer.Ordinal)
            .ToList();

        var akkoorden = versies
            .Where(v => atelier.Status(v) == VersieStatus.WachtOpAkkoord)
            .SelectMany(v => atelier.Versieakkoorden(v.Versie)
                .Where(a => a.Stand == AkkoordStand.Open)
                .Select(a => new OpenAkkoordDto(a.Doel, v.Versie, v.Versie, a.Rol, null)))
            .Concat(komende.SelectMany(p => atelier.Profielakkoorden(p.Profiel)
                .Where(a => a.Doel != GoedkeurDoel.Imageversie && a.Stand == AkkoordStand.Open)
                .Select(a => new OpenAkkoordDto(a.Doel, p.Profiel.Id, p.Profiel.Naam, a.Rol, atelier.Vriesdatum(p.Profiel.Id)))));

        var voorwaarden = komende
            .Select(p => (p.Profiel, Mist: Ontbreekt(stand, p.Examens)))
            .Where(p => p.Mist is not null)
            .Select(p => new OpenVoorwaardeDto(p.Profiel.Id, p.Profiel.Naam, p.Mist!));

        return ValueTask.FromResult(new AtelierAanvragenDto(
            [.. akkoorden],
            versies.FirstOrDefault(atelier.InBehandeling)?.Versie,
            [.. atelier.Staat.Apps.Where(a => a.Aangevraagd is { } op && op <= atelier.Nu).Select(a => Catalogus(atelier, a))],
            [.. voorwaarden.OrderBy(v => v.Ontbreekt.UiterlijkOp)]));
    }

    public ValueTask<ProefzittingDto?> ProefzittingAsync(string? profielId, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var atelier = Stand(nu).Atelier;

        // Zonder keuze eerst het profiel dat het dringendst een proefzitting nodig heeft.
        var profiel = profielId is null
            ? atelier.Profielen
                .OrderBy(p => atelier.Akkoord(GoedkeurDoel.Proefzitting, p.Id, GoedkeurRol.Examinator, vanaf: atelier.Gewisseld(p.Id)) is { Gegeven: true })
                .ThenBy(p => atelier.Vriesdatum(p.Id) ?? DateOnly.MaxValue)
                .ThenBy(p => p.Naam, StringComparer.Ordinal)
                .First()
            : atelier.ZoekProfiel(profielId);
        return ValueTask.FromResult(profiel is null ? null : Zitting(atelier, profiel));
    }

    public ValueTask<OpdrachtResultaat> MaakProfielAsync(
        NieuwProfielDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            var naam = opdracht.Naam?.Trim();
            var apps = opdracht.Apps?.Distinct().ToList() ?? [];
            var regels = opdracht.Regels?.Distinct().Order().ToList() ?? [];
            if (string.IsNullOrEmpty(naam) || naam.Length > Grenzen.MaxNaam || regels.Any(r => !Enum.IsDefined(r)))
            {
                return Weiger(BerichtSoort.RegelProfielVelden, "naam");
            }

            if (atelier.Staat.Profielen.Any(p => string.Equals(p.Naam, naam, StringComparison.OrdinalIgnoreCase)))
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelProfielBestaat, naam), "naam");
            }

            if (atelier.Versie(opdracht.ImageVersie ?? "") is not { } versie || atelier.Replicas(versie) < Atelierstand.Regios)
            {
                return Weiger(BerichtSoort.RegelVersieNietKiesbaar, "versie");
            }

            var inImage = AppsIn(atelier, versie).ToList();
            if (apps.Count == 0 || apps.Any(a => !inImage.Any(i => i.Is(a))))
            {
                return Weiger(BerichtSoort.RegelProfielVelden, "apps");
            }

            var hardware = Hardware(opdracht.Gpu);
            var profiel = new Profiel(
                NieuwId(naam, atelier.Staat.Profielen),
                naam,
                opdracht.Gpu,
                apps,
                hardware.Vcpu,
                hardware.GeheugenGb,
                versie.Versie,
                regels,
                Aangemaakt: atelier.Nu,
                AangemaaktDoor: door.Code);
            staat.Atelier.Profielen.Add(profiel);
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanProfielGemaakt, naam), profiel.Id);
        });

    public ValueTask<OpdrachtResultaat> VraagVersieAsync(
        NieuweVersieDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            var wijziging = opdracht.Wijziging?.Trim();
            if (string.IsNullOrEmpty(wijziging) || wijziging.Length > MaxTekst)
            {
                return Weiger(BerichtSoort.RegelOpmerking, "wijziging");
            }

            if (atelier.Versies.FirstOrDefault(atelier.InBehandeling) is { } bezig)
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelVersieBezig, bezig.Versie));
            }

            var versie = VolgendeVersie(staat.Atelier.Versies, atelier.Vandaag);
            staat.Atelier.Versies.Add(new(versie, door.Code, atelier.Nu, wijziging));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanVersieAangevraagd, versie), versie);
        });

    public ValueTask<OpdrachtResultaat> KeurAsync(
        AkkoordOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            if (!Enum.IsDefined(opdracht.Doel) || !Enum.IsDefined(opdracht.Rol))
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (!door.Rollen.Contains(AppRol(opdracht.Rol)) || !KeurtGoed(opdracht.Rol, opdracht.Doel))
            {
                return Weiger(BerichtSoort.RegelAndereRol);
            }

            var opmerking = opdracht.Opmerking?.Trim();
            if ((!opdracht.Akkoord && string.IsNullOrEmpty(opmerking)) || opmerking?.Length > MaxTekst)
            {
                return Weiger(BerichtSoort.RegelOpmerking, "opmerking");
            }

            string onderwerp;
            if (opdracht.Doel == GoedkeurDoel.Imageversie)
            {
                if (VersieWeigering(atelier, opdracht) is { } weigering)
                {
                    return weigering;
                }

                onderwerp = opdracht.Onderwerp;
            }
            else
            {
                if (atelier.ZoekProfiel(opdracht.Onderwerp) is not { } profiel)
                {
                    return OpdrachtResultaat.NietGevonden;
                }

                var weigering = opdracht.Doel == GoedkeurDoel.Profiel
                    ? ProfielWeigering(atelier, profiel, opdracht.Rol)
                    : ProefWeigering(atelier, profiel, opdracht.Akkoord);
                if (weigering is not null)
                {
                    return weigering;
                }

                onderwerp = profiel.Naam;
                VergeetGepland(staat.Atelier, profiel.Id, atelier.Nu);
            }

            staat.Atelier.Akkoorden.Add(new(
                opdracht.Doel,
                opdracht.Onderwerp,
                opdracht.Rol,
                door.Code,
                atelier.Nu,
                opdracht.Akkoord,
                string.IsNullOrEmpty(opmerking) ? null : opmerking));
            var gedaan = opdracht.Akkoord ? BerichtSoort.GedaanAkkoord : BerichtSoort.GedaanAfgewezen;
            return OpdrachtResultaat.Klaar(BerichtDto.Van(gedaan, onderwerp), opdracht.Onderwerp);
        });

    public ValueTask<OpdrachtResultaat> TrekInAsync(
        IntrekkenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            if (atelier.Versie(opdracht.Versie) is null)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            var reden = opdracht.Reden?.Trim();
            if (string.IsNullOrEmpty(reden) || reden.Length > MaxTekst)
            {
                return Weiger(BerichtSoort.RegelIntrekReden, "reden");
            }

            if (atelier.Intrekking(opdracht.Versie) is not null)
            {
                return Weiger(BerichtSoort.RegelAlIngetrokken);
            }

            staat.Atelier.Intrekkingen.Add(new(opdracht.Versie, door.Code, reden, atelier.Nu));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanIngetrokken, opdracht.Versie), opdracht.Versie);
        });

    public ValueTask<OpdrachtResultaat> KiesVersieAsync(
        KiesVersieDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            if (atelier.ZoekProfiel(opdracht.ProfielId) is not { } profiel || atelier.Versie(opdracht.Versie) is not { } versie)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            var huidig = atelier.VersieVan(profiel);
            if (versie.Versie == huidig || atelier.Replicas(versie) < Atelierstand.Regios)
            {
                return Weiger(BerichtSoort.RegelVersieNietKiesbaar);
            }

            // Na de vriesdatum kan een profiel alleen nog terug naar een eerdere versie.
            if (atelier.Bevroren(profiel.Id) && !IsOuder(versie.Versie, huidig))
            {
                var examen = atelier.Komende(profiel.Id).First();
                return OpdrachtResultaat.Weiger(BerichtDto.Van(
                    BerichtSoort.RegelProfielBevroren, examen.Naam, atelier.Vriesdatum(profiel.Id)!.Value));
            }

            VergeetGepland(staat.Atelier, profiel.Id, atelier.Nu);
            staat.Atelier.Keuzes.Add(new(profiel.Id, versie.Versie, door.Code, atelier.Nu));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanVersieGekozen, profiel.Naam, versie.Versie), profiel.Id);
        });

    public ValueTask<OpdrachtResultaat> VraagAppAsync(
        NieuweAppDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            var naam = opdracht.Naam?.Trim();
            var versie = opdracht.Versie?.Trim() ?? "";
            if (string.IsNullOrEmpty(naam) || naam.Length > Grenzen.MaxNaam || versie.Length > MaxVersie
                || !Enum.IsDefined(opdracht.Methode) || !Enum.IsDefined(opdracht.Licentie))
            {
                return Weiger(BerichtSoort.RegelAppVelden, "naam");
            }

            if (opdracht.Poort is < 1 or > 65535)
            {
                return Weiger(BerichtSoort.RegelPoort, "poort");
            }

            var app = new CatalogusApp(
                naam,
                versie,
                opdracht.Licentie,
                opdracht.VoertCodeUit,
                Licentieserver: opdracht.Licentieserver,
                Poort: opdracht.Licentieserver ? opdracht.Poort : null,
                Methode: opdracht.Methode,
                Aangevraagd: atelier.Nu);
            if (staat.Atelier.Apps.Any(a => string.Equals(a.Volledig, app.Volledig, StringComparison.OrdinalIgnoreCase)))
            {
                return OpdrachtResultaat.Weiger(BerichtDto.Van(BerichtSoort.RegelAppBestaat, app.Volledig), "naam");
            }

            staat.Atelier.Apps.Add(app);
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanAppAangevraagd, app.Volledig));
        });

    public ValueTask<OpdrachtResultaat> ZetLicentieAsync(
        LicentieAantalDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            if (!staat.Atelier.Apps.Any(a => a.LicentieNaam is not null && a.LicentieNaam == opdracht.Licentie))
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (opdracht.Aantal is < 1 or > MaxAantal)
            {
                return Weiger(BerichtSoort.RegelAantal, "aantal");
            }

            staat.Atelier.Licenties.Add(new(opdracht.Licentie, opdracht.Aantal, door.Code, atelier.Nu));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanLicentieAantal, opdracht.Licentie, opdracht.Aantal));
        });

    public ValueTask<OpdrachtResultaat> VraagLicentieAsync(
        VraagLicentieDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            foreach (var examen in atelier.ZoekProfiel(opdracht.ProfielId) is { } profiel ? atelier.Komende(profiel.Id) : [])
            {
                if (atelier.OntbrekendeLicentie(examen) is not { } tekort)
                {
                    continue;
                }

                var vraag = Licentievraag(tekort.Naam, examen);
                if (Gevraagd(staat.Logboek, examen, vraag, atelier.Nu))
                {
                    return Weiger(BerichtSoort.RegelAlAangevraagd);
                }

                staat.Logboek.Add(new(examen.Id, atelier.Nu, door.Code, vraag));
                return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanLicentieGevraagd), examen.Id);
            }

            return OpdrachtResultaat.NietGevonden;
        });

    public ValueTask<OpdrachtResultaat> StartProefAsync(
        ProefStartDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            if (atelier.ZoekProfiel(opdracht.ProfielId) is not { } profiel)
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (atelier.LaatsteProef(profiel.Id) is { } loopt && atelier.Nu < loopt.Gestart.AddMinutes(Atelierstand.ProefMinuten))
            {
                return Weiger(BerichtSoort.RegelProefLoopt);
            }

            var gewisseld = atelier.Gewisseld(profiel.Id);
            if (atelier.Akkoord(GoedkeurDoel.Proefzitting, profiel.Id, GoedkeurRol.Examinator, vanaf: gewisseld) is { Gegeven: true })
            {
                return Weiger(BerichtSoort.RegelAlBesloten);
            }

            VergeetGepland(staat.Atelier, profiel.Id, atelier.Nu);
            staat.Atelier.Proeven.Add(new(profiel.Id, atelier.Nu, door.Code));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanProefGestart, atelier.VersieVan(profiel)), profiel.Id);
        });

    public ValueTask<OpdrachtResultaat> VinkProefAsync(
        ProefVinkDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken) =>
        Wijzig(nu, (staat, atelier) =>
        {
            if (atelier.ZoekProfiel(opdracht.ProfielId) is not { } profiel
                || !Atelierstand.Controlepunten(profiel, atelier.Staat.Apps).Contains((opdracht.Punt, opdracht.Onderwerp)))
            {
                return OpdrachtResultaat.NietGevonden;
            }

            if (atelier.LaatsteProef(profiel.Id) is not { } proef)
            {
                return Weiger(BerichtSoort.RegelProefNietGestart);
            }

            if (atelier.Akkoord(GoedkeurDoel.Proefzitting, profiel.Id, GoedkeurRol.Examinator, vanaf: proef.Gestart) is not null)
            {
                return Weiger(BerichtSoort.RegelAlBesloten);
            }

            VergeetGepland(staat.Atelier, profiel.Id, atelier.Nu);
            staat.Atelier.Vinken.Add(new(profiel.Id, opdracht.Punt, opdracht.Onderwerp, opdracht.Afgevinkt, door.Code, atelier.Nu));
            return OpdrachtResultaat.Klaar(BerichtDto.Van(BerichtSoort.GedaanProefPunt), profiel.Id);
        });

    private Examenstand Stand(DateTimeOffset nu) => new(wereld.Lees(), nu.ToOffset(Demotijd.Offset));

    private ValueTask<OpdrachtResultaat> Wijzig(DateTimeOffset nu, Func<Wereldstaat, Atelierstand, OpdrachtResultaat> wijziging)
    {
        var moment = nu.ToOffset(Demotijd.Offset);
        return ValueTask.FromResult(wereld.Wijzig(staat => wijziging(staat, new Examenstand(staat.Kopie(), moment).Atelier)));
    }

    private static OpdrachtResultaat Weiger(BerichtSoort regel, string? veld = null) => OpdrachtResultaat.Weiger(BerichtDto.Van(regel), veld);

    /// <summary>Wat er in een imageversie zit: de apps die er al waren toen de versie werd aangevraagd.</summary>
    private static IEnumerable<CatalogusApp> AppsIn(Atelierstand atelier, Imageversie versie) =>
        atelier.Staat.Apps.Where(a => a.Aangevraagd is null || a.Aangevraagd <= versie.Aangevraagd);

    private static string NieuwId(string naam, IReadOnlyList<Profiel> bestaand)
    {
        var tekens = new string([.. naam.ToLowerInvariant().Select(c => char.IsLetterOrDigit(c) ? c : ' ')]);
        var basis = string.Join('-', tekens.Split(' ', StringSplitOptions.RemoveEmptyEntries));
        basis = basis.Length == 0 ? "profiel" : basis;
        var id = basis;
        for (var n = 2; bestaand.Any(p => p.Id == id); n++)
        {
            id = string.Create(CultureInfo.InvariantCulture, $"{basis}-{n}");
        }

        return id;
    }

    private static bool IsOuder(string versie, string dan) => Version.Parse(versie) < Version.Parse(dan);

    // Versies heten jaar.maand.volgnummer.
    private static string VolgendeVersie(IReadOnlyList<Imageversie> versies, DateOnly vandaag)
    {
        var hoogste = versies.Select(v => Version.Parse(v.Versie)).Max()!;
        var (jaar, maand, nummer) = new Version(hoogste.Major, hoogste.Minor) >= new Version(vandaag.Year, vandaag.Month)
            ? (hoogste.Major, hoogste.Minor, hoogste.Build + 1)
            : (vandaag.Year, vandaag.Month, 1);
        return string.Create(CultureInfo.InvariantCulture, $"{jaar}.{maand:00}.{nummer}");
    }

    private static string AppRol(GoedkeurRol rol) => rol switch
    {
        GoedkeurRol.ApplicatieBeheerder => Rollen.ApplicatieBeheerder,
        GoedkeurRol.Security => Rollen.SecurityPrivacy,
        _ => Rollen.Examinator,
    };

    private static bool KeurtGoed(GoedkeurRol rol, GoedkeurDoel doel) => doel switch
    {
        GoedkeurDoel.Imageversie => rol is GoedkeurRol.ApplicatieBeheerder or GoedkeurRol.Security,
        GoedkeurDoel.Profiel => rol is GoedkeurRol.Examinator or GoedkeurRol.Security,
        _ => rol == GoedkeurRol.Examinator,
    };

    private static OpdrachtResultaat? VersieWeigering(Atelierstand atelier, AkkoordOpdrachtDto opdracht)
    {
        if (atelier.Versie(opdracht.Onderwerp) is not { } versie)
        {
            return OpdrachtResultaat.NietGevonden;
        }

        if (atelier.Intrekking(versie.Versie) is not null)
        {
            return Weiger(BerichtSoort.RegelAlIngetrokken);
        }

        if (atelier.AantalTests(versie) < Atelierstand.Tests)
        {
            return Weiger(BerichtSoort.RegelNietKlaarVoorAkkoord);
        }

        return atelier.Status(versie) == VersieStatus.Afgewezen
            || atelier.Akkoord(GoedkeurDoel.Imageversie, versie.Versie, opdracht.Rol) is not null
                ? Weiger(BerichtSoort.RegelAlBesloten)
                : null;
    }

    private static OpdrachtResultaat? ProfielWeigering(Atelierstand atelier, Profiel profiel, GoedkeurRol rol)
    {
        var versie = atelier.VersieVan(profiel);
        if (atelier.Versie(versie) is not { } image || atelier.AantalTests(image) < Atelierstand.Tests || atelier.Intrekking(versie) is not null)
        {
            return Weiger(BerichtSoort.RegelNietKlaarVoorAkkoord);
        }

        return atelier.Akkoord(GoedkeurDoel.Profiel, profiel.Id, rol, vanaf: atelier.Gewisseld(profiel.Id)) is null
            ? null
            : Weiger(BerichtSoort.RegelAlBesloten);
    }

    private static OpdrachtResultaat? ProefWeigering(Atelierstand atelier, Profiel profiel, bool akkoord)
    {
        if (atelier.LaatsteProef(profiel.Id) is not { } proef)
        {
            return Weiger(BerichtSoort.RegelProefNietGestart);
        }

        if (akkoord && Atelierstand.Controlepunten(profiel, atelier.Staat.Apps)
            .Any(c => atelier.Vink(profiel.Id, c.Punt, c.Onderwerp) is not { Afgevinkt: true }))
        {
            return Weiger(BerichtSoort.RegelProefOnvolledig);
        }

        return atelier.Akkoord(GoedkeurDoel.Proefzitting, profiel.Id, GoedkeurRol.Examinator, vanaf: proef.Gestart) is null
            ? null
            : Weiger(BerichtSoort.RegelAlBesloten);
    }

    // Wie zelf een proefzitting doet of de versie wisselt, vervangt wat de voorbeeldweek later voor dit profiel had gepland.
    private static void VergeetGepland(Atelierboek boek, string profielId, DateTimeOffset nu)
    {
        boek.Proeven.RemoveAll(p => p.ProfielId == profielId && p.Gestart > nu);
        boek.Vinken.RemoveAll(v => v.ProfielId == profielId && v.Tijdstip > nu);
        boek.Akkoorden.RemoveAll(a => a.Doel != GoedkeurDoel.Imageversie && a.Onderwerp == profielId && a.Tijdstip > nu);
    }

    private static BerichtDto Licentievraag(string licentie, Examen examen) =>
        BerichtDto.Van(BerichtSoort.LogLicentieGevraagd, licentie, examen.Eigenaar);

    private static bool Gevraagd(IEnumerable<Logregel> logboek, Examen examen, BerichtDto vraag, DateTimeOffset nu) =>
        logboek.Any(l => l.ExamenId == examen.Id && l.Tijdstip <= nu
            && l.Bericht.Soort == vraag.Soort && l.Bericht.Argumenten.SequenceEqual(vraag.Argumenten));

    private static ProfielDto Kaart(Examenstand stand, Profiel profiel)
    {
        var atelier = stand.Atelier;
        var komende = atelier.Komende(profiel.Id).ToList();
        return new(
            profiel.Id,
            profiel.Naam,
            profiel.Gpu,
            profiel.Vcpu,
            profiel.GeheugenGb,
            SchijfGb,
            [.. profiel.Apps.Select(naam => atelier.App(naam) is { } app
                ? new ProfielAppDto(app.Volledig, app.VoertCodeUit, app.Licentie)
                : new ProfielAppDto(naam, false, LicentieVorm.Geen))],
            [.. atelier.Licenties(profiel).Select(atelier.Licentie)],
            profiel.Regels ?? Regels,
            profiel.Apps.Any(n => atelier.App(n) is { Licentieserver: true }),
            atelier.VersieVan(profiel),
            atelier.Profielakkoorden(profiel),
            atelier.Vriesdatum(profiel.Id),
            atelier.Bevroren(profiel.Id),
            Ontbreekt(stand, komende),
            komende.Count,
            profiel.GpuPool);
    }

    private static OntbreektDto? Ontbreekt(Examenstand stand, IReadOnlyList<Examen> komende)
    {
        foreach (var examen in komende)
        {
            if (stand.Atelier.OntbrekendeLicentie(examen) is { } tekort)
            {
                return new(
                    tekort.Naam,
                    examen.Naam,
                    examen.Dag,
                    examen.Start,
                    examen.Dag.AddDays(-Atelierstand.BevriesDagen),
                    examen.Eigenaar,
                    Gevraagd(stand.Beeld.Logboek, examen, Licentievraag(tekort.Naam, examen), stand.Nu));
            }
        }

        return null;
    }

    private static ProfielVersieDto ProfielVersie(Atelierstand atelier, Profiel profiel)
    {
        var huidig = atelier.VersieVan(profiel);
        var bevroren = atelier.Bevroren(profiel.Id);
        return new(
            profiel.Id,
            profiel.Naam,
            huidig,
            bevroren,
            [.. atelier.Versies
                .Where(v => v.Versie != huidig && atelier.Replicas(v) == Atelierstand.Regios && (!bevroren || IsOuder(v.Versie, huidig)))
                .Select(v => v.Versie)]);
    }

    private static VersieDto Regel(Examenstand stand, Imageversie versie)
    {
        var atelier = stand.Atelier;
        var gebruikers = atelier.Gebruikers(versie.Versie);
        var intrekking = atelier.Intrekking(versie.Versie);
        IReadOnlyList<HardwareKlasse> getest = atelier.AantalTests(versie) < Atelierstand.Tests
            ? []
            : versie.Hardware ?? [.. Enum.GetValues<HardwareKlasse>()];
        return new(
            versie.Versie,
            atelier.Status(versie),
            gebruikers.Any(p => atelier.Bevroren(p.Id)),
            atelier.Versieakkoorden(versie.Versie),
            atelier.Replicas(versie),
            getest,
            versie.Uitzondering is { } u && u.Dag <= stand.Vandaag ? new HardwareUitzonderingDto(u.Klasse, u.Persoon, u.Dag) : null,
            [.. gebruikers.Select(p => p.Naam)],
            versie.Aangevraagd,
            versie.Door,
            versie.Wijziging,
            intrekking?.Reden,
            intrekking?.Tijdstip,
            Melding(stand, versie),
            Keten(atelier, versie, gebruikers));
    }

    // Het incident van donderdag hoort bij de versie die Wiskunde B op dat moment gebruikt.
    private static BerichtDto? Melding(Examenstand stand, Imageversie versie)
    {
        var examen = stand.Gepubliceerd.FirstOrDefault(e => e.Id == IncidentDonderdag.ExamenId);
        if (examen is null || !Draaiboek.IncidentSpeelt(examen) || stand.Nu < IncidentDonderdag.Gezien(examen))
        {
            return null;
        }

        var profiel = stand.Atelier.Profiel(examen.ProfielId);
        return stand.Atelier.VersieVan(profiel, IncidentDonderdag.Gezien(examen)) == versie.Versie
            ? BerichtDto.Van(BerichtSoort.MeldingIncidentHardware, IncidentDonderdag.Id, "MATLAB")
            : null;
    }

    private static IReadOnlyList<VersieStapDto> Keten(Atelierstand atelier, Imageversie versie, IReadOnlyList<Profiel> gebruikers)
    {
        var gebouwd = atelier.IsGebouwd(versie);
        var tests = atelier.AantalTests(versie);
        var akkoordOp = atelier.GoedgekeurdOp(versie.Versie);
        var intrekking = atelier.Intrekking(versie.Versie);
        var gerepliceerdOp = akkoordOp?.AddMinutes(Atelierstand.Regios * Atelierstand.ReplicatieMinuten);
        var gerepliceerd = gerepliceerdOp <= atelier.Nu && (intrekking is null || intrekking.Tijdstip >= gerepliceerdOp);
        var bevroren = gebruikers.Where(p => atelier.Bevroren(p.Id)).Select(p => atelier.Vriesdatum(p.Id)).Min();
        var testenKlaar = tests == Atelierstand.Tests;

        return
        [
            new(VersieStap.Aangevraagd, StapStand.Gedaan, versie.Aangevraagd, null, null, [versie.Door]),
            new(VersieStap.Gebouwd, gebouwd ? StapStand.Gedaan : StapStand.Nu,
                gebouwd ? versie.Aangevraagd.AddMinutes(Atelierstand.BouwMinuten) : null, null, null, []),
            new(VersieStap.Getest, testenKlaar ? StapStand.Bewezen : gebouwd ? StapStand.Nu : StapStand.Gepland,
                testenKlaar ? versie.Aangevraagd.AddMinutes(Atelierstand.BouwMinuten + (Atelierstand.Tests * Atelierstand.TestMinuten)) : null,
                tests, Atelierstand.Tests, []),
            new(VersieStap.Goedgekeurd,
                akkoordOp is not null ? StapStand.Gedaan
                    : atelier.Status(versie) == VersieStatus.WachtOpAkkoord ? StapStand.Nu : StapStand.Gepland,
                akkoordOp, null, null,
                [.. atelier.Versieakkoorden(versie.Versie).Where(a => a.Stand == AkkoordStand.Akkoord).Select(a => a.Persoon!)]),
            new(VersieStap.Gerepliceerd,
                gerepliceerd ? StapStand.Gedaan : akkoordOp is not null && intrekking is null ? StapStand.Nu : StapStand.Gepland,
                gerepliceerd ? gerepliceerdOp : null,
                gerepliceerd ? Atelierstand.Regios : atelier.Replicas(versie), Atelierstand.Regios, []),
            new(VersieStap.Bevroren, bevroren is null ? StapStand.Gepland : StapStand.Gedaan,
                bevroren is { } dag ? Demotijd.Op(dag, TimeOnly.MinValue) : null, null, null, []),
        ];
    }

    private static CatalogusAppDto Catalogus(Atelierstand atelier, CatalogusApp app) => new(
        app.Naam,
        app.Versie,
        app.Licentie,
        app.Licentieserver,
        app.Poort,
        app.VoertCodeUit,
        atelier.Profielen.Count(p => p.Apps.Any(n => atelier.App(n) == app)),
        app.Aangevraagd is null ? AppStatus.Beschikbaar : AppStatus.Aangevraagd,
        app.Methode,
        app.NamedUserBevestigd);

    private static ProefzittingDto Zitting(Atelierstand atelier, Profiel profiel)
    {
        var proef = atelier.LaatsteProef(profiel.Id);
        var tot = proef?.Gestart.AddMinutes(Atelierstand.ProefMinuten);
        var punten = Atelierstand.Controlepunten(profiel, atelier.Staat.Apps)
            .Select(c => atelier.Vink(profiel.Id, c.Punt, c.Onderwerp) is { Afgevinkt: true } vink
                ? new ProefPuntDto(c.Punt, c.Onderwerp, true, vink.Door, vink.Tijdstip)
                : new ProefPuntDto(c.Punt, c.Onderwerp, false, null, null))
            .ToList();
        return new(
            profiel.Id,
            profiel.Naam,
            atelier.VersieVan(profiel),
            atelier.Vriesdatum(profiel.Id),
            atelier.Bevroren(profiel.Id),
            proef?.Gestart,
            tot,
            Atelierstand.ProefMinuten,
            tot > atelier.Nu ? (int)Math.Ceiling((tot.Value - atelier.Nu).TotalMinutes) : null,
            Atelierstand.ProefKosten,
            punten,
            [atelier.Akkoordstand(GoedkeurDoel.Proefzitting, profiel.Id, GoedkeurRol.Examinator, proef?.Gestart ?? atelier.Gewisseld(profiel.Id))],
            [.. atelier.Profielen.Select(p => new ProefProfielDto(p.Id, p.Naam))]);
    }
}
