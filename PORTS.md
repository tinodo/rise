# RISE B1c-ii poortcontract

Dit document beschrijft de BCL-poorten in `Rise.Core.Ports` die door Azure-
adapters moeten worden geïmplementeerd. De pure planner/reconciler leest geen
Azure en kent geen netwerk. `TickRunner` in `Rise.Core.Runtime` is de enige
schil die deze poorten aanroept.

## Algemene contracten

- Alle poortmethoden zijn asynchroon, accepteren een `CancellationToken` en
  retourneren een `Task`.
- Een protocol- of Azure-fout wordt niet als uitzondering teruggegeven. Gebruik
  `PortCallResult<T>.Succeeded=false` met de oorspronkelijke foutcode,
  fouttekst, HTTP-status, `Retry-After` en limiterende antwoordkoppen.
- Een uitzondering is gereserveerd voor niet-protocolfouten, zoals een
  programmeerfout, onherstelbare serialisatiefout of annulering. Annulering
  verlaat de methode via `OperationCanceledException`.
- `PortCallResult<T>.CallCosts` bevat de werkelijk verbruikte
  `GovernorCallCost`-soorten. Deze lijst mag niet anders worden afgekort of
  hernoemd dan in `GovernorCallKind`.
- `PortCallResult<T>.RemainingResourceCalls` bewaart de onderdelen van
  `x-ms-ratelimit-remaining-resource` als exact policylabel + aantal. Voor
  actuele Compute Put/Update/Delete-subscriptionlabels mag de governor deze
  alleen gebruiken om het lokale saldo te verlagen.
- Alle tijden zijn UTC. Geen implementatie mag lokale tijd of `DateTime.Now`
  gebruiken.
- Een `PUT`, een `POST` naar een Azure-bewerking en een delete moeten
  idempotent zijn. De core herhaalt een create op dezelfde VM-name en attempt
  nadat een response onzeker of te laat is.

## `IClock`

### `GetUtcNowAsync`

Geeft de huidige monotone UTC-tijd. Een implementatie mag de tijd nooit
achteruit laten lopen. De productie-implementatie leest alleen hier de
systeemklok; tests gebruiken `VirtualClock` en zetten de tijd expliciet.

## `ISeatStore`

### `LoadExamAsync`

Laadt één complete `ReconcileExamState`: plan, actuele Seat-rijen, geblokkeerde
pools en batchvrijgaven. De lijst wordt stabiel gesorteerd door seatnummer.

### `GetDueSeatsAsync`

Geeft plekken met `nextActionAt == null` of `nextActionAt <= utcNow`. De order is
oplopend op `SeatNumber`. Deze methoden mogen geen toestand wijzigen.

### `TryReplaceSeatAsync`

Dit is de enige plekclaim:

1. lees de opgeslagen Seat,
2. vergelijk exact op `expectedVersion`,
3. schrijf alleen bij een match,
4. de replacement krijgt een streng hogere `Version`.

`VersionConflict` en `NotFound` zijn normale signalen; `TickRunner` slaat de
actie over en gooit geen fout. `Succeeded` bevat de werkelijk opgeslagen Seat.
Een adapter gebruikt hiervoor bijvoorbeeld ETag `If-Match`, maar de port kiest
geen opslagtechnologie.
`AttemptLimitReached` is een additief, normaal signaal: de Seat-versie zou
meteen het examenbrede PI-14-pogingsplafond overschrijden. Ook dit is geen
gateway- of opslagfout.

### `SaveDecisionStateAsync`

Schrijft alleen blocked-poolbesluiten en batchvrijgaven. Geen Seat wordt
overschreven. Seat-updates gaan uitsluitend door `TryReplaceSeatAsync`.

## `IComputeGateway`

### `CreateAsync`

Ontvangt `CreateSeatRequest` met de al geclaimde Seat. Maak NIC, VM en
afhankelijke resources op de deterministische namen uit `Seat.Resources`.
Hergebruik nooit een lagere attempt.
De voorafgaande claim blijft `BeforeCreate` (of `RetryScheduled` bij een
herhaling); hij is dus geen bewijs dat de PUT is begonnen. Zo kan een crash
of annulering tussen claim en gateway-call dezelfde naam veilig opnieuw
aanbieden. `CreateSubmitted` wordt pas na een teruggekeerde call vastgelegd.

