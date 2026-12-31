# Lockdown van de build-VM

Dit is de laatste stap van de build voor het vastleggen: bij de bouwmethode `vm` (de standaard) volgen daarna de markering, een herstart en sysprep (`Prepare-Capture.ps1`), bij `aib` draait Image Builder sysprep. Het script is `image/build/vm/Lockdown.ps1` (Windows PowerShell 5.1, alleen ASCII). De gegevens staan in `image/policy/lockdown.json`. Het schema staat in `image/schemas/lockdown.schema.json`.

De lockdown haalt ingebouwde apps weg, deinstalleert OneDrive, zet WebClient en enkele Windows-onderdelen uit, controleert het auditbeleid, neemt iedereen behalve beheerders het recht af om de VM af te sluiten, ruimt op en verwijdert als allerlaatste `C:\RISE-build`. Er komt **geen herstart**. WinRM, de Azure-agent en `C:\Windows\Temp` blijven ongemoeid: de bouwmethode `vm` stuurt de VM tot het vastleggen aan met Run Command (de Azure-agent) en Image Builder heeft WinRM en de agent nodig tot sysprep. De stap draait in Azure op de bouw-VM in elke gehandhaafde bouw en slaagt (1,5 minuut in run 52470506762) [GEMETEN run 52459684480 en 52470506762]. Eén waarschuwing blijft: `OneDriveSetup.exe /uninstall` geeft afsluitcode -2147219813 (0x8004069B); wat die code betekent, is niet gemeten. Het resultaat op het image is voor OneDrive wel gemeten: de aanvalstest vindt `OneDrive.exe` niet en een vers profiel van een student heeft geen OneDrive-map [GEMETEN run 52459684480 en 52470506762].

## Hoe het draait

De build roept de stap met `-Apply` aan (`ConvertTo-PostPackCustomizer` in `image/build/ImageBuild.Lib.ps1`; het sjabloon van Image Builder en de bouwmethode `vm` doen dat allebei). Een eerdere versie van het sjabloon startte de stap zonder parameters (`post-pack-steps.json` kent alleen `name` en `path`), en een script dat standaard alleen plant, zou dan in de build niets doen. Daarom kiest het script zelf de modus als er geen parameters zijn; dat blijft als vangnet.

| Aanroep | Modus |
|---|---|
| `-Apply` | uitvoeren |
| `-Plan` | plan: toont wat het zou doen en verandert niets |
| `-Apply` en `-Plan` samen | fout |
| niets, en `C:\RISE-build\policy\lockdown.json` bestaat, en geen `-DataPath` | uitvoeren (het vangnet voor een aanroep zonder parameters; de build gebruikt `-Apply`) |
| niets, in elk ander geval (ook met `-DataPath`) | plan |

Uitvoeren weigert altijd, ook met `-Apply`, als een van deze dingen niet klopt:

- het proces draait niet als beheerder;
- `C:\RISE\build-info.json` ontbreekt (dat bestand schrijft `Install-Payload.ps1`; op een werkplek bestaat het niet);
- `-Root` heet niet `RISE` of `-StagingRoot` heet niet `RISE-build` (een verkeerde map wordt dus nooit gewist).

Op een werkplek doet het script daarom nooit iets: lokaal draai je alleen het plan (`-DataPath image\policy\lockdown.json`). Voor de tests verleggen `-Root`, `-StagingRoot`, `-WindowsDirectory`, `-TempDirectory` en `-Provider` de machine. Een provider is een scriptblock dat een stuk van de machine vervangt (apps, diensten, onderdelen, register, logboeken). Een onbekende providernaam is een fout. Er is bewust geen provider die het register schrijft.

Elke fout laat het script falen, maar eerst draaien de andere punten door, zodat een build alle fouten tegelijk toont. Na een fout blijft `C:\RISE-build` staan en schrijft het script geen staat.

## Volgorde

