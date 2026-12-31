# Registerinstellingen van het beleid

Deze map bevat de bron voor de twee `Registry.pol`-bestanden van de VM (`gpo\machine` en `gpo\nonadmin`, zie `image/README.md`). Elk JSON-bestand volgt [`registry.schema.json`](../../schemas/registry.schema.json). Elke instelling heeft een `note` met de bron en de bewijsstatus.

De code die de bestanden laadt en `Registry.pol` schrijft staat in [`RisePolicy.psm1`](../../payload/scripts/lib/RisePolicy.psm1) (Windows PowerShell 5.1, geen extra modules).

## Bestanden

| Bestand | Scope | Inhoud | Ontwerp |
|---|---|---|---|
| `rds.json` | machine | omleidingen uit, schermopnamebeveiliging, sessielimieten, watermerk | besluit 11, bijlage B |
| `windows.json` | machine | AI, zoeken, consumentenfuncties, OneDrive, klembordgeschiedenis, updates uit (Windows Update, Delivery Optimization, Store; geen updateserver), DNS over HTTPS uit, apps niet terug laten komen | besluit 8, 10, 11 en 14 |
| `defender.json` | machine | ASR-regels in blokmodus, VBS, geheugenintegriteit, Credential Guard, Network Protection in audit, geen bronnen voor handtekeningen (groep `defender-definitions-off`) | besluit 3, 14 en 17, proef 9 |
| `edge.json` | machine | vaste Edge-beleidsregels | besluit 9 en 10 |
| `office.json` | nonadmin | Office: cloud uit, macro's en ingebedde programma's, vertrouwde locaties, privacy en diagnosegegevens | besluit 8 |
| `office-machine.json` | machine | Office: updatemeldingen en de knop Update-opties verbergen, VBA uit voor de computer (de updates zelf gaan uit in het pakket `rise-office`) | besluit 8 |
| `shell.json` | nonadmin | beperkingen van de shell en de RISE-shell als vervanger van Verkenner | besluit 2, bijlage B |

De websitelijst en de startpagina van Edge staan niet in `edge.json`. Ze komen uit het profiel en worden bij de eerste start gemaakt met `Get-RiseEdgeRegistrySettings`.

## Scope

- `machine` wordt de `Registry.pol` van de computer. De sleutels staan onder HKLM.
- `nonadmin` wordt de `Registry.pol` van de laag voor niet-beheerders (S-1-5-32-545). De sleutels staan onder HKCU en gelden alleen voor studenten.
- Edge-beleid staat op machineniveau (besluit 9 en 17).
- De RISE-shell staat alleen per gebruiker (`nonadmin`), als waarde `Shell` van het beleid 'Custom User Interface' (in-box `WinLogon.admx`). Beheerders houden Verkenner.
- 'Start a program on connection' (TS `InitialProgram`) is niet gebruikt, niet per gebruiker (`TS_START_PROGRAM_1`) en niet per computer (`TS_START_PROGRAM_2`, die ook voor beheerders zou gelden): bij de eerste aanmelding in AVD voerde Windows 11 het niet uit. Verkenner startte, AppLocker weigert die voor studenten, en de aanmelding bleef op 'Welkom' staan [GEMETEN 31 december 2026].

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
- `Update-RiseGptIni -Path <gpt.ini> -Scope machine|nonadmin` zorgt dat `gpt.ini` de Registry-extensie noemt en verhoogt het versienummer. `machine` is de computer (`gPCMachineExtensionNames`, de lage helft van `Version`). `nonadmin` is een laag voor gebruikers (`gPCUserExtensionNames`, de hoge helft). Een bestaande lijst blijft zoals ze is, want AppLocker schrijft er ook in. Een nieuw bestand krijgt de tekst die de live-tests als werkend hebben gemeten. De functie weigert een lijst of versie die ze niet begrijpt en laat het bestand dan ongewijzigd. Met `-WhatIf` schrijft ze niets.

Zo zet een live-test het beleid op een computer neer (de eerste start kan dezelfde twee stappen nemen):