Bij acceptatie:

- zet `Succeeded=true`;
- geef `ComputeOperationResult.Operation` terug zodra Azure asynchroon werkt;
- vul alleen `Observation` als er al een betrouwbare VM-waarneming is;
- geef alle feitelijke call costs en beschikbare ARM remaining-headers terug.

Een herhaling met dezelfde plek/attempt/name is toegestaan en moet
idempotent zijn. Een time-out, 429 of 5xx is ongewis: de implementatie mag niet
aannemen dat er geen VM bestaat.
Als een response is teruggekomen, slaat de runtime vóór verdere verwerking de
originele foutmetadata samen met `CreateSubmitted` op. Een crash na die save
kan daardoor dezelfde bekende uitkomst herhalen zonder een tweede PUT.

### `ObserveAsync`

Leest alle VM-names uit `ObserveVmsRequest` in één lijstaanroep per
subscription/regio. Een ontbrekende VM in de lijst is **geen** fout en **geen**
bewijs dat een VM is verwijderd. De result bevat `VmObservation`-records met
`provisioningState`, `powerState`, foutdata en tijd. Eventuele
verwijderbevestiging moet expliciet `DeletionConfirmed=true` zijn.
De namen kunnen uit meerdere pogingen van dezelfde Seat komen. De runner
groepeert iedere poging op de in `SeatResourceNames.Pool` opgeslagen
subscription en regio; een oude poging mag niet als request in de regio van
de actieve vervangende poging verschijnen.

### `ObserveOperationAsync`

Vraagt alleen de bewerkingsverwijzing uit `OperationReference` op. De core
gebruikt dit pas nadat een eerdere create is geclaimd en nog geen VM in de
lijstwaarneming is gevonden.

### `DeleteSeatAsync`

Verwijdert de exacte resources van `DeleteSeatRequest.Resources`. Alleen
`Succeeded=true, Value=true` is een bevestigde verwijdering. Een lege lijst of
een request-time-out is geen bewijs.

### `DeleteResourceGroupAsync`

Start de gecontroleerde delete van één examen-resourcegroep. De port wordt in
deze stap aangeboden voor de latere adapter; de huidige B1c-ii-0 runtime stuurt
nog alleen per-plek delete omdat de reconciler die actie produceert.

## `ICapacityProvider`

### `GetAsync`

Levert voor elke `CapacityRequest.Pools`-sleutel één `PoolCapacityAnswer`.
Antwoorden bevatten de bestaande K1-velden: entitlement, restricties, quota,
replica, subnet, residency, equivalence class, prijs en geldigheid. Dubbele of
conflicterende antwoorden worden door de core geweigerd. De provider moet de
geleverde `RequiredAtUtc` gebruiken om geldigheid eerlijk te beoordelen.

## `IAvdGateway`

### `ObserveAsync`

Geeft per gevraagde VM maximaal één `AvdObservation`. `SessionHostReady=true`
betekent `Available` zonder fatale healthwaarschuwing.
`DrainConfirmed=true` betekent dat `DrainModeEnabled` expliciet is teruggelezen.
`DrainModeEnabled=true` blokkeert nieuwe sessies; `false` laat ze toe.
Registratie vraagt `true`, Ready vraagt `false`. Een ontbrekende host betekent alleen nog geen
bewijs. `SessionHostObjectId` wordt opgeslagen voor later beheer.
`LastHeartbeatUtc` is de laatste hartslag die AVD noemt.

`AzureAvdGateway` leest de sessionhosts van de host pool van het examen. Ready
vraagt status `Available`, geen mislukte controle en een verse hartslag; met
`AcceptNeedsAssistance` telt ook `NeedsAssistance`. `SessionHostUsable` is
`Available` of `NeedsAssistance` met een verse hartslag: daarop kunnen
gebruikers verbinden. De adapter schrijft niets.

B1c-ii-0 voegt geen AVD-schrijfactie toe voor drain-inschakeling; die action
wordt pas afzonderlijk ontworpen als de reconciler haar produceert.

## `IAvdCommandGateway`