| Stap | Naam in de staat | Wat |
|---|---|---|
| 1 | `appx-provisioned`, `appx-installed` | eerst alle genoemde apps uit de provisioning, dan per gebruiker (`Remove-AppxProvisionedPackage -Online`, `Remove-AppxPackage -AllUsers`). Daarna controleert het dat ze weg zijn |
| 2 | `onedrive` | `OneDriveSetup.exe /uninstall` (SysWOW64, anders System32) en de waarde `OneDriveSetup` uit de Run-sleutel van de Default-hive |
| 3 | `services` | WebClient: opstarttype Disabled en stoppen |
| 4 | `features` | optionele onderdelen uitzetten (`Disable-WindowsOptionalFeature -NoRestart`) |
| 5 | `capabilities` | Features on Demand verwijderen (`Remove-WindowsCapability`) |
| 6 | `audit` | alleen lezen: de opdrachtregel van procescreatie mag niet aan staan |
| 7 | `user-rights` | het recht om af te sluiten (`SeShutdownPrivilege`), af te sluiten op afstand (`SeRemoteShutdownPrivilege`) en een computer uit een dockingstation te halen (`SeUndockPrivilege`) alleen voor Administrators, met `secedit` (zie *Gebruikersrechten*). Leest eerst de huidige waarden, zet alleen die drie rechten, leest daarna terug en faalt als een ander recht veranderde |
| 8 | `temp-files` | alleen `rise-*` en `*.rise-tmp` in de mappen voor tijdelijke bestanden (ook `rise-step-<naam>.ps1`, als het sjabloon de stappen zo neerzet), en `*.rise-tmp` onder `C:\RISE` |
| 9 | `logs` | `C:\RISE\logs` leegmaken, aanmaken als hij ontbreekt en de rechten zetten: alleen SYSTEM en beheerders, geen erfelijkheid. De build hoort dat te doen (`image/payload/README.md`); anders maakt de eerste start de map aan met de rechten van `C:\RISE` en kan een student de logs lezen. Het script leest de rechten terug en faalt als er iemand anders bij kan |
| 10 | `state-empty` | controleren dat `C:\RISE\state` niets van een eerdere VM bevat |
| 11 | `event-logs` | de logboeken van de build leegmaken |
| 12 | `remove-staging` | `C:\RISE-build` verwijderen (drie pogingen) |
| daarna | | `C:\RISE\state\lockdown.json` schrijven |

Een naam die niet bestaat, is geen fout. Een naam die niet in een lijst staat, blijft. Een pakket dat Windows als `NonRemovable` of `IsFramework` markeert, blijft staan, ook als het in de lijst staat.

## De gegevens

Elk punt in `lockdown.json` heeft een `reason`, een `source` en een `evidence`.

| `evidence` | Betekenis |
|---|---|
| `BRON` | Microsoft-documentatie of een in-box ADMX zegt het |
| `AFGELEID` | volgt uit een bron en het ontwerp; de afleiding staat in `reason` |
| `ANECDOTE` | alleen een bron van een derde (forum, blog, antwoord op een vraag) |
| `AANNAME` | geen bron; een VM moet het bevestigen. `source` mag dan leeg zijn |

| Sectie | Verwijderen of uitzetten | Niet aanraken |
|---|---|---|
| `appx` | 25 apps | 23 namen en patronen |
| `services` | 1 dienst (`WebClient`) | 23 diensten en patronen |
| `features` | 9 onderdelen | 5 |
| `capabilities` | 2 | 4 |
| `userRights` | 3 rechten (`SeShutdownPrivilege`, `SeRemoteShutdownPrivilege`, `SeUndockPrivilege`), alleen voor Administrators | 4 rechten: 3 voor aanmelden en diensten en `SeTimeZonePrivilege` |
| `eventLogs` | 7 logboeken | `Security`, `System`, `Application` |
| `cleanup` | 2 patronen voor tijdelijke bestanden | `C:\Windows\Temp` zelf |

Het script controleert de gegevens bij elke aanroep. Een punt dat wordt aangepakt en tegelijk in 'niet aanraken' staat, een naam met een jokerteken in een lijst om te verwijderen, een dubbele naam, een patroon voor tijdelijke bestanden zonder `rise`, een punt zonder reden en een bron die ontbreekt bij een andere status dan `AANNAME` maken het bestand ongeldig. De tests controleren hetzelfde op het bestand in de repository, en ook dat elke dienst waaraan een firewallregel is gebonden en elk pakket dat `windows.json` tegen terugkeer blokkeert, klopt met deze lijsten.

### Apps

De namen komen uit de in-box `AppxPackageManager.admx` (Windows 11, het beleid *Remove default Microsoft Store packages*): voor die pakketten biedt Microsoft zelf een beleid om ze te verwijderen. Vijf namen staan niet in die lijst en zijn alleen waargenomen op een Windows 11-werkplek: `Microsoft.YourPhone`, `MicrosoftWindows.CrossDevice`, `MicrosoftWindows.Client.WebExperience`, `Microsoft.BingSearch` en `Microsoft.XboxGamingOverlay`. Twee pakketten van OneDrive (`Microsoft.OneDriveSync`, `Microsoft.OneDrive.Photos`) zijn ook alleen waargenomen. Dat zijn de zeven aannames. Of de Marketplace-image ze heeft, is niet gemeten.