```powershell
$machine = Join-Path $env:SystemRoot 'System32\GroupPolicy'
Merge-RiseRegistryPol -Path (Join-Path $machine 'Machine\Registry.pol') -Source .\uit\gpo\machine\Registry.pol
Update-RiseGptIni -Path (Join-Path $machine 'gpt.ini') -Scope machine
gpupdate /target:computer /force
```

Een laag voor gebruikers staat in `System32\GroupPolicyUsers\<SID>` (`S-1-5-32-545` voor niet-beheerders): `User\Registry.pol` en `gpt.ini`, met `-Scope nonadmin`.

## Keuzes

- `fDisableCam` is niet gezet. Geluid afspelen blijft op de VM toegestaan. De host pool bepaalt per examen of geluid meegaat (`audiomode`, besluit 11).
- Waar het register het omgekeerde van het CSP-beleid gebruikt, staat dat in de note. Voorbeelden: `AutoDownload` van de Store is 2 voor uit (CSP 0), `ConnectedSearchUseWeb` is 0 voor uit, en `disconnectedstate` van Office is 2 voor uit.
- De drie ASR-regels die de cloud nodig hebben, staan expliciet uit (waarde 0). De cloud is dicht (besluit 14).
- `RequirePlatformSecurityFeatures` is 1 (alleen Secure Boot), nooit 3. Geheugenintegriteit en Credential Guard hebben eigen waarden. Ze staan in het directe pad en in het beleidspad, zodat een ander beleid niet wint.
- De sessielimieten en het watermerk zijn voorlopige waarden: zie de open punten.
- `NoClose` (`shell.json`) verbergt alleen de knoppen voor afsluiten en herstarten. Het recht om af te sluiten (`SeShutdownPrivilege`) is geen registerinstelling: de lockdown van de build neemt het de studenten af met `secedit` (`image/policy/lockdown.json`, sectie `userRights`).
- De registerwaarde van een keuzebeleid met tekst is de tekenreeks uit de ADMX. Op Learn staat die tussen haakjes bij 'Policy options mapping'. De naam van de keuze is het niet: `WebRtcLocalhostIpHandling` is `disable_non_proxied_udp`, niet `DisableNonProxiedUdp`. De test 'Tekstwaarden' bewaakt dit; een nieuwe tekstwaarde komt pas door de test als de toegestane waarden met hun bron in de test staan.

## Live gemeten

Twee live-tests laten de echte Group Policy-engine van Windows ons `Registry.pol` lezen: `Live-RegistryPol.vm.ps1` (computer) en `Live-RegistryPol-Layers.vm.ps1` (lagen voor gebruikers). Ze lopen alleen in de workflow `image-live-tests.yml`, op de wegwerp-runner van GitHub (Windows Server 2025, gemeten op 21 december 2026), nooit lokaal. Ze zetten alleen testsleutels (`RiseLiveTest`, `RiseLiveTestOutside`), nooit een echte instelling van RISE. Na elke test staat het lokale beleid van de runner weer zoals het was.

Er zijn drie soorten plaatsen voor een waarde. Dit zijn de namen in deze tekst:

- `Policies`: de sleutel `Software\Policies` (HKLM of HKCU). Hier staan de meeste instellingen van RISE.
- `CurrentVersion\Policies`: het oude beleidspad `Software\Microsoft\Windows\CurrentVersion\Policies`. Hier staan de beperkingen van de shell (Taakbeheer, Uitvoeren, registertools) en drie Paint-instellingen.
- Buiten beide: bijvoorbeeld `DeviceGuard`, `Lsa` en een deel van Office (`PackagerPrompt`).

De runner heeft alleen een beheerder. Voor de laag van de studenten maakt de test een tijdelijk lokaal account zonder beheerrechten. Dat account meldt zich aan via Remote Desktop op dezelfde machine (127.0.0.1). Een proces met andere gegevens in de sessie van de beheerder (`Start-Process -Credential`) werkt niet: `gpupdate` geeft dan `User Policy Update Failed` (de oorzaak is niet onderzocht).

### Computerbeleid

