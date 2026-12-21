# Registerinstellingen van het beleid

Deze map bevat de bron voor de twee `Registry.pol`-bestanden van de VM (`gpo\machine` en `gpo\nonadmin`, zie `image/README.md`). Elk JSON-bestand volgt [`registry.schema.json`](../../schemas/registry.schema.json). Elke instelling heeft een `note` met de bron en de bewijsstatus.

De code die de bestanden laadt en `Registry.pol` schrijft staat in [`RisePolicy.psm1`](../../payload/scripts/lib/RisePolicy.psm1) (Windows PowerShell 5.1, geen extra modules).

## Bestanden

| Bestand | Scope | Inhoud | Ontwerp |
|---|---|---|---|
| `rds.json` | machine | omleidingen uit, schermopnamebeveiliging, sessielimieten, watermerk | besluit 11, bijlage B |
| `windows.json` | machine | AI, zoeken, consumentenfuncties, OneDrive, klembordgeschiedenis, updates uit, apps niet terug laten komen | besluit 8, 10, 11 en 14 |
| `defender.json` | machine | ASR-regels in blokmodus, VBS, geheugenintegriteit, Credential Guard | besluit 3, 14 en 17, proef 9 |
| `edge.json` | machine | vaste Edge-beleidsregels | besluit 9 en 10 |
| `office.json` | nonadmin | Office: cloud uit, macro's en ingebedde programma's, vertrouwde locaties | besluit 8 |
| `shell.json` | nonadmin | beperkingen van de shell en het startprogramma van de sessie | besluit 2, bijlage B |

De websitelijst en de startpagina van Edge staan niet in `edge.json`. Ze komen uit het profiel en worden bij de eerste start gemaakt met `Get-RiseEdgeRegistrySettings`.

## Scope

- `machine` wordt de `Registry.pol` van de computer. De sleutels staan onder HKLM.
- `nonadmin` wordt de `Registry.pol` van de laag voor niet-beheerders (S-1-5-32-545). De sleutels staan onder HKCU en gelden alleen voor studenten.
- Edge-beleid staat op machineniveau (besluit 9 en 17).
- Het startprogramma van de sessie staat alleen per gebruiker (`nonadmin`). De variant per computer (`TS_START_PROGRAM_2`) is niet gebruikt: die geldt ook voor beheerders.

## Bewijsstatus in de notes

| Label | Betekenis |
|---|---|
| `[BRON]` | Gedocumenteerd op Microsoft Learn of in een Microsoft-bestand. De ADMX-bestanden die in Windows 11 (26H2) zitten, tellen als Microsoft-bron. |
| `[AFGELEID]` | Afgeleid uit documentatie. Controleren na het toepassen. |
| `[ANECDOTE]` | Bron van derden, zoals een kopie van een ADMX-bestand of een gids. De build controleert de waarde tegen het officiële bestand. |
| `AANNAME` | De waarde hangt van het examen af. Het is een voorlopige keuze. |

Verwijzingen naar een besluit, bijlage of proef gaan over het ontwerp (versie 1.1), dat bij de eigenaar staat (zie `image/README.md`). `notitie i2`, `i3` en `i4` zijn de onderzoeksnotities bij dat ontwerp. Ze staan niet in deze repository.

## Zo bouw je de bestanden

```powershell
Import-Module .\image\payload\scripts\lib\RisePolicy.psm1
$settings = @(Get-RiseRegistrySettings -Directory .\image\policy\registry)
$settings += @(Get-RiseEdgeRegistrySettings -Sites $sites -StartPage $startPage)
ConvertTo-RiseRegistryPol -Settings $settings -Scope machine  -Path .\uit\gpo\machine\Registry.pol
ConvertTo-RiseRegistryPol -Settings $settings -Scope nonadmin -Path .\uit\gpo\nonadmin\Registry.pol
```

- `Get-RiseRegistrySettings` laadt de `*.json`-bestanden direct in de map, niet in submappen. Het weigert een ongeldig bestand en een conflict (dezelfde scope, key en naam met een andere waarde). De foutmelding noemt beide bestanden.
- Zet het resultaat van deze functies altijd in `@()`. PowerShell pakt een lijst met een element anders uit.
- `ConvertTo-RiseRegistryPol` schrijft alleen de instellingen van de gekozen scope. De volgorde is vast, dus dezelfde invoer geeft dezelfde bytes op Windows PowerShell 5.1 en PowerShell 7. Met `-WhatIf` schrijft de functie niets.
- `Read-RiseRegistryPol` leest een bestand terug, voor tests en voor de probe. Het leest ook bestanden van andere schrijvers, zoals het `Registry.pol` van Windows zelf met regels van het type `REG_NONE`.
- `Merge-RiseRegistryPol -Path <doel> -Source <bestand van RISE>` zet de regels van RISE achter een bestaand `Registry.pol` en laat het bestaande ongewijzigd. Is er nog geen doel, dan wordt het een kopie van de bron. De functie controleert de bron volledig en weigert een doel dat geen `Registry.pol` is. Met `-WhatIf` schrijft ze niets. Dit is de volgorde die de live-test als werkend heeft gemeten (zie Live gemeten).