Niet in de opdracht, wel in de lijst (zie `reason`): Foto's, Knipprogramma (`Microsoft.ScreenSketch`), Sticky Notes en To Do. De reden is besluit 8 en 10 of notitie i3 rij 14. Wie ze wil houden, haalt ze uit de lijst en zet ze bij 'niet aanraken'.

Blijven staan, met reden: Rekenmachine, Kladblok, Paint, Windows Terminal en Media Player, de raamwerken (`VCLibs`, `UI.Xaml`, `NET.Native`, `WindowsAppRuntime`), de Store en App Installer, Windows Security, de Entra-aanmelding, de onderdelen van de shell en Edge.

### Diensten, onderdelen, mogelijkheden

- **WebClient** gaat uit op verzoek van de eigenaar van applicatiecontrole. Learn (*Applications that can bypass App Control*, voetnoot 3) zegt dat je de dienst ook uitzet als je de WebDAV-DLL's `davsvc.dll` en `webclnt.dll` blokkeert, met een groepsbeleid of MDM. De lockdown zet het opstarttype direct op Disabled. Een beleid voor systeemdiensten is niet gemeten.
- **Onderdelen**: SMB1, Windows PowerShell 2.0, Telnet-client, TFTP, Windows Sandbox, WSL, Microsoft Print to PDF en Microsoft XPS Document Writer (besluit 11). Namen uit Learn: `SMB1Protocol`, `TelnetClient`, `TFTP`, `Containers-DisposableClientVM`, `Microsoft-Windows-Subsystem-Linux`. De namen van PowerShell 2.0 en van de twee printeronderdelen komen van een derde (status `ANECDOTE`). Microsoft haalt PowerShell 2.0 vanaf Windows 11 24H2 (augustus 2025) uit Windows; op een nieuwe build is het onderdeel dus waarschijnlijk afwezig.
- **Mogelijkheden**: Quick Assist en Steps Recorder. De naam telt tot de tildes (`App.Support.QuickAssist`); de versie achter de tildes doet er niet toe.
- Hyper-V, `VirtualMachinePlatform`, `HypervisorPlatform`, `NetFx*` en Defender blijven staan, zodat Trusted Launch, VBS en geheugenintegriteit (HVCI) niet breken. Dat is een aanname.
- Een onderdeel dat een herstart vraagt, wordt gemeld (`restartNeeded` in de staat). De lockdown herstart niet.

### Updates van de host: diensten en geplande taken uit

Hosts doen nooit zelf updates (besluit van de eigenaar, 30 december 2026): een proces bouwt het image opnieuw en werkt het bij; de bouw-VM mag vóór de lockdown en het vastleggen wel updaten (Windows Update in de bouw), maar een gebouwd image niet meer. De lockdown zet daarom uit (`services.disable` en de sectie `scheduledTasks` in `lockdown.json`): de diensten `wuauserv`, `UsoSvc`, `WaaSMedicSvc`, `edgeupdate` en `edgeupdatem`, en de geplande taken van Edge Update (`\MicrosoftEdgeUpdate*`), van de updates van Office (`\Microsoft\Office\Office Automatic Updates*` en `Office Feature Updates*`), van Windows Update, de Update Orchestrator en WaaSMedic. Een item met `optional: true` is een poging: bestaat het niet of weigert Windows het (WaaSMedic is beschermd), dan is dat een waarschuwing (`skipped`) en geen fout; zonder `optional` is een mislukking een fout. Het beleid erbij staat in `image/policy/registry` (`NoAutoUpdate`, een dummy-updateserver, Delivery Optimization uit, Defender zonder bronnen voor handtekeningen). De probe-check `hostUpdatesOff` controleert het, en de taak `RISE Update Guard` zet het na een opstart, elk kwartier en bij een nieuw opstarttype weer uit (`image/payload/README.md`, 'Hosts doen geen updates').