| Onderwerp | Uitkomst |
|---|---|
| Typen | De engine zet String, ExpandString, MultiString (ook een lege), DWord en QWord goed in het register. Ook goed: een tekst van 1000 tekens, `é` en `€`, een sleutel met een spatie en een waardenaam met accolades. |
| Lijsten | Een lijst met genummerde waarden (de vorm van de Edge-lijsten) en een lege lijst werken. |
| Bestaand beleid | De live-test van AppLocker draait eerder in dezelfde job. Die zet met `Set-AppLockerPolicy` een leeg beleid. Daardoor had de runner al een lokaal beleid: een `Registry.pol` met één regel van het type `REG_NONE` (sleutel `SrpV2`) en een `gpt.ini` met de Registry-extensie. De regels van RISE komen erachter (`Merge-RiseRegistryPol`). De engine leest beide blokken. |
| Conflict | Staat dezelfde waarde in twee blokken, dan wint het laatste blok. |
| Tweede toepassing | Een kortere lijst laat de oude regel niet staan. Een waarde die wegvalt onder `Policies` of onder `CurrentVersion\Policies` verdwijnt. Een waarde die wegvalt buiten beide blijft staan. |
| Beleid weghalen | De waarden onder `Policies` en onder `CurrentVersion\Policies` verdwijnen. De waarden buiten beide blijven staan: de engine ruimt die niet op. |
| `gpt.ini` zonder extensielijst | Het beleid is dan niet te zien: de waarde ontbreekt. De lijst met de Registry-extensie is nodig. |
| Computer zonder lokaal beleid (`Registry.pol` en `gpt.ini` tijdelijk weg) | Alleen `Registry.pol`: geen van de 17 waarden komt in het register. Met `gpt.ini` komen alle 17. Die `gpt.ini` (ASCII, CRLF) is `[General]`, `gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]` en `Version=1`. De map `GroupPolicy\Machine` bestond nog. |
| `Set-AppLockerPolicy` na de regels van RISE | De 17 regels van RISE blijven in `Registry.pol` staan en blijven werken. AppLocker zet het versienummer in `gpt.ini` één hoger (2 naar 3) en laat de extensielijst staan. Eerst AppLocker en dan RISE werkt ook (zie Bestaand beleid). |

### Lagen voor gebruikers

De testlaag heeft 6 waarden: 4 onder `Policies`, 1 onder `CurrentVersion\Policies` en 1 buiten beide.

| Onderwerp | Uitkomst |
|---|---|
| Laag Beheerders (S-1-5-32-544) zonder `gpt.ini` | Geen van de 6 waarden komt in HKCU. |
| Laag Beheerders met `gpt.ini` | Alle 6 komen in HKCU. De `gpt.ini` (ASCII, CRLF) is `[General]`, `gPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]` en `Version=65536`. |
| Laag weghalen | De waarden onder `Policies` en onder `CurrentVersion\Policies` verdwijnen. De waarde buiten beide blijft staan, net als bij het computerbeleid. |
| Laag Niet-beheerders (S-1-5-32-545) op een beheerder | Geen enkele van de 6 waarden komt in HKCU: de laag laat beheerders met rust. |
| Laag Niet-beheerders op een student (tijdelijk account, aangemeld via Remote Desktop) | Alle 6 waarden staan bij het aanmelden in zijn register (HKCU), ook de waarde buiten beide plaatsen. De laag had dezelfde `gpt.ini` als de laag Beheerders hierboven. |
| Rechten van de student | Op `HKCU\Software\Policies` en op `HKCU\Software\Microsoft\Windows\CurrentVersion\Policies` heeft hij alleen leesrechten (`ReadKey`). SYSTEM en Administrators hebben volledige controle. |
| Waarden wijzigen door de student | Een proces met zijn gegevens kon een waarde onder `Policies` en een waarde onder `CurrentVersion\Policies` niet wijzigen (`Access is denied`, de waarde bleef staan). Een waarde buiten beide kon hij wel wijzigen (`reg add` gaf exitcode 0 en de waarde was daarna anders). |

### Wat dit betekent voor de eerste start

