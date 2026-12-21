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
- `Read-RiseRegistryPol` leest een bestand terug, voor tests en voor de probe.

## Keuzes

- `fDisableCam` is niet gezet. Geluid afspelen blijft op de VM toegestaan. De host pool bepaalt per examen of geluid meegaat (`audiomode`, besluit 11).
- Waar het register het omgekeerde van het CSP-beleid gebruikt, staat dat in de note. Voorbeelden: `AutoDownload` van de Store is 2 voor uit (CSP 0), `ConnectedSearchUseWeb` is 0 voor uit, en `disconnectedstate` van Office is 2 voor uit.
- De drie ASR-regels die de cloud nodig hebben, staan expliciet uit (waarde 0). De cloud is dicht (besluit 14).
- `RequirePlatformSecurityFeatures` is 1 (alleen Secure Boot), nooit 3. Geheugenintegriteit en Credential Guard hebben eigen waarden. Ze staan in het directe pad en in het beleidspad, zodat een ander beleid niet wint.
- De sessielimieten en het watermerk zijn voorlopige waarden: zie de open punten.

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
- `PackagerPrompt`: de waarde is betwist (2 volgens ASD ISM-1542, 0 volgens een GitHub-gids). Proef 6 beslist. De waarde staat buiten een Policies-sleutel, dus een student kan hem wijzigen.
- `d1e49aac-...` (PSExec en WMI) staat in blokmodus. De baseline voor 25H2 adviseert audit. Proef 9 meet het.
- Sessielimieten (`MaxConnectionTime` 8 uur, `MaxIdleTime` en `MaxDisconnectionTime` 1 uur): aannames. Het examen bepaalt de echte waarden.
- `fInheritInitialProgram`, `InitialProgram` en `WorkDirectory` per gebruiker, in AVD met Entra-aanmelding: proef 1.
- Edge Update-beleid staat op Learn als 'alleen AD-domein'. De werking op een Entra-VM is niet vastgesteld: proef 7.
- `RemoveDefaultMicrosoftStorePackages` staat er alleen als blokkade tegen terugkeer (besluit 10): de build verwijdert de apps zelf. Het beleid werkt alleen op Enterprise en Education vanaf 24H2. Voor een gegeneraliseerde Azure-VM is het niet gedocumenteerd. De namen van de pakketten komen uit het ADMX-bestand van Windows (`AppxPackageManager.admx`). Alleen de twee Copilot-apps en Teams staan erin.
- VBS, geheugenintegriteit en Credential Guard: of ze op elke toegestane VM-maat echt draaien en wat het doet met de Entra-aanmelding: proef 9.

### Werking van Registry.pol

- Lijstbeleid (Edge) wordt als subsleutel met genummerde waarden geschreven. Het formaat kent `**delvals.` om oude waarden te wissen. Dat is niet gebouwd. Niet vastgesteld is of een kortere lijst bij een tweede toepassing de oude regels laat staan. De eerste start schrijft het beleid op een schone VM. Zo nodig meet een live-test het.
- Waar en hoe de bestanden op de VM worden neergezet (lokale beleidslagen) is werk van de eerste start, niet van deze map.