Bewust niet uitgezet: `BITS` (Learn: het opstarttype hoort niet op Disabled) en `DoSvc` (Delivery Optimization gaat uit met het beleid `DODownloadMode`). De beleidsinstellingen van Edge Update staan in de documentatie als alleen voor een AD-domein; of ze op een Entra-VM werken, is niet gemeten (proef 7). Daarom gaan ook de diensten en de taken van Edge Update uit. Op de test-VM van versie 2026.12.18 stond `wuauserv` ongeveer 11 minuten na de eerste start weer op Handmatig [GEMETEN]; of WaaSMedic dat deed, is niet vastgesteld. NIET GEMETEN: wat de uitgezette taken en diensten verder op een echte bouw-VM veranderen (de samenvatting noemt alleen waarschuwingen).

### Gebruikersrechten (afsluiten en het token van de student)

Ontwerp, besluit 2: studenten mogen de VM niet afsluiten of herstarten; het recht om de computer af te sluiten is voor hen verwijderd. `NoClose` in `shell.json` verbergt alleen de knop. Het recht zelf stond nergens in de repository: de codereview wees daarop. Dit deel van de lockdown neemt het af.

- **Wat.** `SeShutdownPrivilege` (*Shut down the system*) en `SeRemoteShutdownPrivilege` (*Force shutdown from a remote system*) alleen voor `*S-1-5-32-544` (Administrators). Learn: op een Windows-client heeft *Shut down the system* standaard Administrators, Backup Operators en Users; *Force shutdown from a remote system* alleen Administrators. Het tweede recht staat dus al goed en de lockdown legt het vast. Learn zegt ook dat dit recht op een RD-sessiehost hoort te ontbreken bij gebruikers die geen reden hebben om te herstarten. Afmelden heeft het recht niet nodig: Learn (`ExitWindowsEx`) vraagt `SE_SHUTDOWN_NAME` alleen voor afsluiten, herstarten en uitzetten.
- **`SeUndockPrivilege` (sinds 25 december 2026).** De aanvalstest toonde het token van de student (overlay-run op 2026.12.4): `SeChangeNotifyPrivilege`, `SeUndockPrivilege`, `SeIncreaseWorkingSetPrivilege` en `SeTimeZonePrivilege`. *Remove computer from docking station* gaat (Learn) over het losmaken van een draagbare computer uit zijn dockingstation zonder aan te melden; een VM heeft geen dockingstation, dus het recht heeft hier geen functie en de lockdown zet het op alleen Administrators (het staat dan niet meer in het token van een student). Dat is afgeleid; er is niets gemeten dat een student het nodig heeft. De aanvalstest (`no-shutdown-right`) toetst alleen de twee afsluitrechten, maar `acceptance.log` toont in de regel `rechten van de student:` het hele token: in run 52459684480 en 52470506762 staan daar alleen `SeChangeNotifyPrivilege`, `SeIncreaseWorkingSetPrivilege` en `SeTimeZonePrivilege`, dus `SeUndockPrivilege` is uit het token van de student verdwenen [GEMETEN].
- **`SeTimeZonePrivilege` blijft staan** (zie `userRights.keep`). Learn (*Change the time zone*, standaard Administrators, LOCAL SERVICE en Users) noemt het risico klein: 'the system time is not affected'; de student heeft `SeSystemtimePrivilege` niet en kan de klok dus niet verzetten, alleen de weergegeven tijdzone. Of tijdzone-omleiding van AVD (de sessie toont de tijdzone van het apparaat van de student) of het automatisch instellen van de tijdzone het recht van Users nodig heeft, is niet gedocumenteerd gevonden en niet gemeten; een regressie zou pas in een echte AVD-sessie blijken. Wie het toch weg wil, zet `SeTimeZonePrivilege` in `userRights.set` (Administrators en `*S-1-5-19`, LOCAL SERVICE) en laat de AVD-sessie eerst meten dat de tijdzone van de sessie nog klopt.
- **Hoe.** Met `secedit.exe`, geen eigen tool. Eerst `secedit /export /cfg <tijdelijke map>\export.inf /areas user_rights` en het deel `[Privilege Rights]` lezen. Klopt een recht al, dan gebeurt er niets. Anders schrijft het script een sjabloon met **alleen** de rechten die niet kloppen en draait `secedit /configure /db <nieuwe tijdelijke database> /cfg <sjabloon> /areas user_rights`. De database is nieuw en bevat verder niets, dus er is niets anders dat kan worden toegepast. `/overwrite` en de database van het systeem zijn niet gebruikt. Daarna exporteert het opnieuw en controleert het dat de rechten uit de lijst precies goed staan **en dat elk ander recht gelijk is aan de toestand van voor het schrijven**. Anders faalt de build.
- **Het sjabloon** is UTF-16 met BOM, zoals de exports van secedit zelf. De namen en SID's zijn gecontroleerd, zodat er geen extra regel of deel in het sjabloon kan komen. Een test eist dat `secedit.exe` een keer in het script staat, alleen met `/export` en `/configure`, en altijd met `/areas user_rights`.
- **Plan-modus** leest wel (de export gaat naar een tijdelijke map die daarna verdwijnt) en schrijft nooit. Zonder beheerdersrechten geeft het plan een waarschuwing en uitvoeren een fout.
- **De staat** noemt de rechten die veranderden en hoeveel accounts er voor en na waren, zonder SID's van de VM.
- In het gegevensbestand staan `SeNetworkLogonRight` (WinRM tot sysprep), `SeRemoteInteractiveLogonRight` (aanmelden via AVD) en `SeServiceLogonRight` (diensten) onder 'niet aanraken', met reden. De controle na het schrijven geldt voor alle rechten.
- Een wijziging van een recht werkt pas bij de volgende aanmelding van het account (Learn). Studenten melden zich pas aan na de eerste start.