- Zet de regels met `Merge-RiseRegistryPol` achter het beleid dat er al staat (de basislijn van Microsoft, AppLocker). Vervang het bestand niet.
- Schrijf een `gpt.ini` met de Registry-extensie, voor de computer en voor elke laag (`Update-RiseGptIni`). Zonder die lijst past de engine niets toe. Schrijf het bestand niet blind over: AppLocker (`Set-AppLockerPolicy`) schrijft er ook in. `Update-RiseGptIni` laat een bestaande lijst met de Registry-extensie staan. De live-tests gebruiken die functie voor alle `gpt.ini`-bestanden die ze maken.
- Eerst AppLocker en dan RISE, of eerst RISE en dan AppLocker: beide volgorden zijn gemeten en werken.
- Zet de basislijn (LGPO, besluit 17) eerst en RISE erna. Zo wint RISE bij een conflict, want het laatste blok wint. Of `LGPO.exe` bestaand lokaal beleid samenvoegt of vervangt, is niet gemeten. Daarom komt RISE altijd als laatste.
- Voeg de regels van RISE één keer toe. Een tweede aanroep met andere regels laat de regels van de eerste in het bestand staan en de engine past alle blokken toe (afgeleid uit 'het laatste blok wint', niet gemeten). Een ander profiel op dezelfde VM begint daarom weer bij een kopie van het `Registry.pol` van vóór RISE.
- Volgorde van de lokale lagen voor gebruikers (Learn, [BRON]): eerst het lokale beleid, dan de laag Beheerders of Niet-beheerders, dan het beleid voor één gebruiker. De laatste wint. RISE gebruikt alleen de laag Niet-beheerders. De volgorde tussen lagen is niet gemeten. Gemeten is wie een laag krijgt: een beheerder alleen de laag Beheerders, een student alleen de laag Niet-beheerders.
- De beperkingen van de shell staan onder `CurrentVersion\Policies`. Een student kan een waarde op die plaats in het register niet wijzigen. Dat is gemeten met een testsleutel op die plaats, niet met de echte sleutels `Explorer` en `System`. Het is een bescherming op het register: de beperkingen blijven een risicoverlager, geen grens (besluit 2).
- Een waarde buiten `Policies` en `CurrentVersion\Policies` kan een student wel wijzigen, en de engine ruimt hem niet op als het beleid verdwijnt. Dat geldt voor een deel van Office (`PackagerPrompt`, `WorkbookLinkWarnings`, `DontUpdateLinks`) en voor de waarden van VBS en Credential Guard (`DeviceGuard`, `Lsa`). Voor een VM die na het examen weggaat is het tweede geen probleem. Een VM die opnieuw wordt gebruikt met een ander beleid, moet die waarden zelf terugzetten.
- Alle metingen gebruiken `gpupdate /force`.

### Nog niet gemeten

- Een student in een echte AVD-sessie met Entra-aanmelding (proef 1). De metingen gebruiken een lokaal account in een sessie via Remote Desktop op een Windows Server 2025-runner.
- Een computer waar de map `GroupPolicy\Machine` zelf nog niet bestaat. De test haalt alleen de twee bestanden weg.
- Of de beheerextensie in de lijst nodig is. Alleen de Registry-extensie bleek te tellen: op de runner stond een andere tweede extensie in de lijst en het beleid werkte.
- gpupdate zonder `/force` en de rol van het versienummer in `gpt.ini`.
- Of `LGPO.exe` een bestaand lokaal beleid samenvoegt of vervangt.
- Wie wint als de basislijn en de laag Niet-beheerders dezelfde waarde voor de gebruiker zetten. Learn noemt de volgorde ([Working with local Group Policy Objects](https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-server-2012-r2-and-2012/dn789197(v=ws.11))). Ze is niet gemeten.
- Of de engine een waarde buiten beide plaatsen terugzet bij de periodieke vernieuwing, nadat een student hem heeft gewijzigd.
- Of een student de waarden van een beperking in een sessie echt kan omzeilen. Alleen de rechten en het wijzigen in het register zijn gemeten, niet de werking van de beperkingen zelf.
- Echte instellingen van RISE: die zet geen enkele live-test.

## Open punten

Wat hier staat, is niet vastgesteld. Het is bewust niet als feit in de gegevens gezet.

### Niet gezet, want niet gedocumenteerd of alleen voor Insider-builds

