# Lockdown van de build-VM

Dit is de laatste stap van de build, vlak voordat Image Builder sysprep draait. Het script is `image/build/vm/Lockdown.ps1` (Windows PowerShell 5.1, alleen ASCII). De gegevens staan in `image/policy/lockdown.json`. Het schema staat in `image/schemas/lockdown.schema.json`.

De lockdown haalt ingebouwde apps weg, deinstalleert OneDrive, zet WebClient en enkele Windows-onderdelen uit, controleert het auditbeleid, ruimt op en verwijdert als allerlaatste `C:\RISE-build`. Er komt **geen herstart**. WinRM, de Azure-agent en `C:\Windows\Temp` blijven ongemoeid: Image Builder heeft ze nodig tot sysprep.

## Hoe het draait

Image Builder start de stap **zonder parameters** (`post-pack-steps.json` kent alleen `name` en `path`; zie ook *Let op: Image Builder roept de stappen zonder -Apply aan* in `image/build/vm/README.md`). Een script dat standaard alleen plant, zou in de build niets doen. Daarom kiest het script zelf de modus. Gaat het sjabloon de stappen later met `-Apply` aanroepen (het voorstel in dat bestand), dan werkt het script ook zo.

| Aanroep | Modus |
|---|---|
| `-Apply` | uitvoeren |
| `-Plan` | plan: toont wat het zou doen en verandert niets |
| `-Apply` en `-Plan` samen | fout |
| niets, en `C:\RISE-build\policy\lockdown.json` bestaat, en geen `-DataPath` | uitvoeren (zo draait Image Builder het) |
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
| 7 | `temp-files` | alleen `rise-*` en `*.rise-tmp` in de mappen voor tijdelijke bestanden (ook `rise-step-<naam>.ps1`, als het sjabloon de stappen zo neerzet), en `*.rise-tmp` onder `C:\RISE` |
| 8 | `logs` | `C:\RISE\logs` leegmaken, aanmaken als hij ontbreekt en de rechten zetten: alleen SYSTEM en beheerders, geen erfelijkheid. De build hoort dat te doen (`image/payload/README.md`); anders maakt de eerste start de map aan met de rechten van `C:\RISE` en kan een student de logs lezen. Het script leest de rechten terug en faalt als er iemand anders bij kan |
| 9 | `state-empty` | controleren dat `C:\RISE\state` niets van een eerdere VM bevat |
| 10 | `event-logs` | de logboeken van de build leegmaken |
| 11 | `remove-staging` | `C:\RISE-build` verwijderen (drie pogingen) |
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

### Niet aanraken

Diensten: `RdAgent`, `RDAgentBootLoader`, `WindowsAzureGuestAgent`, `WindowsAzureTelemetryService`, `WinRM`, `seclogon`, `TermService`, `Dnscache`, `Dhcp`, `sppsvc`, `CryptSvc`, `AppIDSvc`, `gpsvc`, `EventLog`, `Winmgmt`, `BITS`, `wuauserv`, `UsoSvc`, `WaaSMedicSvc`, `Schedule`, `msiserver`, `TrustedInstaller` en `vmic*`. Waarom, staat per dienst in `lockdown.json`. De drie belangrijkste redenen: de verborgen laatste stap van Image Builder wacht op de Azure-agent en heeft WinRM nodig (notitie i5 par. 3); de firewallregels van `image/policy/firewall/base.json` zijn aan diensten gebonden; `AppIDSvc` moet kunnen draaien voor AppLocker. Een test controleert dat elke dienst waaraan de firewall een regel bindt, in deze lijst staat.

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
| `image/tests/Test-Lockdown.vm.ps1` | Windows PowerShell 5.1 | het script met nepproviders in een tijdelijke map: plan verandert niets (schrijffuncties geven een fout), modi en weigeringen, apps, OneDrive, diensten, onderdelen, mogelijkheden, audit, opruimen, `state`, `logs` (ook de echte functies voor de rechten, op een tijdelijke map), logboeken, volgorde en staat, ongeldige gegevens, dat de nepproviders alle providers van het script dekken, en de controle op ASCII, syntaxis en verboden opdrachten |
| `image/tests/Test-LockdownData.ps1` | PowerShell 7 | het schema, de lijsten 'niet aanraken', de koppeling met de firewall en `windows.json`, het schema van de staat, `Read-PostPackStep` en het manifest, en het script in PowerShell 7 |
| `image/tests/live/Live-Lockdown-Inventory.vm.ps1` | Windows PowerShell 5.1, alleen op de runner | het plan met de echte leesfuncties en schrijffuncties die een fout geven; meldt wat van de lijst bestaat; een momentopname voor en na (apps, opstarttypes van diensten, onderdelen, aantal gebeurtenissen per logboek) bewijst dat er niets veranderde. De toets verwijdert of zet niets uit |

Elke test van het script draait in een tijdelijke map en raakt deze machine niet aan.

## Gemeten op de runner

