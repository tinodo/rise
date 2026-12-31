using System.Text.Json.Serialization;
using Rise.Core.Cleanup;

namespace Rise.Core.Ports;

/// <summary>
/// Levert UTC-tijd zonder dat runtimecode de systeemklok rechtstreeks leest.
/// </summary>
public interface IClock
{
    /// <summary>
    /// Geeft de huidige monotone UTC-tijd voor de aanroep terug.
    /// Een implementatie mag de tijd nooit terugzetten.
    /// </summary>
    Task<DateTimeOffset> GetUtcNowAsync(
        CancellationToken cancellationToken);
}

/// <summary>
/// Resultaat van een voorwaardelijke plekupdate op basis van <c>Version</c>.
/// </summary>
public sealed record SeatClaimResult
{
    public SeatClaimResult(
        SeatClaimStatus status,
        Seat? currentSeat = null)
    {
        if (status == SeatClaimStatus.Succeeded
            && currentSeat is null)
        {
            throw new ArgumentException(
                "A successful claim must include the stored seat.",
                nameof(currentSeat));
        }

        Status = status;
        CurrentSeat = currentSeat;
    }

    /// <summary>
    /// De uitkomst: geslaagd, conflict, niet gevonden of grensoverschrijding.
    /// </summary>
    public SeatClaimStatus Status { get; }

    /// <summary>
    /// De opgeslagen plek na de update of bij het versieconflict.
    /// </summary>
    public Seat? CurrentSeat { get; }

    /// <summary>
    /// Geeft aan of de versievoorwaarde is geslaagd.
    /// </summary>
    public bool Succeeded => Status == SeatClaimStatus.Succeeded;
}

/// <summary>
/// Mogelijke uitkomsten van een voorwaardelijke opslagclaim.
/// </summary>
public enum SeatClaimStatus
{
    /// <summary>De plek is met exact de verwachte versie bijgewerkt.</summary>
    Succeeded,
    /// <summary>De verwachte versie kwam niet meer overeen; dit is geen fout.</summary>
    VersionConflict,
    /// <summary>De plek bestaat niet meer in het examen.</summary>
    NotFound,
    /// <summary>De examenbrede PI-14-pogingslimiet blokkeert de reservatie.</summary>
    AttemptLimitReached,
}

/// <summary>
/// Bewaard en claimt alle actuele toestanden van één examen.
/// </summary>
public interface ISeatStore
{
    /// <summary>
    /// Laadt de planmomentopname en de volledige actuele plek- en batchtoestand.
    /// </summary>
    Task<ReconcileExamState?> LoadExamAsync(
        string examId,
        CancellationToken cancellationToken);

    /// <summary>
    /// Geeft een stabiele lijst van plekken terug waarvan
    /// <see cref="Seat.NextActionAt"/> op of vóór <paramref name="utcNow"/> ligt.
    /// </summary>
    Task<IReadOnlyList<Seat>> GetDueSeatsAsync(
        string examId,
        DateTimeOffset utcNow,
        CancellationToken cancellationToken);

    /// <summary>
    /// Vervangt één plek alleen als de opgeslagen versie exact
    /// <paramref name="expectedVersion"/> is. De vervangende plek heeft een
    /// streng hogere versie. Een conflict is een normale uitkomst.
    /// </summary>
    Task<SeatClaimResult> TryReplaceSeatAsync(
        string examId,
        long expectedVersion,
        Seat replacement,
        CancellationToken cancellationToken);

    /// <summary>
    /// Werkt alleen batch- en poolbesluiten bij. Bestaande plekken worden
    /// niet overschreven; die updates lopen uitsluitend via
    /// <see cref="TryReplaceSeatAsync"/>.
    /// </summary>
    Task SaveDecisionStateAsync(
        string examId,
        IReadOnlyCollection<PoolKey> blockedPools,
        IReadOnlyCollection<ReconcileBatchRelease> batchReleases,
        CancellationToken cancellationToken);
}

/// <summary>
/// Opaque verwijzing naar een lopende Azure-bewerking.
/// De tekst wordt niet door de core geïnterpreteerd.
/// </summary>
public sealed record OperationReference
{
    public OperationReference(string value)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value);
        Value = value.Trim();
    }

    /// <summary>
    /// De door de adapter opgegeven bewerkings-URI of token.
    /// </summary>
    public string Value { get; }

    public override string ToString() => Value;
}

/// <summary>
/// Eén resterende resourceprovider-emmer uit `x-ms-ratelimit-remaining-resource`.
/// </summary>
public sealed record RemainingResourceCall(
    /// <summary>Exact policylabel zoals Azure het teruggeeft.</summary>
    string Policy,
    /// <summary>Resterend aantal aanroepen voor het policylabel.</summary>
    long Count);

/// <summary>
/// Eén response van een externe poort, inclusief throttle- en foutmetadata.
/// </summary>
public sealed record PortCallResult<T>
{
    public PortCallResult(
        bool succeeded,
        T? value = default,
        string? azureErrorCode = null,
        int? httpStatus = null,
        TimeSpan? retryAfter = null,
        long? remainingArmReadCalls = null,
        long? remainingArmWriteCalls = null,
        long? remainingArmDeleteCalls = null,
        IEnumerable<GovernorCallCost>? callCosts = null,
        IEnumerable<RemainingResourceCall>? remainingResourceCalls = null,
        string? azureErrorMessage = null,
        long? remainingArmGlobalWriteCalls = null)
    {
        if (retryAfter is { } delay && delay < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(retryAfter));
        }
        ValidateRemaining(
            remainingArmReadCalls,
            nameof(remainingArmReadCalls));
        ValidateRemaining(
            remainingArmWriteCalls,
            nameof(remainingArmWriteCalls));
        ValidateRemaining(
            remainingArmDeleteCalls,
            nameof(remainingArmDeleteCalls));
        ValidateRemaining(
            remainingArmGlobalWriteCalls,
            nameof(remainingArmGlobalWriteCalls));