- `DisableClickToDo` en `DisableSettingsAgent`: alleen Insider.
- `TurnOffWindowsCopilot`: verouderd en niet bedoeld voor de nieuwe Copilot-app, en een beleid per gebruiker. De apps gaan weg door verwijderen en blokkeren (zie `RemoveDefaultMicrosoftStorePackages` hieronder).
- Knipprogramma (`DisableSnippingTool`, `AllowScreenRecorder`): staat wel in de notities, maar niet in de lijst voor dit bestand. Niet gezet.
- De dynamische lijst van `RemoveDefaultMicrosoftStorePackages` (`DynamicRemovalList`): niet gebruikt.
- Blokkeerlijst voor kwetsbare drivers: volgens Learn standaard aan en afgedwongen zolang geheugenintegriteit (HVCI) actief is. Learn geeft geen registerwaarde, dus er is niets gezet. De ASR-regel tegen kwetsbare drivers staat wel aan.
- PUA-bescherming: niet in de notities. Network Protection staat in audit (`EnableNetworkProtection` 2): dat is de voorwaarde voor de trefwoorden van de firewall (zie `image/policy/firewall/README.md`); de werking op het image is NIET GEMETEN.
- **Hosts doen geen updates (30 december 2026).** Windows Update: `NoAutoUpdate`, `UseWUServer` met een dummy-updateserver op een `.invalid`-naam (`WUServer`, `WUStatusServer`), `DoNotConnectToWindowsUpdateInternetLocations` en `SetDisableUXWUAccess` (waarden en betekenis uit de in-box ADMX `WindowsUpdate.admx`), en `DisableWindowsUpdateAccess` voor studenten (`shell.json`). Delivery Optimization: `DODownloadMode` 99. Defender: de groep `defender-definitions-off` in `defender.json` (waarden uit de in-box `WindowsDefender.admx`: geen dag en geen interval voor een update, niet bij het opstarten, geen bron buiten bestandsshares, geen levering in real time en geen update via Microsoft Update); `Build-Policy.ps1` laat de groep weg als `hostUpdates.defenderDefinitions` `true` is. Gevolg: de handtekeningen zijn zo oud als het image; de maandelijkse herbouw is het antwoord. De werking van geen van deze waarden is op een echte VM gemeten (NIET GEMETEN); het uitzetten van de diensten en taken staat in `image/policy/lockdown.md`.
- DNS over HTTPS: `DoHPolicy` 1 (uit) in `windows.json`, omdat de trefwoorden van de firewall alleen met gewone DNS werken [BRON, Learn: *Windows Firewall Dynamic Keywords*]; Edge heeft `DnsOverHttpsMode` `off`. NIET GEMETEN.
- USB via RemoteFX (`fUsbRedirectionEnableMode`): niet in de notities. `fDisablePNPRedir` staat aan.
- Richting van het klembord: alleen `fDisableClip` (beide richtingen uit) is gezet.
- Office: expliciete waarden voor Protected View, `macroruntimescanscope` en `forceruntimeavscan`.
- Edge: `DynamicCodeSettings`, SmartScreen, `AutofillSettings`, standaardrechten voor locatie, meldingen, USB en Bluetooth, `ProxySettings`, `CopilotBrowserUse*` en de Edge Update-waarden `InstallDefault` en `AutoUpdateCheckPeriodMinutes`.
- Office-updates uit: dat gaat via de Office Deployment Tool (`<Updates Enabled="FALSE"/>` bij de installatie van het pakket `rise-office`). Het register verbergt alleen de meldingen en de knop Update-opties (`office-machine.json`); `enableautomaticupdates` staat er niet: alleen een kopie van een ADMX-bestand noemt hem.
- Office, bekeken voor een examen (zie `image/packs/rise-office/README.md`, 'Beleid van Office'): de eerste-startdialogen (welkomstfilm, 'First things first') hebben geen beleid op Learn; de EULA gaat via de ODT (`AcceptEULA`). Of de student bij de eerste start nog een dialoog ziet, is niet gemeten (proef 6).

### Waarden die de build moet controleren