### Niet aanraken

Diensten: `RdAgent`, `RDAgentBootLoader`, `WindowsAzureGuestAgent`, `WindowsAzureTelemetryService`, `WinRM`, `seclogon`, `TermService`, `Dnscache`, `Dhcp`, `sppsvc`, `CryptSvc`, `AppIDSvc`, `gpsvc`, `EventLog`, `Winmgmt`, `BITS`, `DoSvc`, `Schedule`, `msiserver`, `TrustedInstaller` en `vmic*`. (`wuauserv`, `UsoSvc` en `WaaSMedicSvc` gaan uit: zie 'Updates van de host'.) Waarom, staat per dienst in `lockdown.json`. De drie belangrijkste redenen: de verborgen laatste stap van Image Builder wacht op de Azure-agent en heeft WinRM nodig (notitie i5 par. 3; alleen bij `aib`), en de bouwmethode `vm` stuurt de VM tot het vastleggen aan met Run Command, dus met de Azure-agent; de firewallregels van `image/policy/firewall/base.json` zijn aan diensten gebonden; `AppIDSvc` moet kunnen draaien voor AppLocker. Een test controleert dat elke dienst waaraan de firewall een regel bindt, in deze lijst staat.

## Auditbeleid: de keuze

De lockdown zet **de opdrachtregel in procescreatie (gebeurtenis 4688) niet aan**. De registratietoken van de host staat op de opdrachtregel van `msiexec`; met de opdrachtregel aan komt het in het beveiligingslogboek (ontwerp, besluit 6; `image/payload/README.md`, MsiHiddenProperties). Notitie i3 par. 5 stelde het aanzetten voor; de eigenaar heeft dat afgewezen.

- Bron voor het gedrag: Learn, *Command line process auditing* (uit of niet geconfigureerd: de opdrachtregel staat niet in de gebeurtenis; aan: leesbare tekst voor iedereen die het logboek leest) en de in-box `AuditSettings.admx`: sleutel `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit`, waarde `ProcessCreationIncludeCmdLine_Enabled`, aan is 1, uit is 0.
- De lockdown **leest** die waarde. Staat hij op 1, dan faalt de build met een melding. Het plan waarschuwt alleen. Het script heeft geen enkele functie die het register schrijft: die sleutel hoort bij het beleid (`image/policy/registry`).
- Een ander beleid op de VM (Intune, domein) kan de waarde later nog aanzetten. De probe hoort dat te controleren (verzoek hieronder).
- *Audit Process Creation* zonder opdrachtregel is niet aangezet. De opdracht staat het toe, maar het ontwerp vraagt er geen besluit om en de aanvalstest leest AppLocker en CodeIntegrity. Aanzetten vraagt eerst een meting van de grootte van het beveiligingslogboek en van het effect op sysprep.

## De uitvoer

`C:\RISE\state\lockdown.json` (schema `image/schemas/lockdown-state.schema.json`) bestaat alleen na een lockdown die volledig slaagde. Het is het laatste dat het script schrijft, na het verwijderen van `C:\RISE-build`. Het noemt per stap wat is gewijzigd, wat al goed was, wat niet bestond en wat is overgeslagen, in de volgorde van uitvoering, en de SHA-256 van het gegevensbestand. Het bevat geen ID's, geen profielgegevens en geen namen van tijdelijke bestanden (alleen aantallen).