        Succeeded = succeeded;
        Value = value;
        AzureErrorCode = azureErrorCode?.Trim();
        AzureErrorMessage = azureErrorMessage?.Trim();
        HttpStatus = httpStatus;
        RetryAfter = retryAfter;
        RemainingArmReadCalls = remainingArmReadCalls;
        RemainingArmWriteCalls = remainingArmWriteCalls;
        RemainingArmDeleteCalls = remainingArmDeleteCalls;
        RemainingArmGlobalWriteCalls = remainingArmGlobalWriteCalls;
        CallCosts = RecordLists.Copy(
            (callCosts ?? Array.Empty<GovernorCallCost>())
                .Select(call =>
                {
                    ArgumentNullException.ThrowIfNull(call);
                    if (call.Count <= 0)
                    {
                        throw new ArgumentException(
                            "Port call costs must be positive.",
                            nameof(callCosts));
                    }

                    return call;
                })
                .OrderBy(call => call.Kind)
                .ThenBy(call => call.Count));
        RemainingResourceCalls = RecordLists.Copy(
            (remainingResourceCalls ?? Array.Empty<RemainingResourceCall>())
                .Select(call =>
                {
                    ArgumentException.ThrowIfNullOrWhiteSpace(call.Policy);
                    if (call.Count < 0)
                    {
                        throw new ArgumentException(
                            "Remaining resource calls cannot be negative.",
                            nameof(remainingResourceCalls));
                    }

                    return call;
                })
                .OrderBy(call => call.Policy, StringComparer.Ordinal)
                .ThenBy(call => call.Count));
    }

    /// <summary>
    /// Waar wanneer de aanroep op het protocolniveau is geslaagd of geaccepteerd.
    /// Een aangemaakte asynchrone VM-bewerking kan geslaagd zijn terwijl de
    /// VM nog niet gereed is.
    /// </summary>
    public bool Succeeded { get; }

    /// <summary>
    /// De domeinuitkomst. Bij een fout of onzekere uitkomst kan deze leeg zijn.
    /// </summary>
    public T? Value { get; }

    /// <summary>
    /// Ongewijzigde Azure-foutcode, bijvoorbeeld <c>AllocationFailed</c>.
    /// </summary>
    public string? AzureErrorCode { get; }

    /// <summary>
    /// Ongewijzigde Azure-fouttekst; kan details bevatten die de code aanvullen.
    /// </summary>
    public string? AzureErrorMessage { get; }

    /// <summary>
    /// HTTP-status van de externe response, indien aanwezig.
    /// </summary>
    public int? HttpStatus { get; }

    /// <summary>
    /// Ongewijzigde wachttijd uit <c>Retry-After</c>.
    /// </summary>
    public TimeSpan? RetryAfter { get; }

    /// <summary>
    /// Resterende ARM-leesaanroepen uit de antwoordkoppen.
    /// </summary>
    public long? RemainingArmReadCalls { get; }

    /// <summary>
    /// Resterende ARM-schrijfaanroepen uit de antwoordkoppen.
    /// </summary>
    public long? RemainingArmWriteCalls { get; }

    /// <summary>
    /// Resterende ARM-verwijderaanroepen uit de antwoordkoppen.
    /// </summary>
    public long? RemainingArmDeleteCalls { get; }

    /// <summary>
    /// Resterende globale subscription-schrijfaanroepen uit
    /// `x-ms-ratelimit-remaining-subscription-global-writes`.
    /// </summary>
    public long? RemainingArmGlobalWriteCalls { get; }

    /// <summary>
    /// Feitelijk verbruikte aanroepsoorten voor de governor.
    /// </summary>
    public IReadOnlyList<GovernorCallCost> CallCosts { get; }

    /// <summary>
    /// Ongewijzigde onderdelen van `x-ms-ratelimit-remaining-resource`,
    /// bijvoorbeeld `Microsoft.Compute/PutVMSubscriptionMaximum`.
    /// </summary>
    public IReadOnlyList<RemainingResourceCall>
        RemainingResourceCalls
    { get; }

    private static void ValidateRemaining(
        long? value,
        string parameterName)
    {
        if (value < 0)
        {
            throw new ArgumentOutOfRangeException(parameterName);
        }
    }
}

/// <summary>
/// Verzoek om één plek met een deterministische naam aan te maken.
/// </summary>
public sealed record CreateSeatRequest(
    /// <summary>Examen waarvan de plek deel uitmaakt.</summary>
    string ExamId,
    /// <summary>De geclaimde plek; de versie en bewerkingsfase zijn leidend.</summary>
    Seat Seat);

/// <summary>
/// Verzoek om VM-waarnemingen van één subscription/regio te lezen.
/// </summary>
public sealed record ObserveVmsRequest(
    /// <summary>Examen dat wordt waargenomen.</summary>
    string ExamId,
    /// <summary>Subscription van de lijstaanroep.</summary>
    string SubscriptionId,
    /// <summary>Regio van de lijstaanroep.</summary>
    string Region,
    /// <summary>Namen van de actuele en oud-opgeslagen VM-pogingen.</summary>
    IReadOnlyCollection<string> VmNames);