## Keuzes

- `fDisableCam` is niet gezet. Geluid afspelen blijft op de VM toegestaan. De host pool bepaalt per examen of geluid meegaat (`audiomode`, besluit 11).
- Waar het register het omgekeerde van het CSP-beleid gebruikt, staat dat in de note. Voorbeelden: `AutoDownload` van de Store is 2 voor uit (CSP 0), `ConnectedSearchUseWeb` is 0 voor uit, en `disconnectedstate` van Office is 2 voor uit.
- De drie ASR-regels die de cloud nodig hebben, staan expliciet uit (waarde 0). De cloud is dicht (besluit 14).
- `RequirePlatformSecurityFeatures` is 1 (alleen Secure Boot), nooit 3. Geheugenintegriteit en Credential Guard hebben eigen waarden. Ze staan in het directe pad en in het beleidspad, zodat een ander beleid niet wint.
- De sessielimieten en het watermerk zijn voorlopige waarden: zie de open punten.

## Live gemeten

Twee live-tests laten de echte Group Policy-engine van Windows ons `Registry.pol` lezen: `Live-RegistryPol.vm.ps1` (computer) en `Live-RegistryPol-Layers.vm.ps1` (lagen voor gebruikers). Ze lopen alleen in de workflow `image-live-tests.yml`, op de wegwerp-runner van GitHub (Windows Server 2025, gemeten op 21 december 2026), nooit lokaal. Ze zetten alleen testsleutels (`RiseLiveTest` en `RiseLiveTestOutside`), nooit een echte instelling van RISE. Na elke test staat het lokale beleid van de runner weer zoals het was.

De runner heeft alleen een beheerder. Voor de laag van de studenten maakt de test een tijdelijk lokaal account zonder beheerrechten. Dat account meldt zich aan via Remote Desktop op dezelfde machine (127.0.0.1). Een proces met andere gegevens in de sessie van de beheerder (`Start-Process -Credential`) werkt niet: `gpupdate` geeft dan `User Policy Update Failed` (de oorzaak is niet onderzocht).

### Computerbeleid

| Onderwerp | Uitkomst |
|---|---|
| Typen | De engine zet String, ExpandString, MultiString (ook een lege), DWord en QWord goed in het register. Ook goed: een tekst van 1000 tekens, `é` en `€`, een sleutel met een spatie en een waardenaam met accolades. |
| Lijsten | Een lijst met genummerde waarden (de vorm van de Edge-lijsten) en een lege lijst werken. |
| Bestaand beleid | De live-test van AppLocker draait eerder in dezelfde job. Die zet met `Set-AppLockerPolicy` een leeg beleid. Daardoor had de runner al een lokaal beleid: een `Registry.pol` met één regel van het type `REG_NONE` (sleutel `SrpV2`) en een `gpt.ini` met de Registry-extensie. De regels van RISE komen erachter (`Merge-RiseRegistryPol`). De engine leest beide blokken. |
| Conflict | Staat dezelfde waarde in twee blokken, dan wint het laatste blok. |
| Tweede toepassing | Een kortere lijst laat de oude regel niet staan. Een waarde die wegvalt onder `Policies` verdwijnt. |
| Beleid weghalen | De waarden onder `Policies` verdwijnen. |
| Sleutel buiten `Policies` | De waarde blijft staan na een tweede toepassing zonder die waarde en na het weghalen van het beleid. De engine ruimt die niet op. |
| `gpt.ini` zonder extensielijst | Het beleid is dan niet te zien: de waarde ontbreekt. De lijst met de Registry-extensie is nodig. |
| Computer zonder lokaal beleid (`Registry.pol` en `gpt.ini` tijdelijk weg) | Alleen `Registry.pol`: geen van de 15 waarden komt in het register. Met `gpt.ini` komen alle 15. Die `gpt.ini` (ASCII, CRLF) is `[General]`, `gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]` en `Version=1`. De map `GroupPolicy\Machine` bestond nog. |
| `Set-AppLockerPolicy` na de regels van RISE | De 15 regels van RISE blijven in `Registry.pol` staan en blijven werken. AppLocker zet het versienummer in `gpt.ini` één hoger (2 naar 3) en laat de extensielijst staan. Eerst AppLocker en dan RISE werkt ook (zie Bestaand beleid). |