`state` mag verder niets bevatten. Staat er een bestand van een eerdere VM (bijvoorbeeld `profile.json`), dan faalt de lockdown met de naam van het bestand, nooit met de inhoud. Het script verwijdert zo'n bestand niet zelf.

## Tests

| Bestand | Host | Wat |
|---|---|---|
| `image/tests/Test-Lockdown.vm.ps1` | Windows PowerShell 5.1 | het script met nepproviders in een tijdelijke map: plan verandert niets (schrijffuncties geven een fout), modi en weigeringen, apps, OneDrive, diensten, onderdelen, mogelijkheden, audit, gebruikersrechten (ook de echte functies voor het sjabloon en de export, met een nep-secedit), opruimen, `state`, `logs` (ook de echte functies voor de rechten, op een tijdelijke map), logboeken, volgorde en staat, ongeldige gegevens, dat de nepproviders alle providers van het script dekken, en de controle op ASCII, syntaxis en verboden opdrachten (ook dat `secedit` alleen voor de gebruikersrechten is) |
| `image/tests/Test-LockdownData.ps1` | PowerShell 7 | het schema, de lijsten 'niet aanraken', de rechten voor afsluiten, de koppeling met de firewall en `windows.json`, het schema van de staat, `Read-PostPackStep` en het manifest, en het script in PowerShell 7 |
| `image/tests/live/Live-Lockdown-Inventory.vm.ps1` | Windows PowerShell 5.1, alleen op de runner | het plan met de echte leesfuncties (ook `secedit /export`) en schrijffuncties die een fout geven; meldt wat van de lijst bestaat en wat de twee rechten nu zijn; een momentopname voor en na (apps, opstarttypes van diensten, onderdelen, de twee rechten, aantal gebeurtenissen per logboek) bewijst dat er niets veranderde. De toets verwijdert of zet niets uit en roept `secedit` alleen aan met `/export` |

Elke test van het script draait in een tijdelijke map en raakt deze machine niet aan.

## Gemeten op de runner

De live toets draaide op de runner van GitHub: Windows Server 2025 Datacenter, build 26100, Windows PowerShell 5.1 (geen Windows 11). Het plan met de echte leesfuncties slaagde zonder fout en zonder 'niet gelezen': het lezen van apps, diensten, onderdelen, mogelijkheden, register, logboeken en gebruikersrechten werkt.

| Wat | Gemeten |
|---|---|
| Apps | 6 pakketten in de provisioning en 50 voor alle gebruikers. Van de 25 namen uit de lijst bestaat er een: `Microsoft.WindowsFeedbackHub` (provisioning en alle gebruikers). Een Windows 11-image is niet gemeten |
| OneDrive | `OneDriveSetup.exe` ontbreekt in `SysWOW64` en `System32` |
| WebClient | bestaat niet als dienst |
| Onderdelen die bestaan | `SMB1Protocol` (DisabledWithPayloadRemoved), `TelnetClient` (Disabled), `TFTP` (Disabled), `Microsoft-Windows-Subsystem-Linux` (Enabled), `Printing-PrintToPDFServices-Features` (Enabled) en `Printing-XPSServices-Features` (Disabled) |
| Onderdelen die niet bestaan | `MicrosoftWindowsPowerShellV2`, `MicrosoftWindowsPowerShellV2Root` (past bij KB5065506) en `Containers-DisposableClientVM` |
| Mogelijkheden | `App.StepsRecorder` bestaat en is geïnstalleerd; `App.Support.QuickAssist` bestaat niet |
| Audit | `ProcessCreationIncludeCmdLine_Enabled` is niet gezet |
| Logboeken | alle 7 logboeken uit de lijst bestaan |
| Gebruikersrechten | `secedit /export /cfg <bestand> /areas user_rights` werkt en geeft 31 rechten. `SeShutdownPrivilege` is `*S-1-5-32-544,*S-1-5-32-551` (Administrators en Backup Operators: de standaard van een server volgens Learn; op een Windows 11-client heeft Users het recht ook) en `SeRemoteShutdownPrivilege` is `*S-1-5-32-544`. De export schrijft de ingebouwde groepen als SID met een sterretje, en het script leest dat goed. Het plan zou `SeShutdownPrivilege` op `*S-1-5-32-544` zetten. Schrijven is niet geprobeerd |
| Wat vanzelf verandert | de status (Running of Stopped) van diensten op aanvraag, zoals `WaaSMedicSvc` en `TrustedInstaller`, veranderde tijdens de eerste run van de toets. De toets vergelijkt daarom het opstarttype. Het aantal gebeurtenissen per logboek loopt vanzelf op; de toets eist dat het niet daalt |