/// <summary>
/// Verzoek om de status van één lopende bewerking op te vragen.
/// </summary>
public sealed record ObserveOperationRequest(
    /// <summary>VM-plek waarop de bewerking betrekking heeft.</summary>
    Seat Seat,
    /// <summary>Door de eerste aanmaak teruggegeven opaque bewerkingsverwijzing.</summary>
    OperationReference Operation);

/// <summary>
/// Verzoek om één VM en zijn NIC/schijf voor een plek te verwijderen.
/// </summary>
public sealed record DeleteSeatRequest(
    /// <summary>Examen waarvan de resource deel uitmaakt.</summary>
    string ExamId,
    /// <summary>Plek waarvoor de verwijdering is geclaimd.</summary>
    Seat Seat,
    /// <summary>Resources van de exacte te verwijderen poging.</summary>
    SeatResourceNames Resources);

/// <summary>
/// Verzoek om de resourcegroep van een examen te verwijderen.
/// </summary>
public sealed record DeleteResourceGroupRequest(
    /// <summary>Examen van de resourcegroep.</summary>
    string ExamId,
    /// <summary>Pool die subscription en regio van de groep bepaalt.</summary>
    PoolKey Pool,
    /// <summary>Deterministische naam van de resourcegroep.</summary>
    string ResourceGroupName);

/// <summary>
/// Uitkomst voor een directe VM-PUT of verwijderbewerking.
/// </summary>
public sealed record ComputeOperationResult(
    /// <summary>De bewerkingsverwijzing; leeg bij synchrone voltooiing.</summary>
    OperationReference? Operation,
    /// <summary>De best beschikbare waarneming op het moment van terugkeer.</summary>
    VmObservation? Observation);