De metingen onder `Policies` gelden voor `HKLM\SOFTWARE\Policies\RiseLiveTest`.

### Lagen voor gebruikers

| Onderwerp | Uitkomst |
|---|---|
| Laag Beheerders (S-1-5-32-544) zonder `gpt.ini` | Geen van de 5 testwaarden komt in HKCU (4 onder `Policies`, 1 erbuiten). |
| Laag Beheerders met `gpt.ini` | Alle 5 komen in HKCU. De `gpt.ini` (ASCII, CRLF) is `[General]`, `gPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]` en `Version=65536`. |
| Laag weghalen | De 4 waarden onder `Policies` verdwijnen. De waarde buiten `Policies` blijft staan, net als bij het computerbeleid. |
| Laag Niet-beheerders (S-1-5-32-545) op een beheerder | Geen enkele van de 5 waarden komt in HKCU: de laag laat beheerders met rust. |
| Laag Niet-beheerders op een student (tijdelijk account, aangemeld via Remote Desktop) | Alle 5 testwaarden staan bij het aanmelden in zijn register (HKCU), ook de waarde buiten `Policies`. De laag had dezelfde `gpt.ini` als de laag Beheerders hierboven. |
| Wie mag de waarden wijzigen | Onder `HKCU\Software\Policies` heeft de student alleen leesrechten (`ReadKey`). SYSTEM en Administrators hebben volledige controle. Een proces met de gegevens van de student kon een waarde onder `Policies` niet wijzigen (`Access is denied`, de waarde bleef staan). Een waarde buiten `Policies` kon hij wel wijzigen (`reg add` gaf exitcode 0 en de waarde was daarna anders). |

### Wat dit betekent voor de eerste start

- Zet de regels met `Merge-RiseRegistryPol` achter het beleid dat er al staat (de basislijn van Microsoft, AppLocker). Vervang het bestand niet.
- Schrijf een `gpt.ini` met de Registry-extensie, voor de computer en voor elke laag. Zonder die lijst past de engine niets toe. Schrijf het bestand niet blind over: AppLocker (`Set-AppLockerPolicy`) schrijft er ook in. Staat de Registry-extensie al in de lijst, dan kan het bestand blijven zoals het is.
- Eerst AppLocker en dan RISE, of eerst RISE en dan AppLocker: beide volgorden zijn gemeten en werken.
- Een student kan de waarden onder `Policies` niet wijzigen, maar een waarde buiten een Policies-sleutel wel (beide gemeten). Zo'n waarde blijft bovendien staan als het beleid verdwijnt (gemeten voor de computer en voor een laag). Dat geldt voor de waarden van VBS en Credential Guard (`DeviceGuard`, `Lsa`) en voor een deel van Office (`PackagerPrompt`, `WorkbookLinkWarnings`, `DontUpdateLinks`: een student kan een waarde als deze wijzigen). Voor een VM die na het examen weggaat is het tweede geen probleem. Een VM die opnieuw wordt gebruikt met een ander beleid, moet die waarden zelf terugzetten.
- Alle metingen gebruiken `gpupdate /force`.

### Nog niet gemeten

- Een student in een echte AVD-sessie met Entra-aanmelding (proef 1). De metingen gebruiken een lokaal account in een sessie via Remote Desktop op een Windows Server 2025-runner.
- Een computer waar de map `GroupPolicy\Machine` zelf nog niet bestaat. De test haalt alleen de twee bestanden weg.
- Of de beheerextensie in de lijst nodig is. Alleen de Registry-extensie bleek te tellen: op de runner stond een andere tweede extensie in de lijst en het beleid werkte.
- gpupdate zonder `/force` en de rol van het versienummer in `gpt.ini`.
- Of de engine een waarde buiten `Policies` terugzet bij de periodieke vernieuwing, nadat een student hem heeft gewijzigd.
- Echte instellingen van RISE: die zet geen enkele live-test.

## Open punten

Wat hier staat, is niet vastgesteld. Het is bewust niet als feit in de gegevens gezet.

### Niet gezet, want niet gedocumenteerd of alleen voor Insider-builds