De AVD-schrijfacties, los van de waarneming. `AzureAvdCommandGateway` doet ze
zonder automatische herhaling. De runner gebruikt drain en token bij de
host-stappen; een session host verwijderen doet hij nog niet.

- `SetDrainAsync` zet `allowNewSession` en leest de stand terug. Wijkt die af,
  dan is de uitkomst `DrainNotConfirmed`.
- `RemoveSessionHostAsync` verwijdert op de exacte sessionhost-ID uit de host
  pool van het examen; een ID van een andere pool wordt geweigerd. `Force` voegt
  `force=true` toe. Klaar pas als een GET op dezelfde ID 404 geeft, anders
  `SessionHostStillPresent`.
- `IssueRegistrationTokenAsync` maakt of vernieuwt het token van de host pool.
  De gevraagde geldigheid is minstens 65 minuten (Azure's minimum is een uur) en
  hoogstens 27 dagen. `AvdRegistrationToken.Value` komt niet in `ToString` of
  JSON; de aanroeper geeft haar alleen als protected parameter aan de VM.
- `RevokeRegistrationTokenAsync` trekt het token in. Dat Azure daarna het oude
  token weigert, heeft geen run aangetoond.

## `IAvdExamObjectsGateway`

De AVD-objecten per examen: een gepoolde host pool met één sessie per VM, een
desktop-app-groep en een workspace. `AzureAvdExamObjectsGateway` maakt, herstelt
en verwijdert ze; `AzureAvdExamObjects` geeft de drie ID's, de regio van de
metadata en eventuele extra tags. De runner roept de poort nog niet aan, en de
toewijzing van de studentgroep hoort er niet bij.

- De objecten dragen de tag `rise-exam`. Zonder die tag van dit examen wijzigt of
  verwijdert de adapter niets (`AvdObjectNotOwned`).
- `EnsureAsync` maakt wat ontbreekt en leest alles terug. Een ander type, een
  andere regio of een app-groep van een andere pool is `AvdObjectConflict`; een
  afwijkende naam, workspacekoppeling of omleiding wordt met PATCH hersteld.
  Een bestaande host pool wordt nooit opnieuw met PUT geschreven.
- Omleidingen (`AvdExamRedirection`) staan standaard dicht: klembord, schijven,
  printers, USB-, PnP- en COM-apparaten, camera, microfoon,
  beveiligingssleutels en locatie. Elke instelling staat uitgeschreven, omdat
  Azure een deel standaard openzet. Toestaan werkt alleen als het beleid in de
  VM (het image) het ook toestaat. Het geluid uit het examen blijft op de
  standaard van AVD.
- `DeleteAsync` verwijdert workspace, app-groep en host pool in die volgorde en
  is pas klaar als een GET op elk 404 geeft. `Force` geldt alleen voor de host
  pool, voor als er nog session hosts in staan.

## `IGuestGateway`

Wat in de VM gebeurt, per stap: `FirstStart` (eerste start en Entra-join),
`Enforcement` (de kanarie bij het opstarten heeft AppLocker voor deze opstart
bewezen), `Register` (`register-host.ps1` registreert de VM in de host pool) en
`Probe`. `AzureGuestGateway` zet per aanroep één Run Command met een dun
startscript op de VM; het wachten gebeurt in de VM. De runner start en leest de
stappen; `RemoveAsync` gebruikt hij niet.

- `StartAsync` leest eerst: bestaat de opdracht al, dan `AlreadyExists` zonder
  PUT. Elke stap, poging, opstart en aanroep heeft een eigen naam
  (`rise-<stap>-a<poging>-b<opstart>-c<aanroep>`); na verwijderen geeft de
  aanroeper een nieuw volgnummer.
- Alleen `Register` neemt een token aan en stuurt het uitsluitend als protected
  parameter. Een verlopen token geeft `RegistrationTokenExpired` zonder
  Azure-aanroep.
- `GuestWait` is 0 tot 60 minuten; standaard: eerste start 25, AppLocker 14,
  registratie 5 (wachten op de kanarie). De probe wacht niet.
- `ReadAsync` leest alleen: `NotFound`, `Running`, `NeverStarted` (het script
  begon niet), `NoReport`, `InvalidReport` of `Reported`.
- Het rapport is de laatste regel `RISE-REPORT {json}`: vast formaat, kleiner dan
  3500 bytes, zonder vrije tekst. `ok` telt alleen met afsluitcode 0 en de
  bijbehorende geslaagde feiten. Een gemelde device-ID is nooit een grond om te
  verwijderen.
- `RemoveAsync` verwijdert de opdracht; ook 404 telt als geslaagd.

## `IVmLifecycleGateway`

De twee Azure-acties tussen het maken van de VM en het eerste gebruik: de
extensie `AADLoginForWindows` en een herstart. `AzureVmLifecycleGateway`
implementeert de poort. De runner gebruikt haar bij de host-stappen.

- `AddLoginExtensionAsync` leest eerst: bestaat de extensie al, dan geeft het de
  toestand terug zonder PUT. Anders volgt één PUT met dezelfde body als in de
  proefruns.
- `ReadLoginExtensionAsync`: `NotFound`, `InProgress`, `Succeeded` of `Failed`
  met de eerste foutmelding (maximaal 500 tekens).
- `RestartAsync` stuurt precies één POST en geeft de bewerking-URI terug, als
  Azure die meegeeft. Bij een time-out (408) is onbekend of de herstart is
  aangenomen.
- `ObserveRestartAsync` leest die bewerking: `InProgress`, `Succeeded` of
  `Failed` met foutcode. Een geslaagde bewerking bewijst niet dat Windows opnieuw
  is opgestart; dat bewijs is de opstarttijd die de VM zelf meldt.

## `IProbeGateway`

### `ObserveAsync`

Leest het actuele in-guest bewijs per VM-name. `Succeeded=true` mag alleen
worden gezet voor een geldig bewijsdocument dat bij de probeversie en poging
hoort. Bij `avd.enabled=false` is een draaiende VM pas `Ready` als deze proef is
geslaagd. Bestaat nog geen actieve proef, dan mag de adapter haar idempotent
starten en eerst een niet-volledige waarneming teruggeven.
`TickRunner` reserveert conservatief per gevraagde plek één ARM-write en één
Compute-Update-call omdat die read ook de Run Command kan starten.
De request bevat een stabiel gesorteerde, uitvoerbare deelverzameling: bij
een te kleine ARM-write-emmer worden alleen de grootste toegestane prefix en
later de rest verwerkt. Daarnaast blijft minimaal de volledige governorruimte
voor één create beschikbaar. De adapter mag niet aannemen dat alle due Seats
in één request zitten. Een Seat die niet in een deelrequest zat blijft
"niet waargenomen"; dat is geen readiness-verlies.

## `IIdentityGateway`

### `ObserveAsync`

Zoekt het Entra-apparaat dat bij de resource-name hoort en retourneert het
exacte object-ID. Zoeken op naam is toegestaan voor reconstructie en
verificatie. Verwijdering is dat niet.

`GroupMembershipConfirmed=true` betekent dat apparaatregistratie en verplichte
groepslidmaatschap zijn gecontroleerd; zonder dit bewijs wordt een AVD-plek
niet `Ready`. `DeletionConfirmed=true` betekent dat het opgeslagen object-ID expliciet is
gecontroleerd en ontbreekt. Een naam die niet wordt gevonden is pas bewijs als
de adapter tegelijk vastlegt dat hij op het juiste examenobject zoekt.

### `DeleteAsync`

Verwijdert uitsluitend op `DeleteIdentityRequest.IdentityObjectId`. Een naam,
VM-name of attempt is nooit voldoende. De delete wordt pas aangeroepen nadat
VM-verwijdering is bevestigd. Alleen `Succeeded=true, Value=true` bevestigt
voltooiing.
Het object-ID is dat van de resources/attempt in het request. Een actieve
nieuwere attempt mag nooit het object-ID voor een oudere cleanup leveren.
De core kan die exacte ID, plus AVD-/operation references, per cleanup-intent
bewaren; de adapter hoeft geen referentie uit de actieve poging te lenen.

## `IEventSink`

### `WriteAsync`

Schrijft alleen events die bij een geslaagde Seat-claim horen. Events bevatten
tijd, examen, seat, versie, overgang, volledige foutclassificatie, laddertrap
en regel/parameter. Een event moet een stabiele deduplicatiecode krijgen uit
de combinatie examen + seat + versie + actie + ladder; een implementatie moet
een herhalende write idempotent verwerken.

## `TickRunner` volgorde

1. Lees de UTC-tijd op `IClock`.
2. Laad het examen en de aan-de-beurt Seats.
3. Lees K1, VM's, in-flight bewerkingen, AVD/probe en noodzakelijke
   identity-status.
4. Roep `Reconciler.Decide` één keer aan.
5. Verwerk acties op deadline/seatnummer en met maximaal de ingestelde
   gelijktijdigheid.
6. Laat de pure reconciler de governorpermit bepalen; alleen zo'n actie wordt
   in de store geclaimd op `Version`.
7. Controleer vóór iedere gateway-call opnieuw het gemeten tickbudget, verse
   K1 voor een PUT en een reeds toegepaste governorblokkade zonder opnieuw te
   debiteren.
8. Voer hoogstens één externe gatewayactie uit na de claim. Bij een create
   blijft die claim vóór de PUT in `BeforeCreate`/`RetryScheduled`.
9. Leg na een teruggekeerde response `CreateSubmitted`, operation reference
   en, bij een fout, de oorspronkelijke fout opnieuw voorwaardelijk vast.
10. Schrijf een create-event pas nadat de gateway-call is teruggekeerd; alleen
    de reeds geslaagde pre-PUT-claim is niet voldoende.
11. Schrijf alleen events van geslaagde claims en herhaalbare follow-upclaims.
12. Stop met plannen van nieuw gatewaywerk zodra het gemeten klokbudget
    (standaard 25 seconden) is verstreken.

Als één pure reconcile-tick meerdere uitsluitend lokale overgangen voor
dezelfde Seat produceert, wordt hun eindtoestand één atomische claim. Een
externe gatewayactie krijgt altijd een eigen voorafgaande claim; op die manier
bestaat er geen ongeclaimde call en geen dubbele claim voor dezelfde Seat.

Bij een crash of annulering vóór het einde van de gateway-call blijft de Seat
in de pre-PUT-fase. De volgende tick herhaalt dezelfde deterministische PUT
na naamopzoek. Bij een teruggekeerde response blijft de Seat in
`CreateSubmitted`; een 429 volgt `Retry-After`; 5xx/time-out zoekt eerst de
deterministische VM-name/operation reference, adopteert late success en
herhaalt anders dezelfde PUT. De attempt en name blijven gelijk.
Een poolblokkade of conservatieve Azure-limiterfeedback die tijdens een
seriële call binnenkomt, wordt vóór de volgende PUT opnieuw gecontroleerd.

## Testimplementaties

`InMemorySeatStore` en `VirtualClock` zijn voorbeeldimplementaties voor
deterministische tests. Ze hebben geen duurzame opslag of systeemklok. De
store hanteert exacte `Version`-conflicts; `VirtualClock` loopt alleen vooruit
via `Advance`/`AdvanceTo`.

## Wijzigingen

### B1c-i-fix-2

- Aan `PortCallResult<T>` zijn alleen optionele velden toegevoegd:
  `AzureErrorMessage`, `RemainingResourceCalls` en het type
  `RemainingResourceCall`, plus `RemainingArmGlobalWriteCalls`.
  Bestaande constructor-aanroepen blijven geldig.
- `AvdObservation` heeft optioneel `DrainModeEnabled` gekregen. Samen met
  `DrainConfirmed` maakt dit onderscheid tussen "drain aan teruggelezen" en
  "drain uit teruggelezen". De adapter vult beide.
- `IdentityObservation` heeft optioneel `GroupMembershipConfirmed` gekregen.
  `true` is readinessbewijs; `false` of leeg telt alleen als geen bewijs.
- `PortCallResult<T>` heeft `RemainingResourceCall`-invoer en
  `RemainingResourceCalls`-uitvoer gekregen voor Compute-limiterheaderdata;
  de adapter hoeft labels niet te vertalen. `TickRunner` verlaagt uitsluitend
  bekende subscription Put/Update/Delete-emmers.
- Geen methode van `IClock`, `ISeatStore`, `IComputeGateway`,
  `ICapacityProvider`, `IEventSink`, `IAvdGateway`, `IProbeGateway` of
  `IIdentityGateway` is hernoemd of verwijderd. `TickRunner`,
  `InMemorySeatStore` en `VirtualClock` hebben geen bestaande publieke member
  verloren.

### B1c-i-fix-3

- Geen poortsignatuur of bestaand runtime-recordmember is verwijderd of
  hernoemd. De aanvullende statemodellen `SeatCleanupIntent.IdentityObjectId`
  en een 4-argument-overload voor cleanupintents zijn additief; oude
  3-argument-aanroepen blijven geldig.
- `Governor.EvaluateReserved` is additief toegevoegd om de live
  Retry-After/windowblokkade te controleren nadat de pure reconciler de
  aanroep al reserveerde. De runner debiteert daardoor niet opnieuw.
- De semantiek van `IComputeGateway.CreateAsync` is aangescherpt: de vooraf
  geclaimde Seat toont dat de call nog vóór de PUT is. Een adapter moet een
  crash tussen claim en call dus als dezelfde idempotente PUT behandelen.
- `IProbeGateway.ObserveAsync` mag door één tick in meerdere opeenvolgende
  ticks worden aangeroepen met deelverzamelingen. Resultaten blijven per
  VM-name/attempt.

### B1c-i-fix-4

- `SeatClaimStatus.AttemptLimitReached` is toegevoegd. Bestaande waarden zijn
  ongewijzigd; een implementatie mag dit op dezelfde normale skip-/notifyweg
  behandelen als een versieconflict.
- `ReconcileExamInput` heeft optioneel `unobservedVmNames` gekregen. De runner
  gebruikt dit om deelprobes te onderscheiden van expliciet verloren bewijs.
  Bestaande constructor-aanroepen blijven geldig.
- `Seat` heeft additief `NamingRole`, `PendingCreateFailure` en
  `BufferPromotionForSeatNumber` gekregen. `NamingRole` blijft gekoppeld aan
  de oorspronkelijke exam-code, ook als een buffer operationeel als Exam
  wordt ingezet.
- `SeatCleanupIntent` bewaart additief AVD- en operationreferences naast het
  attempt-ID. De oude constructoren blijven beschikbaar.
- `SeatStateMachine.RecordCreateResponse` is additief. Zij registreert een
  teruggekeerde create-uitkomst voordat de ladder/follow-up wordt uitgevoerd.
- `Governor.EvaluateReserved` controleert nu ook of Azure-feedback de reeds
  gereserveerde reguliere aanroep onder de owner/heartbeat-reserve bracht.
- Geen methode van `IClock`, `ISeatStore`, `IComputeGateway`,
  `ICapacityProvider`, `IEventSink`, `IAvdGateway`, `IProbeGateway` of
  `IIdentityGateway` is verwijderd of hernoemd.

### B1c-i-fix-5

- Er is geen publieke poortsignatuur of bestaand `TickRunner`-recordlid
  toegevoegd, verwijderd of hernoemd. B1c-i-fix-5 verandert uitsluitend
  runtime- en core-semantiek.
- `TickRunner` mag een geweigerde governor-reservering persisteren. Een
  adapter hoeft geen lege bucket opnieuw te herstellen; de volgende tick
  gebruikt de vastgelegde monotone tijd voor hervulling.
- `IProbeGateway.ObserveAsync` blijft een deelverzameling. Niet bevraagde
  Seats zijn `unobserved`, niet "evidence lost"; dit onderscheid wordt door
  de runner aan de pure reconciler doorgegeven.
- Een onvolledige VM/K1-waarneming blokkeert nieuwe create- en
  readiness-overgangen, maar niet het bevestigen, melden of afwerken van
  reeds terminale cleanupintenties.
- `DeleteSeatAsync`/`IIdentityGateway.DeleteAsync` kunnen dezelfde Seat in meerdere
  opeenvolgende ticks opschonen voor verschillende attempts. Een ontbrekende
  oude `UncertainOutcome` blokkeert geen later, expliciet actieve cleanup-intent.