/// <summary>
/// Azure Compute-poort voor idempotente VM-bewerkingen en list-waarneming.
/// </summary>
public interface IComputeGateway
{
    /// <summary>
    /// Start één idempotente create op de deterministische pleknaam.
    /// Een herhaling met dezelfde plek en poging moet dezelfde bewerking of
    /// een gelijkwaardige uitkomst opleveren.
    /// </summary>
    Task<PortCallResult<ComputeOperationResult>> CreateAsync(
        CreateSeatRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Leest alle gevraagde VM's in één lijstaanroep per subscription/regio.
    /// Ontbrekende namen zijn geen fout en geen verwijderbewijs.
    /// </summary>
    Task<PortCallResult<IReadOnlyList<VmObservation>>> ObserveAsync(
        ObserveVmsRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Vraagt uitsluitend de bestaande in-flight bewerking op.
    /// </summary>
    Task<PortCallResult<VmObservation?>> ObserveOperationAsync(
        ObserveOperationRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Verwijdert de exacte VM en afhankelijke compute-resources van een poging.
    /// Alleen een expliciet bevestigd resultaat telt als verwijderd.
    /// </summary>
    Task<PortCallResult<bool>> DeleteSeatAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Start de gecontroleerde verwijdering van één examen-resourcegroep.
    /// </summary>
    Task<PortCallResult<ComputeOperationResult>> DeleteResourceGroupAsync(
        DeleteResourceGroupRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// Verzoek om een VM te herstarten.
/// </summary>
public sealed record RestartVmRequest(
    /// <summary>Examen van de plek.</summary>
    string ExamId,
    /// <summary>Plek; de VM-naam komt uit de opgeslagen resources.</summary>
    Seat Seat,
    /// <summary>De boot die deze herstart moet opleveren; de eerste herstart is 1.</summary>
    int BootGeneration);

/// <summary>
/// Uitkomst van een aangenomen herstart.
/// </summary>
public sealed record RestartVmResult(
    /// <summary>De bewerking om te volgen; leeg als Azure meteen klaar was.</summary>
    OperationReference? Operation);

/// <summary>
/// Stand van een lopende VM-bewerking.
/// </summary>
public enum VmOperationState
{
    /// <summary>De bewerking loopt nog.</summary>
    InProgress,
    /// <summary>Azure voerde de bewerking uit.</summary>
    Succeeded,
    /// <summary>De bewerking is mislukt of geannuleerd.</summary>
    Failed,
}

/// <summary>
/// Waarneming van een VM-bewerking.
/// </summary>
public sealed record VmOperationObservation(
    /// <summary>Stand.</summary>
    VmOperationState State,
    /// <summary>UTC-moment van de waarneming.</summary>
    DateTimeOffset ObservedAtUtc,
    /// <summary>Foutcode van Azure bij <see cref="VmOperationState.Failed"/>.</summary>
    string? ErrorCode = null,
    /// <summary>Foutmelding van Azure bij <see cref="VmOperationState.Failed"/>.</summary>
    string? ErrorMessage = null);

/// <summary>
/// Verzoek om de Entra-login-extensie van een VM.
/// </summary>
public sealed record LoginExtensionRequest(
    /// <summary>Examen van de plek.</summary>
    string ExamId,
    /// <summary>Plek; de VM-naam komt uit de opgeslagen resources.</summary>
    Seat Seat);

/// <summary>
/// Stand van de Entra-login-extensie.
/// </summary>
public enum LoginExtensionState
{
    /// <summary>De extensie staat niet op de VM.</summary>
    NotFound,
    /// <summary>Azure zet de extensie nog neer of heeft nog geen eindstand.</summary>
    InProgress,
    /// <summary>De extensie meldt succes.</summary>
    Succeeded,
    /// <summary>De extensie is mislukt of geannuleerd.</summary>
    Failed,
}

/// <summary>
/// Waarneming van de Entra-login-extensie.
/// </summary>
public sealed record LoginExtensionObservation(
    /// <summary>Stand.</summary>
    LoginExtensionState State,
    /// <summary>UTC-moment van de waarneming.</summary>
    DateTimeOffset ObservedAtUtc,
    /// <summary>De melding van de extensie bij <see cref="LoginExtensionState.Failed"/>, voor de mens.</summary>
    string? ErrorMessage = null);

/// <summary>
/// De VM-stappen tussen aanmaken en registreren die geen script in de VM zijn:
/// de Entra-login-extensie en de herstart.
/// </summary>
public interface IVmLifecycleGateway
{
    /// <summary>
    /// Zet de Entra-login-extensie op de VM als zij er nog niet staat en geeft haar
    /// stand terug; een bestaande extensie wordt niet gewijzigd.
    /// </summary>
    Task<PortCallResult<LoginExtensionObservation>> AddLoginExtensionAsync(
        LoginExtensionRequest request,
        CancellationToken cancellationToken);

    /// <summary>Leest de stand van de extensie; wijzigt niets.</summary>
    Task<PortCallResult<LoginExtensionObservation>> ReadLoginExtensionAsync(
        LoginExtensionRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Vraagt een herstart. Azure dedupliceert dit niet: de aanroeper claimt de
    /// herstart eerst, en na een onbekende uitkomst (bijvoorbeeld HTTP 408) bepaalt
    /// de opstarttijd in de VM of zij herstartte. Geslaagd is alleen aangenomen, niet
    /// dat Windows weer draait.
    /// </summary>
    Task<PortCallResult<RestartVmResult>> RestartAsync(
        RestartVmRequest request,
        CancellationToken cancellationToken);

    /// <summary>Leest de stand van een aangenomen herstart.</summary>
    Task<PortCallResult<VmOperationObservation>> ObserveRestartAsync(
        OperationReference operation,
        CancellationToken cancellationToken);
}

/// <summary>
/// Verzocht K1-antwoord voor alle pools van één examen.
/// </summary>
public sealed record CapacityRequest(
    /// <summary>Examen voor het capaciteitsantwoord.</summary>
    string ExamId,
    /// <summary>Volledige, stabiel gesorteerde poolverzameling.</summary>
    IReadOnlyCollection<PoolKey> Pools,
    /// <summary>UTC-tijd van de tick die de frisheid vereist.</summary>
    DateTimeOffset RequiredAtUtc);

/// <summary>
/// Levert K1-rechten, quota, restricties en gelijkwaardigheidsgegevens.
/// </summary>
public interface ICapacityProvider
{
    /// <summary>
    /// Geeft één antwoord per gevraagde pool terug. Dubbele of conflicterende
    /// sleutels worden door de core geweigerd.
    /// </summary>
    Task<PortCallResult<IReadOnlyList<PoolCapacityAnswer>>> GetAsync(
        CapacityRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// Verzoek om AVD-sessionhost- en drainstatus voor VM-namen.
/// </summary>
public sealed record AvdObservationRequest(
    /// <summary>Examen van de session hosts.</summary>
    string ExamId,
    /// <summary>Plekken waarvan AVD-status nodig is.</summary>
    IReadOnlyCollection<Seat> Seats);

/// <summary>
/// AVD-observatie van één VM-name.
/// </summary>
public sealed record AvdObservation(
    /// <summary>Deterministische VM-name waarop de host is gebaseerd.</summary>
    string VmName,
    /// <summary>Waar als de sessionhost Available is zonder fatale healthwaarschuwing.</summary>
    bool SessionHostReady,
    /// <summary>Waar als de hier gerapporteerde drainstand expliciet is teruggelezen.</summary>
    bool DrainConfirmed,
    /// <summary>UTC-moment van deze AVD-waarneming.</summary>
    DateTimeOffset ObservedAtUtc,
    /// <summary>Sessionhostobject-ID; kan leeg zijn zolang registratie nog niet is gevonden.</summary>
    string? SessionHostObjectId = null,
    /// <summary>Werkelijke teruggelezen drainstand; true betekent dat nieuwe sessies zijn geblokkeerd.</summary>
    bool? DrainModeEnabled = null,
    /// <summary>Laatste hartslag die AVD noemt; leeg als er geen is gemeld.</summary>
    DateTimeOffset? LastHeartbeatUtc = null,
    /// <summary>
    /// Waar als gebruikers kunnen verbinden: Available of NeedsAssistance (alleen
    /// niet-fatale controles mislukt), met een ingestelde hartslaggrens ook met een
    /// verse hartslag.
    /// </summary>
    bool SessionHostUsable = false,
    /// <summary>Status zoals AVD die meldt, bijvoorbeeld Upgrading; alleen voor het log.</summary>
    string? Status = null,
    /// <summary>Namen van de mislukte healthchecks, gescheiden door komma's.</summary>
    string? FailedHealthChecks = null,
    /// <summary>Aantal gebruikerssessies op de sessionhost volgens AVD; leeg als AVD het niet meldt.</summary>
    int? Sessions = null);

/// <summary>
/// Leest de AVD-registratie en drainstatus zonder een AVD-schrijfactie uit te voeren.
/// </summary>
public interface IAvdGateway
{
    /// <summary>
    /// Geeft maximaal één waarneming per gevraagde VM-name terug.
    /// Een ontbrekende host betekent niet-bewijs, geen Azure-fout op zichzelf.
    /// </summary>
    Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        AvdObservationRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// Verzoek om de drainstand van één sessionhost te zetten.
/// </summary>
public sealed record AvdDrainRequest(
    /// <summary>Examen van de sessionhost.</summary>
    string ExamId,
    /// <summary>Exacte ARM-ID van het sessionhostobject.</summary>
    string SessionHostObjectId,
    /// <summary>Gewenste stand; true blokkeert nieuwe sessies.</summary>
    bool DrainModeEnabled);

/// <summary>
/// Teruggelezen drainstand van één sessionhost.
/// </summary>
public sealed record AvdDrainState(
    /// <summary>Sessionhostobject-ID.</summary>
    string SessionHostObjectId,
    /// <summary>Teruggelezen stand; true betekent dat nieuwe sessies zijn geblokkeerd.</summary>
    bool DrainModeEnabled,
    /// <summary>UTC-moment van het teruglezen.</summary>
    DateTimeOffset ObservedAtUtc);

/// <summary>
/// Verzoek om precies één sessionhostobject uit de host pool te verwijderen.
/// </summary>
public sealed record AvdSessionHostRemovalRequest(
    /// <summary>Examen van de sessionhost.</summary>
    string ExamId,
    /// <summary>Exacte ARM-ID van het sessionhostobject.</summary>
    string SessionHostObjectId,
    /// <summary>Ook verwijderen als er nog een gebruikerssessie is.</summary>
    bool Force = false);

/// <summary>
/// Verzoek om een registratietoken voor de host pool van een examen.
/// </summary>
public sealed record AvdRegistrationTokenRequest(
    /// <summary>Examen van de host pool.</summary>
    string ExamId,
    /// <summary>
    /// Gewenste geldigheid, zoals wave-duur plus marge. Korter dan Azure's minimum
    /// van één uur wordt het minimum; langer dan 27 dagen is ongeldig.
    /// </summary>
    TimeSpan Validity);

/// <summary>
/// Registratietoken. De waarde hoort niet in logs, journaal of opslag en gaat alleen
/// als protected parameter naar de VM; ToString en serialisatie laten haar weg.
/// </summary>
public sealed class AvdRegistrationToken
{
    public AvdRegistrationToken(string value, DateTimeOffset expiresAtUtc)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value);
        Value = value;
        ExpiresAtUtc = expiresAtUtc;
    }

    /// <summary>Het geheime token.</summary>
    [JsonIgnore]
    public string Value { get; }

    /// <summary>Verloopmoment volgens Azure.</summary>
    public DateTimeOffset ExpiresAtUtc { get; }

    public override string ToString() =>
        $"AVD registration token, expires {ExpiresAtUtc:O}";
}

/// <summary>
/// Wat een examensessie van het apparaat van de student mag gebruiken; standaard
/// niets. Dit zijn de instellingen van de host pool: toestaan werkt alleen als het
/// beleid in de VM (het image) het ook toestaat.
/// </summary>
public sealed record AvdExamRedirection(
    /// <summary>Klembord tussen apparaat en examen.</summary>
    bool Clipboard = false,
    /// <summary>Schijven van het apparaat.</summary>
    bool Drives = false,
    /// <summary>Printers van het apparaat.</summary>
    bool Printers = false,
    /// <summary>USB-, MTP/PTP-apparaten en COM-poorten.</summary>
    bool Devices = false,
    /// <summary>Camera.</summary>
    bool Camera = false,
    /// <summary>Microfoon.</summary>
    bool Microphone = false,
    /// <summary>Smartcards en WebAuthn-sleutels van het apparaat.</summary>
    bool SecurityKeys = false,
    /// <summary>Locatie van het apparaat.</summary>
    bool Location = false);

/// <summary>
/// De gewenste AVD-objecten van een examen: host pool, desktop-app-groep en workspace.
/// </summary>
public sealed record AvdExamObjectsRequest(
    /// <summary>Examen.</summary>
    string ExamId,
    /// <summary>Naam die de student ziet.</summary>
    string DisplayName,
    /// <summary>Toegestane omleidingen; null is niets.</summary>
    AvdExamRedirection? Redirection = null);

/// <summary>
/// Verzoek om de AVD-objecten van een examen te verwijderen.
/// </summary>
public sealed record AvdExamObjectsRemovalRequest(
    /// <summary>Examen.</summary>
    string ExamId,
    /// <summary>De host pool ook verwijderen als er nog session hosts in staan.</summary>
    bool Force = false);

/// <summary>
/// De AVD-objecten per examen. Wijzigt of verwijdert alleen objecten die de tag van
/// dat examen dragen. Toewijzing van de studentgroep hoort hier niet bij.
/// </summary>
public interface IAvdExamObjectsGateway
{
    /// <summary>
    /// Maakt ontbrekende objecten aan en herstelt afwijkende instellingen; geslaagd
    /// alleen als alle drie zo zijn teruggelezen.
    /// </summary>
    Task<PortCallResult<bool>> EnsureAsync(
        AvdExamObjectsRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Verwijdert workspace, app-groep en host pool in die volgorde; geslaagd alleen
    /// als een GET op elk van de drie 404 geeft.
    /// </summary>
    Task<PortCallResult<bool>> DeleteAsync(
        AvdExamObjectsRemovalRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// Een bevinding van de netwerkcontrole. Zonder regio geldt ze voor het hele examen.
/// </summary>
public sealed record ExamEgressFinding(
    /// <summary>Stabiele code.</summary>
    string Code,
    /// <summary>Uitleg zonder resource-ID's en adressen; mag in een openbaar logboek.</summary>
    string Message,
    /// <summary>Met een blokkerende bevinding schrijft de firewall niets.</summary>
    bool Blocking,
    /// <summary>De regio van het subnet, of null.</summary>
    string? Region = null);

/// <summary>Een subnet waarin het examen VM's mag plaatsen.</summary>
public sealed record ExamEgressSubnet(string Region, string SubnetResourceId);

/// <summary>Wat de centrale firewall voor een examen toelaat, en vanaf welke subnetten.</summary>
public sealed record ExamEgressRequest(
    string ExamId,
    Network.EgressRules Rules,
    IReadOnlyList<ExamEgressSubnet> Subnets);

/// <summary>
/// De internettoegang van een examen op de centrale Azure Firewall: standaard alles
/// dicht. Elk examen heeft een eigen regelgroep; andere groepen worden alleen gelezen.
/// Een mislukt resultaat betekent dat Azure niet te lezen of te schrijven was.
/// </summary>
public interface IExamEgressGateway
{
    /// <summary>Controleert subnetten, route, NSG en vreemde regels, zonder te schrijven.</summary>
    Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> CheckAsync(
        ExamEgressRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Controleert opnieuw en schrijft de regelgroep van het examen, niets bij een
    /// blokkerende bevinding. Geslaagd zonder blokkade: de groep is teruggelezen.
    /// </summary>
    Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> EnsureAsync(
        ExamEgressRequest request,
        CancellationToken cancellationToken);

    /// <summary>Verwijdert de regelgroep; geslaagd als een GET daarna 404 geeft.</summary>
    Task<PortCallResult<bool>> RemoveAsync(
        string examId,
        CancellationToken cancellationToken);
}

/// <summary>
/// Opruimen van een examen op basis van wat er in Azure staat, niet van wat een eerdere
/// run onthield.
/// </summary>
public interface IExamCleanupGateway
{
    /// <summary>
    /// De VM's, netwerkkaarten en OS-schijven in de resourcegroepen van het examen en de
    /// session hosts van zijn host pool; geslaagd alleen als alles is gelezen.
    /// </summary>
    Task<PortCallResult<ExamInventory>> ListAsync(
        string examId,
        CancellationToken cancellationToken);

    /// <summary>Verwijdert één resource; geslaagd als Azure klaar is of hij al weg was.</summary>
    Task<PortCallResult<bool>> DeleteAsync(
        ListedExamResource resource,
        CancellationToken cancellationToken);
}

/// <summary>
/// AVD-schrijfacties. Ze horen bij een geplande actie; een waarneming start er nooit een.
/// </summary>
public interface IAvdCommandGateway
{
    /// <summary>
    /// Zet de drainstand en leest hem terug; geslaagd alleen als de teruggelezen
    /// stand de gevraagde is.
    /// </summary>
    Task<PortCallResult<AvdDrainState>> SetDrainAsync(
        AvdDrainRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Verwijdert een sessionhost; geslaagd alleen als een GET op dezelfde ID
    /// daarna 404 geeft.
    /// </summary>
    Task<PortCallResult<bool>> RemoveSessionHostAsync(
        AvdSessionHostRemovalRequest request,
        CancellationToken cancellationToken);

    /// <summary>Maakt of vernieuwt het registratietoken van de host pool.</summary>
    Task<PortCallResult<AvdRegistrationToken>> IssueRegistrationTokenAsync(
        AvdRegistrationTokenRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Trekt het registratietoken in. Geslaagd betekent dat Azure de intrekking
    /// aannam, niet dat is aangetoond dat het oude token wordt geweigerd.
    /// </summary>
    Task<PortCallResult<bool>> RevokeRegistrationTokenAsync(
        string examId,
        CancellationToken cancellationToken);
}

/// <summary>
/// Verzoek om de in-guest gereedheidsproef te observeren.
/// </summary>
public sealed record ProbeObservationRequest(
    /// <summary>Examen waarvoor de proef geldt.</summary>
    string ExamId,
    /// <summary>Plekken waarvan alleen de actuele VM-proef nodig is.</summary>
    IReadOnlyCollection<Seat> Seats);

/// <summary>
/// Waarneming van één in-guest gereedheidsproef.
/// </summary>
public sealed record ProbeObservation(
    /// <summary>Deterministische VM-name waarop de proef hoorde.</summary>
    string VmName,
    /// <summary>Waar alleen bij een geldig, geslaagd bewijsdocument.</summary>
    bool Succeeded,
    /// <summary>UTC-moment waarop het bewijs geldig is waargenomen.</summary>
    DateTimeOffset ObservedAtUtc);

/// <summary>
/// Leest het resultaat van de in-guest gereedheidsproef.
/// </summary>
public interface IProbeGateway
{
    /// <summary>
    /// Geeft maximaal één actuele proef per gevraagde VM-name terug. Als nog
    /// geen proef loopt mag de adapter haar idempotent starten en daarna een
    /// onvolledige uitkomst teruggeven.
    /// </summary>
    Task<PortCallResult<IReadOnlyList<ProbeObservation>>> ObserveAsync(
        ProbeObservationRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// De stappen die in de VM worden uitgevoerd. Elke stap is één Run Command die
/// binnen de VM wacht en een klein vast rapport teruggeeft.
/// </summary>
public enum GuestStep
{
    /// <summary>Wacht op de uitkomst van de eerste start en de Entra-join.</summary>
    FirstStart,
    /// <summary>Wacht op het bewijs dat de allow list deze boot afdwingt.</summary>
    Enforcement,
    /// <summary>Registreert de VM in de host pool met register-host.ps1 uit het image.</summary>
    Register,
    /// <summary>Voert probe.ps1 uit het image uit.</summary>
    Probe,
}

/// <summary>
/// Eén aanroep van een stap. Poging, stap, boot en volgnummer bepalen samen de naam
/// van de Run Command; na <see cref="IGuestGateway.RemoveAsync"/> gebruikt de
/// aanroeper een nieuw volgnummer.
/// </summary>
public sealed record GuestStepRequest(
    /// <summary>Examen van de plek.</summary>
    string ExamId,
    /// <summary>Plek; de VM-naam en het pogingnummer komen uit de opgeslagen resources.</summary>
    Seat Seat,
    /// <summary>Stap.</summary>
    GuestStep Step,
    /// <summary>Aantal herstarts binnen deze poging; begint bij 0.</summary>
    int BootGeneration,
    /// <summary>Volgnummer van de aanroep van deze stap in deze boot; begint bij 1.</summary>
    int Call = 1);

/// <summary>
/// Verzoek om een stap te starten.
/// </summary>
public sealed record GuestStartRequest(
    /// <summary>Welke aanroep.</summary>
    GuestStepRequest Key,
    /// <summary>
    /// Hoe lang de stap binnen de VM op haar uitkomst wacht; null is de standaard van
    /// de stap. De probe wacht niet.
    /// </summary>
    TimeSpan? GuestWait = null,
    /// <summary>Alleen voor <see cref="GuestStep.Register"/>: het token van de host pool.</summary>
    AvdRegistrationToken? RegistrationToken = null);

/// <summary>
/// Uitkomst van het starten van een stap.
/// </summary>
public enum GuestStartOutcome
{
    /// <summary>Azure nam de Run Command aan.</summary>
    Submitted,
    /// <summary>De Run Command van deze aanroep bestond al; er is niets gewijzigd.</summary>
    AlreadyExists,
}

/// <summary>
/// Wat er over een stap te lezen is.
/// </summary>
public enum GuestReadState
{
    /// <summary>De Run Command bestaat niet.</summary>
    NotFound,
    /// <summary>De stap loopt nog of Azure meldt nog geen eindstand.</summary>
    Running,
    /// <summary>De Run Command eindigde zonder dat het script is begonnen.</summary>
    NeverStarted,
    /// <summary>Het script is begonnen maar schreef geen rapport.</summary>
    NoReport,
    /// <summary>Er is een rapport dat niet aan het vaste formaat voldoet; het telt niet.</summary>
    InvalidReport,
    /// <summary>Er is een geldig rapport.</summary>
    Reported,
}

/// <summary>
/// Uitslag die de stap zelf meldt.
/// </summary>
public enum GuestStepStatus
{
    /// <summary>De stap is geslaagd.</summary>
    Ok,
    /// <summary>De uitkomst staat nog niet vast; later opnieuw vragen kan helpen.</summary>
    Pending,
    /// <summary>De stap is mislukt; <see cref="GuestReport.Reason"/> noemt de code.</summary>
    Failed,
}

/// <summary>
/// Vaste feiten per stap; alleen codes, tijden en ID's, nooit vrije tekst of geheimen.
/// </summary>
public abstract record GuestFacts;

/// <summary>Feiten van <see cref="GuestStep.FirstStart"/>.</summary>
public sealed record FirstStartFacts(
    /// <summary>Uitslag van de eerste start: success, failed, running of missing.</summary>
    string FirstBoot,
    /// <summary>Waar als dsregcmd de VM als Entra-joined meldt.</summary>
    bool EntraJoined,
    /// <summary>Tenant-ID volgens dsregcmd; leeg zonder join.</summary>
    string TenantId,
    /// <summary>Device-ID volgens dsregcmd; een melding, geen grond om te verwijderen.</summary>
    string DeviceId,
    /// <summary>Waar als een deel van het beleid pas na een herstart actief wordt.</summary>
    bool PendingReboot) : GuestFacts;

/// <summary>Feiten van <see cref="GuestStep.Enforcement"/>.</summary>
public sealed record EnforcementFacts(
    /// <summary>Bewijs voor deze boot: proven, never, error, pending of absent.</summary>
    string Proof,
    /// <summary>Seconden na de opstart tot de eerste blokkade, als die er was.</summary>
    int? BlockedAfterSeconds,
    /// <summary>Herstelstap die de blokkade opleverde, als die nodig was.</summary>
    string? RepairedBy) : GuestFacts;

/// <summary>Feiten van <see cref="GuestStep.Register"/>.</summary>
public sealed record RegisterFacts(
    /// <summary>Waar als register-host.ps1 de registratie bevestigde.</summary>
    bool Registered) : GuestFacts;

/// <summary>Feiten van <see cref="GuestStep.Probe"/>, overgenomen uit probe.ps1.</summary>
public sealed record ProbeFacts(
    /// <summary>Waar als alle controles van de probe slaagden.</summary>
    bool Ready,
    /// <summary>Versie van het image.</summary>
    string? ImageVersion,
    /// <summary>Windows-build.</summary>
    string? WindowsBuild,
    /// <summary>Profiel van het examen.</summary>
    string? Profile,
    /// <summary>Codes van de mislukte controles, hoogstens twintig.</summary>
    IReadOnlyList<string> Reasons) : GuestFacts;

/// <summary>
/// Het gelezen rapport van een stap.
/// </summary>
public sealed record GuestReport(
    /// <summary>Stap.</summary>
    GuestStep Step,
    /// <summary>Uitslag.</summary>
    GuestStepStatus Status,
    /// <summary>Exitcode van het script uit het image, of 0, 1 of 3 voor de wachtstappen.</summary>
    int ExitCode,
    /// <summary>Korte code; leeg als er niets te melden is.</summary>
    string Reason,
    /// <summary>Opstarttijd van Windows volgens de VM.</summary>
    DateTimeOffset? BootTime,
    /// <summary>Feiten van de stap.</summary>
    GuestFacts Facts);

/// <summary>
/// Waarneming van één aanroep van een stap.
/// </summary>
public sealed record GuestObservation(
    /// <summary>Wat er te lezen is.</summary>
    GuestReadState State,
    /// <summary>UTC-moment van de waarneming.</summary>
    DateTimeOffset ObservedAtUtc,
    /// <summary>Gevuld bij <see cref="GuestReadState.Reported"/>.</summary>
    GuestReport? Report = null,
    /// <summary>De executionState van Azure, voor het journaal.</summary>
    string? ExecutionState = null);

/// <summary>
/// De stappen in de VM. Starten en verwijderen horen bij een geplande actie; lezen
/// start nooit iets.
/// </summary>
public interface IGuestGateway
{
    /// <summary>
    /// Start de stap als de Run Command van deze aanroep nog niet bestaat. Geslaagd
    /// betekent dat Azure haar kent, niet dat het script al loopt.
    /// </summary>
    Task<PortCallResult<GuestStartOutcome>> StartAsync(
        GuestStartRequest request,
        CancellationToken cancellationToken);

    /// <summary>Leest de stand en het rapport; start en wijzigt niets.</summary>
    Task<PortCallResult<GuestObservation>> ReadAsync(
        GuestStepRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Verwijdert de Run Command van deze aanroep; geslaagd als Azure de verwijdering
    /// aannam of de Run Command al weg was.
    /// </summary>
    Task<PortCallResult<bool>> RemoveAsync(
        GuestStepRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// Verzoek om een Entra-apparaat op de exacte opgeslagen identiteit op te ruimen.
/// </summary>
public sealed record DeleteIdentityRequest(
    /// <summary>Examen waartoe de plek hoort.</summary>
    string ExamId,
    /// <summary>Plek met de opruimintentie.</summary>
    Seat Seat,
    /// <summary>Resources van de poging waarvan VM-verwijdering al is bevestigd.</summary>
    SeatResourceNames Resources,
    /// <summary>Exact object-ID van het Entra-apparaat; mag nooit uit de naam worden afgeleid.</summary>
    string IdentityObjectId);

/// <summary>
/// Verzoek om de definitieve uitkomst van een Entra-verwijdering te controleren.
/// </summary>
public sealed record ObserveIdentityRequest(
    /// <summary>Examen dat wordt gecontroleerd.</summary>
    string ExamId,
    /// <summary>
    /// Resources waarvan het apparaatobject moet worden gevonden of bevestigd verwijderd.
    /// De adapter mag zoeken op de naam, maar nooit verwijderen zonder object-ID.
    /// </summary>
    IReadOnlyCollection<SeatResourceNames> Resources);

/// <summary>
/// Entra-verwijderingsbewijs voor één VM-name.
/// </summary>
public sealed record IdentityObservation(
    /// <summary>Deterministische VM-name als zoekhulp; verwijderen gebeurt niet alleen op naam.</summary>
    string VmName,
    /// <summary>Waar als het opgeslagen object-ID expliciet is bevestigd verwijderd.</summary>
    bool DeletionConfirmed,
    /// <summary>UTC-moment van de bevestiging.</summary>
    DateTimeOffset ObservedAtUtc,
    /// <summary>Exact object-ID wanneer gevonden; verplicht vóór een delete.</summary>
    string? IdentityObjectId = null,
    /// <summary>Waar als apparaatregistratie en verplichte groepsleden zijn bevestigd.</summary>
    bool GroupMembershipConfirmed = false);

/// <summary>
/// Verwijdert en verifieert Entra-objecten die bij bevestigde VM-verwijdering horen.
/// </summary>
public interface IIdentityGateway
{
    /// <summary>
    /// Onwaar als deze adapter geen apparaten verwijdert. De engine laat het
    /// apparaat dan voor een persoon staan en meldt het nooit als verwijderd.
    /// </summary>
    bool RemovesDevices => true;

    /// <summary>
    /// Verwijdert uitsluitend op het in de seat/adapteropslag gekoppelde object-ID.
    /// Een naam alleen is nooit voldoende autorisatie.
    /// </summary>
    Task<PortCallResult<bool>> DeleteAsync(
        DeleteIdentityRequest request,
        CancellationToken cancellationToken);

    /// <summary>
    /// Bevestigt dat elk eerder aangewezen apparaatobject daadwerkelijk ontbreekt.
    /// </summary>
    Task<PortCallResult<IReadOnlyList<IdentityObservation>>> ObserveAsync(
        ObserveIdentityRequest request,
        CancellationToken cancellationToken);
}

/// <summary>
/// Schrijft reconciliatiegebeurtenissen nadat een plaatsclaim is bevestigd.
/// </summary>
public interface IEventSink
{
    /// <summary>
    /// Schrijft de gebeurtenissen stabiel en volledig. De implementatie moet
    /// herhaling idempotent of via een stabiele gebeurtenissleutel verwerken.
    /// </summary>
    Task WriteAsync(
        IReadOnlyList<ReconcileEvent> events,
        CancellationToken cancellationToken);
}