De namen van de onderdelen bestaan dus op Windows Server 2025. Dat bevestigt de namen, niet dat ze op een Windows 11-client bestaan of aan staan.

## Open punten

Wat alleen een build-VM kan bevestigen. De tests gebruiken nepproviders en de live test op de runner leest alleen. De schrijffuncties van het script (alles wat iets verwijdert of uitzet) zijn wel op de bouw-VM in Azure gedraaid: de stap `lockdown` slaagt in elke gehandhaafde bouw [GEMETEN run 52459684480 en 52470506762]. Wat elke stap daar precies deed, staat niet in de samenvatting (alleen de waarschuwingen); op het image zijn de gevolgen voor OneDrive en voor het token van de student gemeten (zie hieronder), de rest niet. De functies voor de rechten van `logs` zijn daarnaast op een tijdelijke map uitgeprobeerd, en het lezen van de gebruikersrechten (`secedit /export`) op de runner.

1. **Apps verwijderen op een echte image.** Of `Remove-AppxProvisionedPackage` en `Remove-AppxPackage -AllUsers` alle 25 namen aankunnen. Dat sysprep daarna slaagt, is gemeten (sinds de rooktest van 23 december 2026, ook in run 52470506762) [GEMETEN]; welke apps er echt verdwenen zijn, staat niet in de samenvatting. Vooral `MicrosoftWindows.CrossDevice`, `MicrosoftWindows.Client.WebExperience` en `Microsoft.YourPhone` zijn niet beschreven. Of Start en zoeken blijven werken zonder `WebExperience` ook.
2. **OneDrive.** Geen Microsoft-procedure gevonden (notitie i3 [OPEN]). `OneDriveSetup.exe /uninstall` is een aanname, en de naam van de Run-waarde `OneDriveSetup` staat niet in Learn. Gemeten op de bouw-VM (run 52459684480 en 52470506762): de lockdown meldt `C:\Windows\System32\OneDriveSetup.exe gaf exitcode -2147219813` (0x8004069B); het bestand bestaat dus in `System32` van de Marketplace-image, en de betekenis van die code is niet gemeten. Gemeten op het image: het bestand staat er na de lockdown nog en de verbodsbasis blokkeert het (Code Integrity 3077), `OneDrive.exe` ontbreekt en een nieuw profiel toont geen OneDrive (`profile-onedrive` schoon) [GEMETEN]. Of het uninstall-commando iets deed, volgt daar niet uit.
3. **Namen van onderdelen op Windows 11.** De namen bestaan op de runner (Windows Server 2025). Of ze op Windows 11 25H2 bestaan en aan staan, meldt `Get-WindowsOptionalFeature -Online` op de build-VM. Een naam die niet bestaat, is geen fout, maar dan blijft het onderdeel aan.
4. **Herstart bij onderdelen.** Een onderdeel dat een herstart vraagt, blijft `DisablePending`. Of dat sysprep stoort, en of het na de eerste start klaar is, is niet gemeten.
5. **Steps Recorder.** Het onderdeel bestaat op Windows Server 2025 (build 26100). Op Windows 11 25H2 is het niet gemeten.
6. **Logboeken leegmaken.** Learn zegt dat `Sysprep /generalize` de logboeken ook wist. Deze stap is dus een extra veiligheid. Niet gemeten of de logboeken bij de eerste start inderdaad leeg zijn. De naam van het klassieke logboek `Windows PowerShell` komt uit de opdracht; op de runner bestaat het.
7. **Trusted Launch, VBS en HVCI.** Dat de lockdown ze niet raakt, volgt uit wat de lijsten laten staan (Hyper-V en platformonderdelen). Gemeten: de probe van de test-VM's (Trusted Launch) uit het image meldde `ready=true`, en dat eist `vbsRunning` en `hvciRunning` (VBS en HVCI draaien) [GEMETEN run 52459684480 en 52470506762].
8. **De stap draait met `-Apply`.** De build roept de lockdown met `-Apply` aan, in beide bouwmethoden. Dat het script op de bouw-VM in Azure uitvoert, is gemeten: de stap `lockdown` slaagt in elke gehandhaafde bouw [GEMETEN run 52459684480 en 52470506762]. Dat Image Builder de stappen zo aanroept (de methode `aib`), is niet in Azure gemeten.
9. **Andere diensten.** De notities (i3 par. 3.3) noemen `RemoteRegistry`, SSDP en UPnP, `WinHttpAutoProxySvc` en de NetBT-dienst als [OPEN]. De Xbox-diensten (`XblAuthManager`, `XblGameSave`, `XboxGipSvc`, `XboxNetApiSvc`) staan niet in de notities. De lockdown raakt geen van allen aan.
10. **Gebruikersrechten voor afsluiten.**
    - *Wat `/export` leest.* Learn zegt van `secedit /export`: 'exports security settings stored in a database'. Zonder `/db` is dat de systeemdatabase. Een antwoord op Microsoft Q&A zegt dat de export de actuele toestand toont, maar dat is geen documentatie. Op de runner geeft de export de standaardwaarden van de server (zie hierboven), wat past bij beide uitleggen; zonder schrijven valt het niet te onderscheiden. De controle na het schrijven leest met dezelfde opdracht. Toont de export na `/configure` de wijziging niet, dan faalt de build met een duidelijke melding en weet je dat dit kanaal niet volstaat.
    - *Echte werking.* Gemeten op 25 december 2026 (volle bouw 2026.12.4, overlay-run op een test-VM): `secedit /configure` met een nieuwe database en een sjabloon deed wat gevraagd was. Het token van de tijdelijke student (aanmelding INTERACTIVE) had `SeShutdownPrivilege` en `SeRemoteShutdownPrivilege` niet (poging `no-shutdown-right`, `blocked`) en wel `SeChangeNotifyPrivilege`, `SeUndockPrivilege`, `SeIncreaseWorkingSetPrivilege` en `SeTimeZonePrivilege`. Dat `shutdown.exe /r /t 0` echt wordt geweigerd, is niet gemeten (de poging draait geen afsluitopdracht).
    - *Na sysprep en de eerste start.* Gemeten op 25 december 2026: de afsluitrechten ontbraken in het token van de student op de test-VM van het image, dus ze bleven na sysprep en de eerste start. Het recht `SeUndockPrivilege` (sinds 25 december 2026 in de lijst) is in run 52459684480 en 52470506762 ook gemeten: het ontbreekt in het token van de student op de test-VM van het image [GEMETEN].
    - *Gevolgen.* Backup Operators en Users verliezen het recht. Learn noemt dat het recht ook nodig is voor slaapstand, energiebeheer en om een afsluiting te annuleren: studenten kunnen die dus niet meer instellen. Of een AVD-sessie, de Azure-agent of Windows Update iets nodig heeft van `Users` of `Backup Operators`, is niet gemeten (alleen Administrators en SYSTEM horen erbij te kunnen).
    - *Controle achteraf.* De probe of de acceptatietest hoort met het token van een standaardgebruiker te controleren dat `SeShutdownPrivilege` ontbreekt in `whoami /priv` (verzoek hieronder).