De live toets draaide op de runner van GitHub: Windows Server 2025 Datacenter, build 26100, Windows PowerShell 5.1 (geen Windows 11). Het plan met de echte leesfuncties slaagde zonder fout en zonder 'niet gelezen': het lezen van apps, diensten, onderdelen, mogelijkheden, register en logboeken werkt.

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
| Wat vanzelf verandert | de status (Running of Stopped) van diensten op aanvraag, zoals `WaaSMedicSvc` en `TrustedInstaller`, veranderde tijdens de eerste run van de toets. De toets vergelijkt daarom het opstarttype. Het aantal gebeurtenissen per logboek loopt vanzelf op; de toets eist dat het niet daalt |

De namen van de onderdelen bestaan dus op Windows Server 2025. Dat bevestigt de namen, niet dat ze op een Windows 11-client bestaan of aan staan.

## Open punten

Wat alleen een build-VM kan bevestigen. De schrijffuncties van het script (alles wat iets verwijdert of uitzet) zijn nergens echt uitgeprobeerd: de tests gebruiken nepproviders en de live test leest alleen. Alleen de functies voor de rechten van `logs` zijn echt uitgeprobeerd, op een tijdelijke map.

1. **Apps verwijderen op een echte image.** Of `Remove-AppxProvisionedPackage` en `Remove-AppxPackage -AllUsers` alle 25 namen aankunnen, en of sysprep daarna slaagt. Vooral `MicrosoftWindows.CrossDevice`, `MicrosoftWindows.Client.WebExperience` en `Microsoft.YourPhone` zijn niet beschreven. Of Start en zoeken blijven werken zonder `WebExperience` ook.
2. **OneDrive.** Geen Microsoft-procedure gevonden (notitie i3 [OPEN]). `OneDriveSetup.exe /uninstall` is een aanname, de betekenis van een exitcode is niet gemeten, en de naam van de Run-waarde `OneDriveSetup` staat niet in Learn. Of de Marketplace-image `OneDriveSetup.exe` in `SysWOW64` of `System32` heeft, is niet gemeten (op de runner ontbreekt het). De test van het ontwerp (een nieuw profiel toont geen OneDrive) beslist.
3. **Namen van onderdelen op Windows 11.** De namen bestaan op de runner (Windows Server 2025). Of ze op Windows 11 25H2 bestaan en aan staan, meldt `Get-WindowsOptionalFeature -Online` op de build-VM. Een naam die niet bestaat, is geen fout, maar dan blijft het onderdeel aan.
4. **Herstart bij onderdelen.** Een onderdeel dat een herstart vraagt, blijft `DisablePending`. Of dat sysprep stoort, en of het na de eerste start klaar is, is niet gemeten.
5. **Steps Recorder.** Het onderdeel bestaat op Windows Server 2025 (build 26100). Op Windows 11 25H2 is het niet gemeten.
6. **Logboeken leegmaken.** Learn zegt dat `Sysprep /generalize` de logboeken ook wist. Deze stap is dus een extra veiligheid. Niet gemeten of de logboeken bij de eerste start inderdaad leeg zijn. De naam van het klassieke logboek `Windows PowerShell` komt uit de opdracht; op de runner bestaat het.
7. **Trusted Launch, VBS en HVCI.** Dat de lockdown ze niet raakt, volgt uit wat de lijsten laten staan (Hyper-V en platformonderdelen). Niet gemeten.
8. **Image Builder start het script zonder parameters.** Dat de automodus daardoor uitvoert, volgt uit `image/build/README.md` en de bicep-sjabloon. Niet in Azure gemeten.
9. **Andere diensten.** De notities (i3 par. 3.3) noemen `RemoteRegistry`, SSDP en UPnP, `WinHttpAutoProxySvc` en de NetBT-dienst als [OPEN]. De Xbox-diensten (`XblAuthManager`, `XblGameSave`, `XboxGipSvc`, `XboxNetApiSvc`) staan niet in de notities. De lockdown raakt geen van allen aan.
10. **Het recht om af te sluiten.** Ontwerp besluit 2 zegt dat studenten het recht om de computer af te sluiten missen. Nergens in de repository staat een instelling die dat doet (`NoClose` in `shell.json` verbergt alleen de knop). Dat valt buiten deze stap; het vraagt een besluit wie het zet en wanneer (build of eerste start).
11. **Rechten van `logs`.** De functies zijn op een tijdelijke map geprobeerd (erfelijkheid uit, alleen SYSTEM en Administrators, volledige controle). Op de build-VM en na sysprep is niet gemeten dat de rechten blijven en dat de eerste start (SYSTEM) erin kan schrijven. Dat laatste volgt uit de rechten van SYSTEM.

## Verzoeken aan andere eigenaars

- **Bouwketen** (`image/build/post-pack-steps.json`): de lockdown moet de **laatste** stap zijn (dat is hij al: `shell`, `policy`, `firstboot`, `lockdown`). De stap werkt zonder parameters, zolang `C:\RISE-build\policy\lockdown.json` er staat (dat levert het manifest) en `C:\RISE\build-info.json` bestaat. Het voorstel van `image/build/vm/README.md` (de stappen met `-Apply` aanroepen) werkt ook: het script kent beide.
- **Runtime en probe**: een controle dat `ProcessCreationIncludeCmdLine_Enabled` niet op 1 staat, omdat een ander beleid de waarde later kan aanzetten. Optioneel: `state\lockdown.json` als bewijs dat de lockdown slaagde.