- `DisableClickToDo` en `DisableSettingsAgent`: alleen Insider.
- `TurnOffWindowsCopilot`: verouderd en niet bedoeld voor de nieuwe Copilot-app, en een beleid per gebruiker. De apps gaan weg door verwijderen en blokkeren (zie `RemoveDefaultMicrosoftStorePackages` hieronder).
- Knipprogramma (`DisableSnippingTool`, `AllowScreenRecorder`): staat wel in de notities, maar niet in de lijst voor dit bestand. Niet gezet.
- De dynamische lijst van `RemoveDefaultMicrosoftStorePackages` (`DynamicRemovalList`): niet gebruikt.
- Blokkeerlijst voor kwetsbare drivers: volgens Learn standaard aan en afgedwongen zolang geheugenintegriteit (HVCI) actief is. Learn geeft geen registerwaarde, dus er is niets gezet. De ASR-regel tegen kwetsbare drivers staat wel aan.
- PUA-bescherming en Network Protection: niet in de notities.
- USB via RemoteFX (`fUsbRedirectionEnableMode`): niet in de notities. `fDisablePNPRedir` staat aan.
- Richting van het klembord: alleen `fDisableClip` (beide richtingen uit) is gezet.
- Office: expliciete waarden voor Protected View, `macroruntimescanscope`, `forceruntimeavscan` en `controllerconnectedservicesenabled`.
- Edge: `DynamicCodeSettings`, SmartScreen, `AutofillSettings`, standaardrechten voor locatie, meldingen, USB en Bluetooth, `ProxySettings`, `CopilotBrowserUse*` en de Edge Update-waarden `InstallDefault` en `AutoUpdateCheckPeriodMinutes`.
- Office-updates uit: dat gaat via de Office Deployment Tool (`<Updates Enabled="FALSE"/>` bij de installatie van het pakket), niet via het register.

### Waarden die de build moet controleren

- Het watermerk (`fEnableWatermarking` en vijf andere waarden): de namen en waarden komen uit een kopie van het AVD-beleidsbestand. Controleer ze tegen het officiële beleidsbestand.
- Alle waarden van Office met de status `[ANECDOTE]`: controleer ze tegen de officiële ADMX van Office.
- De hoofdschakelaar `ExploitGuard_ASR_Rules` komt alleen uit het ADMX-bestand van Windows. Het registerpad van de ASR-regels is afgeleid. Controleer het na het toepassen met `Get-MpPreference`.
- `PackagerPrompt`: de waarde is betwist (2 volgens ASD ISM-1542, 0 volgens een GitHub-gids). Proef 6 beslist. De waarde staat buiten een Policies-sleutel. Een student kan zo'n waarde wijzigen en de engine ruimt hem niet op (beide live gemeten, met een testwaarde).
- `d1e49aac-...` (PSExec en WMI) staat in blokmodus. De baseline voor 25H2 adviseert audit. Proef 9 meet het.
- Sessielimieten (`MaxConnectionTime` 8 uur, `MaxIdleTime` en `MaxDisconnectionTime` 1 uur): aannames. Het examen bepaalt de echte waarden.
- `fInheritInitialProgram`, `InitialProgram` en `WorkDirectory` per gebruiker, in AVD met Entra-aanmelding: proef 1.
- Edge Update-beleid staat op Learn als 'alleen AD-domein'. De werking op een Entra-VM is niet vastgesteld: proef 7.
- `RemoveDefaultMicrosoftStorePackages` staat er alleen als blokkade tegen terugkeer (besluit 10): de build verwijdert de apps zelf. Het beleid werkt alleen op Enterprise en Education vanaf 24H2. Voor een gegeneraliseerde Azure-VM is het niet gedocumenteerd. De namen van de pakketten komen uit het ADMX-bestand van Windows (`AppxPackageManager.admx`). Alleen de twee Copilot-apps en Teams staan erin.
- VBS, geheugenintegriteit en Credential Guard: of ze op elke toegestane VM-maat echt draaien en wat het doet met de Entra-aanmelding: proef 9.

### Werking van Registry.pol

- Lijstbeleid (Edge) wordt als subsleutel met genummerde waarden geschreven. Het formaat kent `**delvals.` om oude waarden te wissen. Dat is niet gebouwd en onder `Policies` ook niet nodig: een tweede toepassing met een kortere lijst laat de oude regel niet staan (live gemeten). Of `**delvals.` helpt voor een sleutel buiten `Policies`, is niet gemeten.
- Waar en hoe de bestanden op de VM worden neergezet (lokale beleidslagen) is werk van de eerste start, niet van deze map. Wat de engine daarvoor nodig heeft, staat onder Live gemeten.
- De laag Niet-beheerders is gemeten met een lokaal account via Remote Desktop op de runner. Een AVD-sessie met Entra-aanmelding en het startprogramma van de sessie per gebruiker (`InitialProgram`, proef 1) zijn niet gemeten: dat zijn echte instellingen van RISE, die de live-tests niet zetten.