11. **Rechten van `logs`.** De functies zijn op een tijdelijke map geprobeerd (erfelijkheid uit, alleen SYSTEM en Administrators, volledige controle). Op de build-VM en na sysprep is niet gemeten dat de rechten blijven en dat de eerste start (SYSTEM) erin kan schrijven. Dat laatste volgt uit de rechten van SYSTEM.

## Verzoeken aan andere eigenaars

- **Bouwketen** (`image/build/post-pack-steps.json`): de lockdown moet de **laatste** stap zijn (dat is hij al: `shell`, `policy`, `firstboot`, `lockdown`). De bouw roept de stap met `-Apply` aan (zie 'Hoe het draait'); zonder parameters werkt de stap ook, zolang `C:\RISE-build\policy\lockdown.json` er staat (dat levert het manifest) en `C:\RISE\build-info.json` bestaat.
- **Runtime en probe**: een controle dat `ProcessCreationIncludeCmdLine_Enabled` niet op 1 staat, omdat een ander beleid de waarde later kan aanzetten. Optioneel: `state\lockdown.json` als bewijs dat de lockdown slaagde.
- **Probe en acceptatietest**: een controle met het token van een standaardgebruiker (een student, bijvoorbeeld via een aangemelde sessie of een taak onder een testaccount) dat `SeShutdownPrivilege` en `SeRemoteShutdownPrivilege` niet in het token staan (`whoami /priv`), en dat `shutdown.exe /r /t 0` wordt geweigerd. Een beheerder houdt het recht. De controle van het token hoort bij de eerste aanmelding van een student, want een wijziging werkt pas bij de volgende aanmelding.