- Het watermerk (`fEnableWatermarking` en vijf andere waarden): de namen en waarden komen uit een kopie van het AVD-beleidsbestand. Controleer ze tegen het officiële beleidsbestand.
- Alle waarden van Office met de status `[ANECDOTE]`: controleer ze tegen de officiële ADMX van Office. De privacywaarden (`disconnectedstate`, `usercontentdisabled`, `downloadcontentdisabled`, `controllerconnectedservicesenabled`, `sendtelemetry`) zijn sinds de beoordeling voor het pakket `rise-office` `[BRON]` (Learn, *manage-privacy-controls*, 2026-12-17). `vbaoff` staat zowel per gebruiker als per computer, omdat de bronnen elkaar tegenspreken.
- De hoofdschakelaar `ExploitGuard_ASR_Rules` komt alleen uit het ADMX-bestand van Windows. Het registerpad van de ASR-regels was afgeleid: `Get-MpPreference` op de test-VM toonde na het toepassen alle 18 regels met de verwachte actie (15 Block, 3 Disabled) [GEMETEN runs 52459684480 en 52470506762].
- `PackagerPrompt`: de waarde is betwist (2 volgens ASD ISM-1542, 0 volgens een GitHub-gids). Proef 6 beslist. De waarde staat buiten een Policies-sleutel. Een student kan zo'n waarde wijzigen en de engine ruimt hem niet op (beide live gemeten, met een testwaarde).
- `d1e49aac-...` (PSExec en WMI) staat in blokmodus. De baseline voor 25H2 adviseert audit. In de bouwen van 2026.12.12 en 2026.12.13 toont `Get-MpPreference` Block [GEMETEN runs 52459684480 en 52470506762]; of Block ander beheer via WMI of PsExec hindert, is niet gemeten (proef 9).
- Sessielimieten (`MaxConnectionTime` 8 uur, `MaxIdleTime` en `MaxDisconnectionTime` 1 uur): aannames. Het examen bepaalt de echte waarden.
- `Shell` per gebruiker, in AVD met Entra-aanmelding: dat de RISE-shell zelf start en dat 'Welkom' daarna verdwijnt.
- Edge Update-beleid staat op Learn als 'alleen AD-domein'. De werking op een Entra-VM is niet vastgesteld: proef 7.
- `RemoveDefaultMicrosoftStorePackages` staat er alleen als blokkade tegen terugkeer (besluit 10): de build verwijdert de apps zelf, in de lockdown (`image/build/vm/Lockdown.ps1`; de lijst staat in `image/policy/lockdown.json`, de uitleg in `image/policy/lockdown.md`). Het beleid werkt alleen op Enterprise en Education vanaf 24H2. Voor een gegeneraliseerde Azure-VM is het niet gedocumenteerd. De namen van de pakketten komen uit het ADMX-bestand van Windows (`AppxPackageManager.admx`). Alleen de twee Copilot-apps en Teams staan erin.
- VBS, geheugenintegriteit en Credential Guard: op Standard_D4s_v5 en Standard_D4s_v6 meldde de probe ready=true, dus VBS en HVCI draaiden [GEMETEN runs 52459684480, 52470506762 en 52568383488]; de VM koppelde aan Entra en de host registreerde in AVD [GEMETEN runs 52459684480, 52470506762 en 52437452079]. Niet gemeten: andere toegestane VM-maten, of Credential Guard zelf draait (de probe controleert het niet) en de aanmelding van een student (proef 9).

### Werking van Registry.pol

- Lijstbeleid (Edge) wordt als subsleutel met genummerde waarden geschreven. Het formaat kent `**delvals.` om oude waarden te wissen. Dat is niet gebouwd en onder `Policies` ook niet nodig: een tweede toepassing met een kortere lijst laat de oude regel niet staan (live gemeten). Of `**delvals.` helpt voor een sleutel buiten `Policies`, is niet gemeten.
- Waar en hoe de bestanden op de VM worden neergezet (lokale beleidslagen) is werk van de eerste start, niet van deze map. Wat de engine daarvoor nodig heeft, staat onder Live gemeten.
- De laag Niet-beheerders is gemeten met een lokaal account via Remote Desktop op de runner. De live-tests zetten de echte waarde `Shell` van RISE niet.
