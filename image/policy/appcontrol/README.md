# App Control for Business: beleidsbestanden voor het examenimage

Hier staan de bronnen en de generators van de beleidsbestanden van App Control for Business (WDAC):

- een toegestane lijst (eerste basisbeleid),
- een verbodslijst (tweede basisbeleid),
- een aanvulling per pakket op de toegestane lijst.

De beleidsbestanden staan niet in de repository. De bouw maakt ze en compileert ze naar `.cip`. Op de VM staan ze onder `C:\RISE\policy\appcontrol\` (zie `image\README.md`).

Het ontwerp (besluiten 3, 4, 5 en 12, par. 6 en bijlage C) is leidend. De bronnen zijn Microsoft Learn en de onderzoeksnotitie i1.

## Bestanden

| Bestand | Wat het is |
| --- | --- |
| `RiseAppControlPolicy.psm1` | De generators, de toets op aanvullingen en de controle op de modus. Windows PowerShell 5.1 en PowerShell 7. |
| `block-list.json` | De programma's die App Control kunnen omzeilen (Microsoft) en de OneDrive-programma's van RISE, als verbodsregels op bestandsnaam. |
| `platform-signers.json` | De ondertekenaars van de platformonderdelen (Azure-agent, AVD-agent, extensies) en, in het veld `paths`, de pad-regels voor wat ongetekend is en met elke versie van map verandert (de Azure-agent en zijn `SecAgent`, de handler van de Entra-extensie, drie bestanden van de oorspronkelijke Run Command-extensie en de aangepaste acties die Windows Installer bij de installatie van de AVD-agent onder `C:\Windows\Installer` uitpakt). Nog niet vastgesteld: zie *Platformonderdelen vaststellen*. |
| `..\..\tools\Get-AppControlAuditSigners.ps1` | Haalt kandidaat-ondertekenaars uit auditgebeurtenissen (proef 2). PowerShell 7, zonder Azure. |
| `..\..\tests\fixtures\appcontrol-audit\` | Gemeten voorbeeldgebeurtenissen van de runner (tekst-XML, zonder machinegegevens). |
| `..\..\payload\scripts\lib\RiseAppControl.psm1` | De module voor de VM: activeren (plan-modus) en de staat lezen voor de probe. |
| `..\applocker\` | De AppLocker-regels voor de studenten (eigen README). |

De XML wordt met `System.Xml` gemaakt en werkt overal. Alleen drie functies roepen de cmdlets van ConfigCI aan, in een kindproces van 64-bits Windows PowerShell 5.1: `ConvertTo-RiseCip`, `Get-RiseCiFileInventory` en `Test-RiseConfigCiAvailable`. Een werkplek heeft de module ConfigCI vaak niet. In de CI draaien de toetsen met ConfigCI echt.

Voorbeeldbeleiden van Windows (`C:\Windows\schemas\CodeIntegrity\ExamplePolicies\`) zijn het begin van de twee basisbeleiden. Ze staan niet in de repository en worden bij elke bouw gelezen. Alleen voor tests bestaat `-AllowSkeleton`: een klein, zelf geschreven skelet.

## De opties (bijlage C)

Een optie staat in het beleid als `Option`-element met de naam uit het schema `cipolicy.xsd`.

| Beleid | Aan | Nooit |
| --- | --- | --- |
| Toegestane lijst | 0 Enabled:UMCI, 4 Disabled:Flight Signing, 6 Enabled:Unsigned System Integrity Policy, 10 Enabled:Boot Audit On Failure, 12 Required:Enforce Store Applications, 16 Enabled:Update Policy No Reboot, 17 Enabled:Allow Supplemental Policies, 19 Enabled:Dynamic Code Security, 20 Enabled:Revoked Expired As Unsigned | 11, 13 Managed Installer, 14 Intelligent Security Graph, 18 Disabled:Runtime FilePath Rule Protection |
| Verbodslijst | 0, 4, 6, 19, 20 | 11 en 17 (niemand mag dit beleid aanvullen) |
| Aanvulling van een pakket | 6 | 13, 14, 18 en alles wat een aanvulling niet kent |

- Optie 11 (Disabled:Script Enforcement) mag er nooit in staan. Het voorbeeldbeleid AllowAll zet die optie wel. Dan verdwijnt Constrained Language Mode in stilte. De generator haalt de optie weg en vervangt alle opties van het sjabloon door de lijst hierboven.
- Optie 3 (Enabled:Audit Mode) staat alleen in de auditversie, met `-Audit`, en in beide basisbeleiden tegelijk. Een productiebouw mag optie 3 nergens hebben. `Test-RiseAppControlPolicyMode -RequireEnforced` weigert anders.
- De auditversie en de gehandhaafde versie hebben hetzelfde beleids-ID.

## Gebruik

```powershell
Import-Module .\image\policy\appcontrol\RiseAppControlPolicy.psm1

# Toegestane lijst: de RISE-scripts en de RISE-shell worden op hash toegestaan.
$allow = New-RiseAppControlAllowPolicy -OutputPath out\base-allow.xml -Audit -RiseFiles $riseFiles

# Verbodslijst.
$deny = New-RiseAppControlDenyPolicy -OutputPath out\base-deny.xml -Audit

# Een aanvulling per pakket. Geef de map van het pakket, of de bestanden, of een inventaris.
$pack = Get-Content image\packs\mijn-pakket\pack.json -Raw | ConvertFrom-Json
New-RisePackSupplemental -Pack $pack -BasePolicyId $allow.PolicyId `
    -OutputPath out\packs\mijn-pakket.xml -InstallDir $map

# Controleren en compileren.
Test-RiseAppControlPolicyMode -Path out\base-allow.xml, out\base-deny.xml -RequireEnforced
ConvertTo-RiseCip -XmlPath out\base-allow.xml -CipPath out\base-allow.cip
```

| Functie | Doel |
| --- | --- |
| `New-RiseAppControlAllowPolicy` | Toegestane lijst. `-Audit` voegt optie 3 toe. `-RiseFiles` (paden) of `-RiseFileInventory` geeft de RISE-bestanden. |
| `New-RiseAppControlDenyPolicy` | Verbodslijst met de regels uit `block-list.json` en het COM-verbod. |
| `New-RisePackSupplemental` | Aanvulling van een pakket. `-InstallDir`, `-Files` of `-Inventory`. |
| `Test-RiseAppControlSupplemental` | De toets op een aanvulling. Geeft `IsValid`, `Errors` en `Warnings`. Met `-ThrowOnError` een fout. De pakkettoets (andere eigenaar) kan deze functie gebruiken. |
| `Test-RiseAppControlPolicyMode` | Meldt `enforced` of `audit` per basisbeleid. |
| `ConvertTo-RiseCip` | `ConvertFrom-CIPolicy` voor een beleidsbestand. |
| `Get-RiseCiFileInventory` | Scant echte bestanden met `New-CIPolicy` en geeft een inventaris terug. |
| `Get-RiseAppControlPolicyId` | De vaste beleids-ID's (zie hieronder). |

### Beleids-ID's

De ID's zijn vast en komen uit een naam (SHA-1, versie 5): `rise-appcontrol/allow-base`, `rise-appcontrol/deny-base` en `rise-appcontrol/pack/<pakketnaam>`. De VM-module heeft dezelfde functie. Een test vergelijkt ze. Zo kent de VM het bestand `{id}.cip` zonder opzoeken. De ID's staan nergens als tekst in de repository.

### De inventaris

Een inventaris is een gewoon object. `Get-RiseCiFileInventory` maakt het uit echte bestanden. Een test of de bouw kan het ook zelf opbouwen (`New-RiseCiInventory`).

| Veld | Inhoud |
| --- | --- |
| `Hashes` | `Name`, `Hash` (hex, 40 of 64 tekens) en `Source` (pad binnen de scanmap). |
| `Signers` | `Name`, `RootType`, `RootValue`, `Publisher`, `Issuer`, `Ekus` en `Files` (`FileName`, `MinimumFileVersion`, `ProductName`, `Source`). Zonder `Files` is het een regel op de hele uitgever. |
| `Sources` | Alle bestanden die een regel hebben. De controle op startbestanden en kindprocessen gebruikt dit. |

De scan gebruikt een lege catroot. Dat scheelt minuten per aanroep. Een bestand dat alleen met een catalogus is ondertekend, krijgt daardoor hash-regels. Dat is strenger, niet losser. In de inventaris staat nooit een pad van de machine waarop gebouwd is.

## De verbodslijst

`block-list.json` bevat 57 vermeldingen. 46 komen van de pagina *applications-that-can-bypass-appcontrol* van Microsoft Learn (`source: microsoft`; gelezen op 2026-12-21, bijgewerkt door Microsoft op 2026-05-13). 11 zijn eigen toevoegingen van RISE (`source: rise`; zie "Eigen toevoegingen: OneDrive"). Elk is een Deny-regel op de originele bestandsnaam voor alle versies (`0.0.0.0` tot `65535.65535.65535.65535`), alleen voor gebruikersmodus.

- Microsoft begrenst enkele regels op een oude versie (bijvoorbeeld BGInfo, de Intune-agent). Wij niet: elke versie is verboden. In het bestand staat een `note` bij die regels.
- `cmd.exe`, `powershell.exe` en `pwsh.exe` staan er bewust niet in. SYSTEM, Run Command en de extensies hebben ze nodig. Studenten worden daarvoor door AppLocker geweigerd. De bron weigert ze ook als iemand ze toevoegt.
- De bestandsnaam is de originele bestandsnaam uit de versie-informatie, niet de naam op schijf. De regels `.NET Host` en `.NET Core Host` zijn `dotnet.exe`.
- Elke vermelding heeft een bron. `Get-RiseAppControlBlockList` weigert een vermelding zonder `source` (`microsoft` of `rise`) en een eigen toevoeging (`rise`) zonder `note`; `Test-AppControlPolicy.ps1` noemt de elf namen, zodat een toevoeging niet ongemerkt binnenkomt. MSBuild, mshta, bash, wsl, de dotnet-host en InstallUtil staan al in de lijst van Microsoft.
- Wat bewust ontbreekt, staat in `notInList` in het bestand.

### Eigen toevoegingen: OneDrive

De eigenaar eist dat een student niets kan delen via OneDrive of SharePoint (besluit 8). De aanvalstest liet in run 52424835005 zien dat een student `OneDriveSetup.exe /uninstall` kon starten: AppLocker liet het toe met de standaardregel voor de map Windows (event 8002) en de toegestane lijst gaf geen 3077 [GEMETEN run 52424835005]. Het bestand komt met Windows mee (`System32` en `SysWOW64`) en is ondertekend door *Microsoft Windows* [GEMETEN werkplek, alleen lezen, 29-12-2026: de kopie van dit onderdeel in WinSxS heeft die handtekening; de kopie op de VM is niet gelezen]. Dat het daarom onder `DefaultWindows` valt, is [AFGELEID] uit het ontbreken van een 3077. Daarom staan het installatieprogramma, de client en wat OneDrive zelf als taak, service of opstartpunt gebruikt op de verbodsbasis. De namen komen uit een installatie van OneDrive 26.238.1206.0003 op een werkplek (originele bestandsnaam, bestandsbeschrijving, taken en services; alleen gelezen) en uit Microsoft Learn waar die ze noemt; `note` in `block-list.json` zegt per naam welke bron geldt.

| Groep | Bestanden | Bron |
|---|---|---|
| Installatie | `OneDriveSetup.exe` | [BRON] Learn *per-machine-installation* (`OneDriveSetup.exe`, `/allusers`, per gebruiker onder `%localappdata%`); [GEMETEN run 52424835005] |
| Client | `OneDrive.exe`, `OneDrive.App.exe` | [BRON] Learn *sync-client-update-process* en *per-machine-installation* (`OneDrive.exe`); `OneDrive.App.exe` [GEMETEN werkplek]: de rol is niet gedocumenteerd gevonden |
| Opstart, bijwerken en services | `OneDriveLauncher.exe` (taak *OneDrive Startup Task*), `OneDriveStandaloneUpdater.exe` (taken *OneDrive Per-Machine Standalone Update Task* en *OneDrive Reporting Task*), `OneDriveUpdaterService.exe` (service *OneDrive Updater Service*), `FileSyncHelper.exe` (service *FileSyncHelper*) | [GEMETEN werkplek]; Learn *sync-client-update-process* zegt dat een taak van Windows de app bijwerkt, ook als hij niet draait |
| Synchroniseren en gezamenlijk bewerken | `OneDrive.Sync.Service.exe`, `FileSyncConfig.exe`, `FileCoAuth.exe` | [GEMETEN werkplek]: de bestandsbeschrijving noemt ze (Sync Service, Configuration Application, File Co-Authoring Executable) |
| De vorige client | `Groove.exe` | [BRON] Learn *per-machine-installation* ("previous OneDrive sync app"); het pakket `rise-office` sluit het uit met `ExcludeApp` |

**Waarom de verbodsbasis en niet een uitzondering in AppLocker (`applocker.json`).** (1) De verbodsbasis geldt voor elk account, ook SYSTEM en beheerders; AppLocker geldt voor studenten (de standaardregels laten beheerders alles starten). (2) App Control beoordeelt een start voordat AppLocker dat doet: wat de verbodsbasis weigert (3077) bereikt AppLocker niet [GEMETEN run 52303837102: bij 14 pogingen schreef AppLocker geen event omdat App Control eerder blokkeerde]. Een uitzondering in AppLocker zou dus nooit een event krijgen waar de aanvalstest naar kan kijken; nu noemt `onedrive-setup` de laag `deny-base` en is het event een 3077. (3) De regel gaat op de originele bestandsnaam in de versie-informatie, niet op de naam op schijf: een kopie onder een andere naam wordt ook geweigerd, en een installatieprogramma dat een student van elders haalt heet dezelfde `OneDriveSetup.exe` [AFGELEID uit hoe de regel werkt; niet gemeten voor deze namen]. (4) Een lijst met een bron per naam, en geen tweede plek om bij te houden. (5) Een VM die de probe gereed meldt, heeft de verbodsbasis gehandhaafd (`appControlDenyEnforced`): daar staat de regel aan.

**Heeft iets `OneDriveSetup.exe` nodig?** [AFGELEID, NIET gemeten] Alleen de lockdown (`image/build/vm/Lockdown.ps1`: `OneDriveSetup.exe /uninstall`). Die draait bij de bouw; de lijsten komen pas bij de eerste start op een VM in `CiPolicies\Active` (`apply-profile.ps1`) en zijn dan pas effectief (zie `image/build/README.md`, "Wanneer worden de lijsten effectief"). Een Run-waarde `OneDriveSetup` in het Default-profiel zou het bij elk nieuw profiel starten; de lockdown haalt die waarde weg en `profile-onedrive` leest of ze er nog is. Gaat een andere start toch een keer fout, dan staat er een 3077 met die bestandsnaam in het bewijs van Code Integrity.

**Niet getoetst.** De vermeldingen zijn niet gemeten op een VM met het image: of de kopie van `OneDriveSetup.exe` in `System32` van de VM de originele bestandsnaam `OneDriveSetup.exe` heeft (de kopie in WinSxS van de werkplek heeft hem [GEMETEN werkplek]); de eerste run met deze lijst toont dat (`onedrive-setup`: `blocked`, 3077). In een ronde waarin de verbodsbasis in auditmodus staat, start het programma nog (3076) en telt `onedrive-setup` als bewust toegestaan (`by=audit-3076`). Een school die OneDrive wel wil, kan dit niet met een pakket oplossen: de verbodsbasis geldt voor elk programma, ook dat van een pakket.

## Platformonderdelen

`platform-signers.json` noemt de onderdelen die de toegestane lijst moet toestaan, met per onderdeel de smalste regel die het dekt. Een onderdeel is **opgelost** met status `vastgesteld` (en een `signer` of `paths`) of status `gedekt`; een gehandhaafde toegestane lijst weigert zolang er een op `niet vastgesteld` staat (`-AllowUnresolvedPlatformSigners` is alleen voor tests). Een mens beslist wat vastgesteld is: de tool zet nooit zelf een status.

| Onderdeel | Regel | Waarom |
|---|---|---|
| `azure-guest-agent`: `C:\WindowsAzure\GuestAgent_<versie>\` en `SecAgent` | pad-regels (`FilePath`): `%OSDRIVE%\WindowsAzure\GuestAgent_*\*` en `%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe` | de bestanden zijn op de AVD-hosts van core ongetekend (31 + 1) en de agent maakt bij elke update een nieuwe map: een hash-regel veroudert en een ondertekenaarsregel bestaat niet voor ongetekende bestanden. Op de runner is de agent wel ondertekend; de pad-regel dekt beide |
| `azure-extension-handlers`: de Entra-extensie | pad-regel `%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe` | `AADLoginForWindowsHandler.exe` is ongetekend; de versiemap wisselt |
| `azure-extension-handlers`: Run Command | `FilePublisher`: uitgever `Microsoft Corporation`, CA `Microsoft Code Signing PCA 2024`, vier bestanden (`RunCommandHandler.exe`, `RunCommandHandler.Common.dll`, `Utils.dll`, `ExtensionEventLogger.dll`), minimumversie 2.8.6.542 | ondertekend; op bestandsnaam en niet op pad. **Niet op de hele CA**: die tekent ook PowerShell 7, PsExec en ProcDump |
| `azure-extension-handlers-libraries`: de bibliotheken van die handler | `FilePublisher`: CA `Azure RSA Public Services Code Signing PCA`, uitgever `Azure Public Services RSA 3P Code Sign`, `Microsoft.Azure.Storage.Blob.dll`, `Microsoft.Azure.Storage.Common.dll` (11.0.1.0) en `Newtonsoft.Json.dll` (13.0.2.27524) | tweede CA |
| `azure-run-command-v1`: de oorspronkelijke Run Command-extensie (`Microsoft.CPlat.Core.RunCommandWindows`) | pad-regels (`FilePath`) per bestandsnaam: `%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\RunCommandExtension.exe`, `...\*\ExtensionEventLogger.dll` en `...\*\Newtonsoft.Json.dll` | de drie bestanden gaven in de auditronde op 2026.12.8 (run 51945388371, nog met de oude lijst) elk een gebeurtenis 3076 en zijn ongetekend (`UserWriteable` false). Alleen de test-VM van de pijplijn gebruikt deze extensie (`az vm run-command invoke`); de engine en de bouw-VM gebruiken de managed Run Command (de twee regels hierboven). [AFGELEID], zie *De oorspronkelijke Run Command-extensie* hieronder |
| `windows-installer-custom-actions`: de aangepaste acties van de MSI's van de AVD-agent en van zijn monitoringagent (Windows Installer pakt ze onder `C:\Windows\Installer` uit) | pad-regels (`FilePath`): `%OSDRIVE%\Windows\Installer\MSI*.tmp` en `%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*` | 6 x 3076 en 6 x 3089 in de auditronde van core (run 52403369086, 2026.12.9), allemaal voor deze bestanden, `UserWriteable` false: twee uitgevers met een verlopen certificaat (`wixca.dll`, `Microsoft.Deployment.WindowsInstaller.dll`) en een ongetekende DLL van de monitoringagent in twee vormen. In de gehandhaafde ronde blokkeerde de lijst ze (3077, daarna 1723 en 1603). Zie *De aangepaste acties van Windows Installer* hieronder |
| `avd-agent`, `avd-boot-loader`, `avd-sxs-network-stack`, `avd-geneva-agent` | geen regel: status `gedekt` | de bestanden onder `C:\Program Files\Microsoft RDInfra` zijn volgens core door Windows ondertekend (PCA 2023, 2011 en 2026) en er was in de auditronde geen gebeurtenis 3076 voor; DefaultWindows staat ze dus toe [AFGELEID] |

De generator (`New-RiseAppControlAllowPolicy`) maakt daarvan `FilePublisher`-regels (uitgever, bestandsnaam, minimumversie, zonder productnaam: een andere productnaam in een nieuwe versie breekt de regel dan niet) en `Allow`-regels met `FilePath`, beide voor gebruikersmodus (scenario 12; `FilePath` geldt niet voor stuurprogramma's). Wat hij weigert: een ondertekenaar zonder bestanden (dat is de hele uitgever), een `gedekt` onderdeel met een `signer` of `paths`, en een patroon buiten `%OSDRIVE%\WindowsAzure\`, `%OSDRIVE%\Packages\Plugins\` en `%OSDRIVE%\Windows\Installer\`, met een eerste deel van minder dan vijf vaste tekens (dus ook `%OSDRIVE%\Windows\Installer\*`), een omweg (`..`) of meer dan drie jokertekens (`Get-RiseAppControlPlatformPaths`, `Test-RiseAppControlPlatformPath`). De optie `Disabled:Runtime FilePath Rule Protection` (18) staat nooit in de toegestane lijst, en de tests bewaken dat.

**Waarom pad-regels hier veilig zijn, en wanneer niet.** [BRON, Learn: *Select the types of rules to create*, "More information about filepath rules"] Een pad-regel is alleen zo veilig als de rechten op het pad: App Control controleert bij het draaien dat alleen beheerders er kunnen schrijven (een vaste lijst van 13 SID's; elke andere SID met schrijfrechten, ook een eigen beheerdersgroep, maakt het pad `user-writeable` en de regel werkt dan niet). `Build-Policy.ps1` stap 4b controleert dat voor elk pad (`Test-RisePlatformPaths`, zie `image/build/vm/README.md`, 'De platformpaden'): een gehandhaafde bouw faalt als een niet-beheerder kan schrijven, in een auditversie is het een waarschuwing. Een schrijfrecht voor TrustedInstaller (niet in de lijst van 13) op een map boven het vaste deel van het patroon, zoals `C:\Windows` voor de regels onder `C:\Windows\Installer`, is de waarschuwing `trusted-installer:<pad>` en geen fout; overal anders blijft het een fout (zie *De aangepaste acties van Windows Installer*). `runcommand\Run-PlatformAclMeasurement.ps1` meet het op een test-VM. Jokertekens midden in een pad werken alleen op Windows 11 en Windows Server 2025 (`*` is nul of meer tekens, ook een backslash).

**De aangepaste acties van Windows Installer (de AVD-agent).** [GEMETEN, auditronde van core op 2026.12.9, run 52403369086: een host, 15 minuten soak, alle gebeurtenissen 3076, 3077 en 3089 geëxporteerd; het ruwe bewijs staat niet in de repository] Twaalf gebeurtenissen (6 x 3076 en 6 x 3089), allemaal voor bestanden die Windows Installer tijdens de installatie van de AVD-agent en zijn monitoringagent uitpakt onder `C:\Windows\Installer`, met `UserWriteable` false: `wixca.dll` (ondertekenaar *Microsoft 3rd Party Application Component*, CA *Microsoft Code Signing PCA 2011*, versie 3.14.11027.0) en `Microsoft.Deployment.WindowsInstaller.dll` (3.14.1.11027) van dezelfde ondertekenaar, `wixca.dll` van *WiX Toolset (.NET Foundation)* (CA *.NET Foundation Projects Code Signing CA2*, 3.14.8722.0, twee bestanden) en `RDMonitoringAgentInstallActions.dll`, ongetekend, in twee vormen: de wikkel `MSI<hex>.tmp` en het uitgepakte bestand in `MSI<hex>.tmp-0\`. De programma's en services van de agent en de boot loader gaven geen gebeurtenis: ze zijn al toegestaan. In de gehandhaafde ronde van core gaf `msiexec` (SysWOW64) voor dezelfde bestanden Code Integrity 3077, daarna Windows Installer 1723 en MSI 1603 op alle drie de hosts; [AFGELEID] de MSI's zelf (op hash) waren dus niet het probleem, de installatie viel om op de bestanden die ze uitpakken.

*Besluit.* Twee smalle pad-regels, `%OSDRIVE%\Windows\Installer\MSI*.tmp` (de bestanden die Windows Installer uitpakt) en `%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*` (de mappen ernaast, met alles eronder), en niet `%OSDRIVE%\Windows\Installer\*`. Redenen: (1) het ongetekende bestand verandert met elke versie van de MSI, die uit de cloud komt: een hash veroudert en een uitgeverregel bestaat niet voor een ongetekend bestand; een beheerde installeerder (optie 13) is een heuristiek, breder, en volgt de procesboom van de Windows Installer-service en de host van de aangepaste acties niet betrouwbaar [AFGELEID]. (2) `Windows\Installer\*` dekt ook wat Windows Installer verder bewaart (gecachte `.msi` en `.msp`, de `{GUID}`-mappen met pictogrammen, `$PatchCache$`): daar is voor de installatie van de agent niets van nodig. (3) De generator weigert een jokerteken als eerste deel (`first-segment-too-general`, ook voor `%OSDRIVE%\WindowsAzure\*`); met `\*` zou die grens voor deze map vervallen. (4) De controle van de build zou de hele cache lezen: zie hieronder, controle (c). Tegen een student zijn de smalle regels niet zwakker: ook de brede regel vertrouwt alleen wat beheerders kunnen schrijven.

*Verlopen ondertekenaars.* [BRON, Learn: *Understand App Control for Business policy rules and file rules*, tabel 1, optie 20] Optie 20 (`Enabled:Revoked Expired As Unsigned`, staat in onze lijst) behandelt ingetrokken certificaten, en verlopen certificaten met de EKU Lifetime Signing (1.3.6.1.4.1.311.10.3.13, `szOID_KP_LIFETIME_SIGNING`, [BRON, oidref.com]), als ongetekend. [BRON, Learn: *Understanding App Control event tags*] `VerificationError` 5 is 'verlopen handtekening' en 21 is 'voldoet niet aan het beleid'. [GEMETEN] Beide bladcertificaten waren verlopen (geldig tot 2026-07-07 en 2025-04-05), geen van beide noemt die EKU en de gebeurtenissen 3089 zeggen 21 en niet 5. [AFGELEID] Een verlopen certificaat zonder die EKU telt dus als een gewone handtekening: een `FilePublisher`-regel zou waarschijnlijk werken (niet gemeten), maar het ongetekende bestand dekt hij niet.

*Controle (a): de rechten van `C:\Windows\Installer` tegen stap 4b.* [GEMETEN op een werkplek met Windows 11, build 26300, 29 december 2026, `icacls`, `Get-Acl` en `Test-RisePlatformPaths`, alleen lezen; NIET gemeten op het image] `C:\Windows\Installer` heeft eigenaar Administrators, een beschermde lijst (geen overerving van `C:\Windows`), volledige rechten voor SYSTEM en Administrators en alleen lezen en uitvoeren voor Everyone; er staat geen CREATOR OWNER en geen TrustedInstaller in. Dat is geen fout. CREATOR OWNER (S-1-3-0) is ook elders geen probleem: het staat in de lijst van App Control. Wat wel een fout gaf: de map erboven, `C:\Windows`, geeft TrustedInstaller volledige rechten (en dezelfde rechten alleen voor wat eronder komt), en TrustedInstaller staat niet in de lijst. De controle van de build gaf daardoor twee fouten (`writable:` en `inherit-writable:`) voor elk patroon onder `C:\Windows`, en een gehandhaafde bouw zou op stap 4b falen. Nu is een schrijfrecht voor TrustedInstaller op een map boven het vaste deel van het patroon (`Get-RiseWdacPathAnchor`: `C:\Windows`) de waarschuwing `trusted-installer:C:\Windows`; op `C:\Windows\Installer` zelf, op `MSI<hex>.tmp-N` en op een bestand dat de regel dekt blijft het een fout, en elke andere niet-beheerder ook op `C:\Windows`. Reden: [GEMETEN, run 52403369086] de gebeurtenissen zeggen `UserWriteable` false voor bestanden onder `C:\Windows\Installer`, terwijl `C:\Windows` (zoals op de werkplek) TrustedInstaller volledige rechten geeft; de controle van App Control telt `C:\Windows` dus niet mee of rekent TrustedInstaller niet als gebruiker (welke van de twee is niet vastgesteld). Wijkt het image af (een andere SID of een recht voor Users), dan faalt de gehandhaafde bouw met de SID en het pad.

*Controle (b): recursie.* `*` is ook een backslash (Learn, 'Using wildcards in App Control filepath rules'), dus `MSI*.tmp-*\*` dekt elk bestand onder `MSI<hex>.tmp-N`, op elke diepte en met elk volgnummer: dezelfde vorm als `GuestAgent_*\*`, dat in de runs R en S 126 bestanden dekte [GEMETEN door core]. `Test-RiseVmPlatformAcl.vm.ps1` toetst het voor de controle van de build (een schrijfrecht diep in `MSIDA0D.tmp-1\a\b\c.dll` is een fout). NIET gemeten: of de kern van Windows `MSI*.tmp` met een jokerteken in een bestandsnaam net zo toepast; de volgende auditronde met deze lijst laat het zien (geen 3076 meer voor deze bestanden).

*Controle (c): de grootte van de Installer-map.* [GEMETEN op dezelfde werkplek] `C:\Windows\Installer` heeft er 894 mappen en 2721 bestanden (103 mappen onder `$PatchCache$`, 578 oude `MSI<hex>.tmp-N`-mappen van eerdere installaties). Een regel voor de hele map brak bij het maximum van 800 mappen af (`clipped:`, onvolledig, 19 s): een gehandhaafde bouw faalt dan (`platform-paths-incomplete`). De smalle regels gaan alleen de mappen `MSI*` in en lezen de `{GUID}`-mappen en `$PatchCache$` nooit: volledig, 5 tot 7 s (met de 578 oude mappen). Er is geen maximum voor het aantal bestanden: alleen een bestand dat de regel dekt, krijgt een ACL-lezing. Hoeveel er op het image staan, is NIET gemeten (het aantal mappen `MSI*` telt mee voor de 800); `Test-RiseVmPlatformAcl.vm.ps1` toetst een map met 1200 `{GUID}`-mappen.

*Restrisico.* Alles wat een beheerder of SYSTEM met Windows Installer onder `C:\Windows\Installer\MSI*.tmp` uitpakt, mag draaien, ook als het niet van Microsoft komt. Een student kan er niet schrijven (stap 4b; `UserWriteable` false) en AppLocker weigert `msiexec.exe` voor hem (`image/policy/applocker/applocker.json`, `toolRules`). Of een MSI zonder regel onder een gehandhaafde lijst echt niet installeert, is niet gemeten (zie *Windows Installer-bestanden*).

**De oorspronkelijke Run Command-extensie (V1).** [GEMETEN, auditronde op 2026.12.8, run 51945388371, nog met de oude lijst] 34 gebeurtenissen 3076, allemaal voor ongetekende bestanden: 29 in `GuestAgent_*`, 1 in `SecAgent`, `AADLoginForWindowsHandler.exe` en drie bestanden onder `Packages\Plugins` die lijst v2 niet dekte: `RunCommandExtension.exe`, `ExtensionEventLogger.dll` en `Newtonsoft.Json.dll` (`UserWriteable` false). [AFGELEID] Dat zijn de bestanden van de oorspronkelijke Run Command-extensie, de actie `az vm run-command invoke` die de test-VM van de pijplijn gebruikt: de bestandsnamen komen overeen met openbare beschrijvingen (*Azure Run Command Extension Use* in `github.com/AtomicGaryBusey/AzureForensics` en de Techcommunity-pagina *How to Run scripts on Azure Virtual Machines with the Run Command*: `RunCommandExtension.exe` voert het script uit), en voor de zeven bestanden van de managed handler en voor de Entra-extensie bleef geen 3076 over. Het pad is niet gemeten: de samenvatting van de pijplijn toont alleen de eerste twee delen (`Packages\Plugins`). [BRON, dezelfde twee pagina's] De extensie staat onder `C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\<versie>\`, met daaronder `Downloads` (de scripts, een map per uitvoering), `Status` en `RuntimeSettings`; of de programma's direct in de versiemap staan of in een submap als `bin`, is niet gemeten. Daarom staat er een jokerteken voor alles tussen de extensiemap en de bestandsnaam [BRON, Learn: *Select the types of rules to create*, 'Using wildcards in App Control filepath rules': het voorbeeld `C:\*\CCMCACHE\*\7z????-x64.exe` dekt volgens Learn zowel `C:\WINDOWS\CCMCACHE\12345\7zabcd-x64.exe` als een pad met meer mappen voor en na `CCMCACHE`, dus een `*` is ook een backslash], en een regel per bestandsnaam en niet voor de hele map: een script dat de extensie in `Downloads` zet, valt er niet onder. De drie patronen passen binnen de grenzen van de generator (een eerste deel `Microsoft.CPlat.Core.RunCommandWindows` van meer dan vijf vaste tekens, een jokerteken per patroon; samen met de drie bestaande zijn het 6 van de hoogstens 10 pad-regels). De status in `platform-signers.json` begint met `vastgesteld` (anders maakt de generator geen regel) en zegt dat de herkomst AFGELEID is; dat blijft zo tot een auditronde met deze lijst geen 3076 meer geeft voor deze drie bestanden. Blijft die staan, dan is het pad of de herkomst anders dan hier afgeleid.

**De rechten van die map.** Alleen de test-VM van de pijplijn gebruikt de oorspronkelijke extensie; de engine en de bouw-VM gebruiken de managed Run Command (de handler hierboven). De map staat dus [AFGELEID uit de keuze van de bouwmethode; niet gemeten] niet in het image, en stap 4b van `Build-Policy.ps1` kan haar rechten niet controleren: het geeft alleen de waarschuwing `no-file:` (de mappen `C:\Packages` en `C:\Packages\Plugins` worden wel gecontroleerd; `Test-RiseVmPlatformAcl.vm.ps1` toetst dat). Staat de map er toch, dan controleert stap 4b haar. De controle is de ACL-meting op de test-VM: `runcommand\Run-PlatformAclMeasurement.ps1` leest de patronen uit `platform-signers.json` van de commit en meet deze drie dus vanzelf. Elke uitvoering van Run Command maakt een map `Downloads\<n>` en de controle gaat elke map onder de versiemap in (het jokerteken kan daar een bestand dekken): bij meer dan 800 mappen geeft de meting `volledig=nee` [AFGELEID uit het maximum van `Test-RisePlatformPaths`; niet gemeten].

**De auditronde met deze lijst.** Het image blijft een auditversie tot een ronde laat zien dat de lijst werkt. Een ronde met de nieuwe lijst moet geen gebeurtenis 3076 meer geven voor de platformonderdelen hierboven (en voor normaal gebruik), en het veld `UserWriteable` van de overgebleven gebeurtenissen moet `false` zijn voor de pad-regels. Pas daarna een gehandhaafde ronde, en pas nadat de herstelknop bewezen is.

**NIET gemeten (toegestane lijst v2).**
1. Alles op een gehandhaafde lijst: dat de agent, Run Command, de Entra-extensie en de AVD-agent met deze regels blijven draaien. Er is alleen een gehandhaafde ronde geweest (zonder platformonderdelen: de VM-agent kwam niet terug).
2. De agent na zijn eigen update: een nieuwe map `GuestAgent_<versie>` die de agent zelf aanmaakt, en wat die erft (de pad-regel dekt hem, mits de rechten kloppen: `Run-PlatformAclMeasurement.ps1` vergelijkt de rechten van bestaande agentmappen; met een map is dat niet gemeten).
3. Een nieuwe versie van de Run Command-handler met extra bestanden: die staan niet in de regels en worden geblokkeerd, en Run Command valt dan uit (waarmee de pipeline de VM bestuurt). Een auditronde na elke handler-update meet het. Custom Script Extension en andere handlers zijn niet gemeten.
4. De Geneva-bewakingsagent van AVD (`GenevaTask`): in de auditronde van core niet apart gezien; de volgende ronde met de taak actief meet het.
5. De dekking van DefaultWindows voor de rest van wat een Azure-VM nodig heeft: de platformmap van Windows Defender (`C:\ProgramData\Microsoft\Windows Defender\Platform`) en de onderdelen van Windows Update gaven geen gebeurtenis 3076 in de beschikbare auditgegevens (core: 49 gebeurtenissen 3076 op zes AVD-hosts; de pipeline: 34 op test-VM's, alleen de agent, SecAgent en `Packages\Plugins`), dus [AFGELEID] gedekt door DefaultWindows. Guest Configuration, de Azure Monitor Agent en de updater van Edge komen in die gegevens niet voor (niet aanwezig of niet actief): NIET gemeten. Niets hiervan is op een gehandhaafde lijst gemeten.
6. Of App Control zijn controle op schrijfbaarheid ook op de mappen boven het bestand en op de wortel van de schijf toepast: [OPEN], Learn zegt het niet. De controle van de build neemt het strengste (alles erboven behalve de wortel), met één uitzondering: een schrijfrecht voor TrustedInstaller boven het vaste deel van een patroon is een waarschuwing (zie *De aangepaste acties van Windows Installer*: de gebeurtenissen van run 52403369086 wijzen erop dat `C:\Windows` niet meetelt).
7. Edge op Windows 11 (zie *Edge onder de toegestane lijst*) en wat de lijst met Windows Installer-bestanden doet (zie *Windows Installer-bestanden*).
8. De oorspronkelijke Run Command-extensie (V1): of de drie bestanden uit `C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\<versie>\` komen en hoe die map is ingedeeld (`bin` of niet); de rechten van haar mappen, ook van `Downloads\<n>`, en of de meting bij veel uitvoeringen onvolledig wordt; of de pijplijn de test-VM onder een gehandhaafde lijst nog met haar kan sturen, ook met de scripts die ze uitvoert (`Downloads\<n>`; wat core voor de managed handler mat, staat in `image/payload/README.md`, 'Een Run Command-script van de school'); en een nieuwe versie van de extensie met extra bestanden (die wordt geblokkeerd tot een auditronde ze meet).
9. De AVD-agent onder een gehandhaafde lijst met de pad-regels voor Windows Installer: een gehandhaafde ronde met deze regels (er is er een geweest zonder: 3077, 1723, 1603); een nieuwere agent die zichzelf bijwerkt en andere bestanden, bestandsnamen of ondertekenaars meebrengt (zijn MSI staat niet op hash en de aangepaste acties kunnen anders zijn); een echte sessieverbinding; de installatie van de SxS-stack bij de eerste verbinding; en de rechten van `C:\Windows` en `C:\Windows\Installer` op het image zelf (alleen op een werkplek gemeten).

**Wat er verder op een examen-VM van een school kan verschijnen en NIET in lijst v2 staat.** Een school, of een Azure Policy van haar tenant, kan extensies op de VM zetten die niet in `platform-signers.json` staan: de extensie van Azure Policy Guest Configuration (`AzurePolicyforWindows`), de Azure Monitor Agent en de sensor van Microsoft Defender for Endpoint. Ze komen niet voor in onze auditgegevens (core: zes AVD-hosts; de pijplijn: test-VM's); [AFGELEID] ze worden na de uitrol geplaatst en staan niet in het image. Onder een gehandhaafde lijst blokkeert App Control hun bestanden, tenzij DefaultWindows ze al toestaat (niet gemeten). [AFGELEID] De VM zelf blijft bruikbaar, want de agent, Run Command, de Entra-extensie en AVD staan in de lijst of zijn door DefaultWindows gedekt, maar de extensie of de agent start niet. NIET GEMETEN: welke bestanden ze hebben, in welke mappen en met welke ondertekenaar; wat een geblokkeerde extensie in Azure doet (haar status, de naleving die Azure Policy rapporteert, de bewaking door Defender) en of een uitrol faalt die op haar wacht. Een school die zo'n onderdeel nodig heeft, voegt een eigen aanvulling toe. Wat daarvoor nu kan: de procedure *Platformonderdelen vaststellen (proef 2)* in het eigen image (een auditronde met het onderdeel, dan een regel in `platform-signers.json`: een ondertekenaar met bestandsnamen, anders een pad). Een aanvulling in de vorm van een pakket (`New-RisePackSupplemental`) past nu niet voor een extensie: de toets weigert een pad-regel buiten `Program Files` (`pad-schrijfbaar`) en de bestanden van een extensie veranderen met elke versie. Een mechanisme voor zo'n aanvulling zonder het image opnieuw te bouwen is niet gebouwd [OPEN: een besluit voor de eigenaar].

## Platformonderdelen vaststellen (proef 2)

De ondertekenaars van de platformonderdelen staan niet in de documentatie. Ze worden gemeten op een test-VM. Een mens beslist wat vastgesteld is. De tool zet nooit zelf een status en wijzigt `platform-signers.json` niet.

1. **Auditbouw.** De test-VM start met de toegestane lijst in auditmodus (`-Audit`), zonder de ondertekenaars van de platformonderdelen. Elk bestand dat het beleid zou weigeren, geeft een gebeurtenis 3076 in het logboek `Microsoft-Windows-CodeIntegrity/Operational`. Bij een gehandhaafd beleid is dat een gebeurtenis 3077. Bij elke 3076 en 3077 hoort per handtekening een gebeurtenis 3089, met dezelfde `Correlation ActivityID`.
2. **Het logboek groter maken, vóór de auditbouw.** Het logboek is standaard 1 MB en overschrijft de oudste gebeurtenissen (zie *Gemeten*). Sinds 25 december 2026 zet `Build-Policy.ps1 -Apply` het bij de bouw van het image op 64 MB (en leest het terug; zie `image/build/vm/README.md`, 'Het logboek van Code Integrity'); of dat sysprep overleeft is niet gemeten. Op een VM waar het nog 1 MB is, zet je het groter: `wevtutil sl Microsoft-Windows-CodeIntegrity/Operational /ms:67108864`.
3. **De onderdelen laten draaien.** Alleen wat tijdens de auditbouw laadt, geeft gebeurtenissen: de agent, een update van de agent, de installatie van een extensie, de registratie bij AVD. Een onderdeel dat niet draait, staat niet in het resultaat.
4. **De gebeurtenissen ophalen** op de test-VM, als XML in een bestand (Windows PowerShell 5.1 of PowerShell 7):

```powershell
$filter = @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3076, 3077, 3089 }
$events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue)
$text = '<Events>' + (($events | ForEach-Object { $_.ToXml() }) -join "`n") + '</Events>'
[System.IO.File]::WriteAllText('events.xml', $text, (New-Object System.Text.UTF8Encoding($false)))
```

5. **De tool draaien**, op een willekeurige machine met PowerShell 7 (geen Azure nodig). `-Path` is een XML-bestand of een map met XML-bestanden, ook in submappen:

```powershell
pwsh -NoProfile -File image\tools\Get-AppControlAuditSigners.ps1 -Path events.xml `
    -ExistingSigners image\policy\appcontrol\platform-signers.json > signers.json
```

6. **Het resultaat lezen en beslissen** (zie hieronder).
7. **Opnieuw een auditbouw.** De gebeurtenissen van het onderdeel horen dan weg te zijn. Anders is de regel niet goed.

### Het resultaat lezen

1. Kijk eerst naar `events` en `notes`. Staat er een 3077? Dan was de bouw niet in auditmodus. Is `unlinked3089` groter dan 0? Dan ontbreken gebeurtenissen, bijvoorbeeld omdat het logboek te klein was.
2. Loop door `candidates`, `platform` eerst. Kijk per kandidaat naar `observed.files` (welk bestand, welk pad, hoe vaak), `signer.publisher` en `signer.name`.
3. Neem een kandidaat alleen over als u de bestanden herkent als platformonderdeel. `gemengd` en `onbekend` kunnen ook een gewone applicatie zijn.
4. Controleer `certRoot` als de keten van het certificaat langer is dan drie certificaten (blad, CA, root). `IssuerTBSHash` is de TBS-hash van het certificaat dat het bladcertificaat heeft uitgegeven. Het CertRoot dat ConfigCI maakt, is het hoogste certificaat onder de root. Bij drie certificaten zijn ze gelijk; bij vier niet (gemeten, zie *Gemeten*). Draai met een bestand van het onderdeel `Get-RiseCiFileInventory -Files <bestand> -Level FilePublisher` (uit `RiseAppControlPolicy.psm1`). `Signers[].RootValue` is de waarde die ConfigCI zelf in een regel zet. Verschilt die van `certRoot.value`, neem dan `RootValue`.
5. Kopieer het object `signer` van de kandidaat in het veld `signer` van de regel in `platform-signers.json`. Zet `status` op `vastgesteld: ` en de bron (testrun en datum). De generator leest `name`, `certRoot`, `publisher` en `files`. `issuer` en `ekus` zijn alleen informatie.
6. Kies het niveau. De lijst `signer.files` geeft regels op uitgever, bestandsnaam en minimale versie (FilePublisher). Een lege lijst geeft een regel op de hele uitgever. Dat laatste staat alles toe wat deze uitgever met deze CA tekent. Neem bij een uitgever als *Microsoft Corporation* de bestanden op.
7. Staat een bestand in `unsigned`? Dan geeft het geen ondertekenaar. De reden staat erbij. Een mens beslist: een hash-regel of het bestand hoort niet in het image.

### De uitvoer

JSON op de uitvoer, zuiver ASCII (tekens als het registered-teken worden `\uXXXX`, zodat een omleiding niets verandert). De uitvoer bevat geen paden van de machine waarop de tool draait, geen computernaam en geen SID. Dezelfde invoer geeft dezelfde uitvoer, ook bij een andere volgorde of een andere map. Het pad van een bestand op de VM blijft staan; het volume met de mappen van Windows wordt `C:`.

| Veld | Inhoud |
| --- | --- |
| `events` | Tellers: `read`, `duplicates`, `skipped`, `audit3076`, `block3077`, `signature3089`, `unlinked3089` en de gevonden versies per gebeurtenis. |
| `policies` | De namen van de beleidsbestanden die de gebeurtenissen gaven. |
| `candidates` | De ondertekenaars (zie hieronder), eerst `platform`, dan `gemengd`, `RISE` en `onbekend`. |
| `unsigned` | Bestanden zonder bruikbare ondertekenaar, met `reason`, hashes en pad. |
| `notes` | Opmerkingen, bijvoorbeeld over een 3077 (gehandhaafd) of ontbrekende EKU's. |

Een kandidaat heeft deze velden:

| Veld | Inhoud |
| --- | --- |
| `signer` | Klaar om te kopiëren naar `platform-signers.json`: `name` (de CA onder het bladcertificaat), `publisher` (de CN van het bladcertificaat), `certRoot` (`type` `TBS` en de TBS-hash van die CA), `issuer`, `ekus` (OID en waarde voor een beleidsbestand) en `files` (`fileName` uit de originele bestandsnaam, `minimumFileVersion`, `productName`). Heeft de ondertekenaar platformbestanden, dan staan in `files` alleen die. |
| `classification` | `platform`, `gemengd` (platformbestanden en andere), `RISE` of `onbekend`. Een aanwijzing op grond van het pad, geen besluit. |
| `component` | `azure-guest-agent`, `azure-extension-handlers` of `avd`, als alle platformbestanden daarbij horen. Anders `null`. |
| `coverage`, `knownBy` | `none`, `partial` of `full`: hoeveel bestanden al in `platform-signers.json` staan met status `vastgesteld`, en onder welke regel. |
| `observed` | Wat de gebeurtenissen lieten zien: `events`, `policies`, `validFrom`, `validTo`, `verificationErrors`, `signatureProblems`, `signatureTypes`, `knownRoot` en `files` (pad, aantal, `enforced`, klasse, versie, product, `known`). |

De klasse volgt uit het pad zonder volume: `platform` is `\WindowsAzure\` (component `azure-guest-agent` bij `GuestAgent_`), `\Packages\Plugins\` (`azure-extension-handlers`), `\Program Files\Microsoft RDInfra\` of `\DeployAgent\` (`avd`). `RISE` is `\RISE\` of `\Program Files\RISE\`. De rest is `onbekend`. De paden van de AVD-agent op een VM zijn niet gezien (Open punt 1).

Een bestand staat in `unsigned` met een van deze redenen:

| `reason` | Betekenis | Wat nu |
| --- | --- | --- |
| `unsigned` | Er is een gebeurtenis 3089, zonder certificaat (`SignatureType` 0, uitgever `Unknown`, lege TBS-hashes). Een gebeurtenis met `TotalSignatureCount` 0 telt ook. | Een hash-regel, of het bestand hoort niet in het image. |
| `self-signed` | Wel de TBS-hash van het eigen certificaat (`PublisherTBSHash`), geen TBS-hash van een CA (`IssuerTBSHash` leeg). `signature` heeft de uitgever. | Geen ondertekenaarsregel mogelijk. Hash-regel of buiten het image. |
| `no-signature-event` | Er is geen 3089 voor dit bestand gevonden. | Haal de gebeurtenissen opnieuw op; het logboek was mogelijk te klein. |

### Let op

- `VerificationError` 21 (Learn: *Failed to pass App Control policy*) staat bij elk bestand dat het beleid weigert, ook als de handtekening goed is. Gemeten. Een andere waarde dan 0, 21 of 26 staat in `signatureProblems`: dat is een echt probleem met de handtekening, bijvoorbeeld 4 (ingetrokken), 5 (verlopen) of 7 (ongeldig rootcertificaat).
- `validFrom` en `validTo` zeggen weinig bij certificaten met een korte looptijd (Trusted Signing: drie dagen, gemeten). App Control weigert een verlopen certificaat alleen bij de EKU Lifetime Signing (Learn, gebeurtenis 3033).
- Een onderdeel dat niet draait tijdens de auditbouw, staat niet in het resultaat. Een nieuwe versie van de agent kan een andere bestandsnaam of een andere ondertekenaar hebben. Controleer dat bij elke nieuwe versie van het platform.
- `-ExistingSigners` meldt alleen wat al in `platform-signers.json` staat met status `vastgesteld`. Een regel met status `niet vastgesteld` telt niet, ook niet als er een `signer` in staat.

## Aanvulling per pakket

- Elke aanvulling hoort bij de toegestane lijst (`BasePolicyID`) en heeft een vast beleids-ID.
- De regels volgen de bestanden van het pakket: FilePublisher (uitgever, productnaam en bestandsnaam) waar het bestand is ondertekend, anders hash. Nooit een regel op de hele uitgever.
- Elke DLL van de applicatie krijgt een regel, want App Control beoordeelt elke geladen DLL. Scan dus de hele installatiemap.
- De startbestanden en de kindprocessen uit `pack.json` moeten een regel hebben. Zo niet, dan weigert de generator. De scan (`New-CIPolicy`) voegt gelijke bestanden samen en bewaart van de regel maar een pad: staat het startbestand twee keer in de map (Office laat bijvoorbeeld een klaargezette update in `Updates\Download` staan), dan kan het bewaarde pad dat van de kopie zijn. Met `-ScanRoot` (de map die de scan las; `Build-Policy.ps1` geeft `installDir` mee) telt daarom ook een identiek bestand elders in die map als gedekt: dezelfde bestandsnaam en dezelfde SHA-256, want de regel is op uitgever, bestandsnaam en versie of op hash en niet op pad. Een ander bestand met dezelfde naam dekt niet, en zonder `-ScanRoot` of zonder het bestand op schijf telt alleen het pad zelf.
- COM alleen voor de objecten in `comObjects` van het pakket, en dan alleen als ze in de vaste lijst staan. Die lijst is `-AllowedComObjects`; zonder die parameter geldt de lijst van de module (`$script:AllowedComObjects` in `RiseAppControlPolicy.psm1`), en die is leeg. Een pakket met `comObjects` wordt dus geweigerd tot iemand een object aan de lijst toevoegt, met een bron. Een COM-instelling moet een van de providers van Learn hebben: `AllHostIds`, `IE`, `MSI`, `PowerShell`, `VBA` of `WSH`, precies zo geschreven.
- **Begeleidende mappen buiten `installDir`** (`pack-companions.json`, `Get-RiseAppControlPackCompanions`). Sommige programma's laden bestanden die buiten hun eigen map staan, en App Control beoordeelt elke geladen DLL. Microsoft 365 Apps (Click-to-Run) heeft zijn client onder `C:\Program Files\Common Files\Microsoft Shared\ClickToRun` [AFGELEID uit het pad van `OfficeClickToRun.exe`; NIET GEMETEN]. Staat een pakket in `pack-companions.json`, dan scant `New-RisePackSupplemental` ook die mappen (`New-CIPolicy` via `Get-RiseCiFileInventory`, dezelfde regels als voor `installDir`: uitgever, bestandsnaam en minimumversie, anders hash, nooit de hele uitgever) en voegt de regels bij dezelfde aanvulling. De lijst is klein en streng: hoogstens vijf mappen per pakket, alleen onder `C:\Program Files` of `C:\Program Files (x86)`, een echte map zonder jokerteken en zonder `..`, minstens twee niveaus diep (dus niet `Common Files` zelf). Een map die er niet is, wordt overgeslagen (`Companions` in het resultaat zegt `Present = false`). De bronnen van die bestanden krijgen het voorvoegsel `companion<n>\`, zodat zo'n bestand nooit een startbestand of kindproces van het pakket kan dekken. Een regel op uitgever en bestandsnaam staat dat bestand overal toe; de mappen moeten dus onder Program Files staan, waar een student niet kan schrijven. De ACL van zo'n map controleert niets in de bouw: dat is NIET GEMETEN. Ontbreekt `pack-companions.json` naast de module (de overlay van de pijplijn stuurt alleen de module en twee lijsten mee), dan zijn er geen begeleidende mappen.
- Een aanvulling kan alleen toestaan. Een Deny-regel in een aanvulling weigert de toets, omdat het effect niet is gedocumenteerd. Een COM-verbod in een aanvulling is alleen een waarschuwing: het werkt alleen in een basisbeleid.

`Test-RiseAppControlSupplemental` weigert een aanvulling met een van deze codes:

| Code | Reden |
| --- | --- |
| `optie-13`, `optie-14`, `optie-18` | Deze opties verzwakken de grens. |
| `optie-niet-toegestaan`, `optie-onbekend` | Een aanvulling kent alleen optie 6 (en 5). |
| `com-alles`, `com-onbekende-sleutel`, `com-niet-in-lijst`, `com-waarde` | COM voor alle objecten, of een object buiten de vaste lijst (zonder `-AllowedComObjects` is die lijst leeg). |
| `com-onbekende-provider` | Een COM-instelling met een provider die Learn niet noemt, of anders geschreven (`powershell` is niet `PowerShell`). |
| `pad-schrijfbaar` | Een pad buiten `Program Files`, met `..` of met een jokerteken aan het begin. |
| `hele-uitgever`, `uitgever-ontbreekt` | Een ondertekenaar zonder bestandsregel of zonder uitgever. |
| `regel-op-naam`, `allow-alles`, `regel-leeg`, `bestandsattribuut-zonder-naam`, `hash-ongeldig` | Een regel die meer toestaat dan een bestand. |
| `verboden-programma` | Een shell, scripthost of programma van de verbodslijst. |
| `kernel-scenario`, `deny-in-aanvulling`, `beleidsondertekenaar`, `appsettings` | Hoort niet in een aanvulling. |
| `geen-aanvulling`, `geen-basis-id`, `zelfde-id`, `verkeerde-basis`, `ref-onbekend`, `xml-ongeldig` | Het bestand is geen geldige aanvulling van de toegestane lijst. |

## Activeren op de VM

`RiseAppControl.psm1` kopieert in plan-modus niets en doet het met `-Apply`:

- `Enable-RiseAppControlBase -PolicyRoot C:\RISE\policy` kopieert `appcontrol\base-allow.cip` en `appcontrol\base-deny.cip` naar `C:\Windows\System32\CodeIntegrity\CiPolicies\Active\{id}.cip`.
- `Enable-RiseAppControlPack -Name <pakket> -PolicyRoot C:\RISE\policy` doet dat voor `appcontrol\packs\<pakket>.cip`.
- `Get-RiseAppControlState` leest `CiTool --list-policies -json` (met `-Runner` te vervangen) voor de probe. `Get-RiseAppControlBaseStatus` vat de twee basisbeleiden samen: aanwezig, actief, modus, handhaaft.

Learn beschrijft dit pad (kopiëren, herstarten). Of een nieuw beleid zonder herstart actief wordt, staat niet in de documentatie: zie Open punten.

## Tests

| Bestand | Wat |
| --- | --- |
| `image\tests\Test-AppControlPolicy.ps1` | Opties, verbodslijst, COM, ID's, determinisme, de toets op aanvullingen, de begeleidende mappen van een pakket (`pack-companions.json`), schema `cipolicy.xsd`. Zonder ConfigCI. |
| `image\tests\Test-AppControlConfigCi.ps1` | Compileren en scannen met ConfigCI. Zonder ConfigCI staat er `SKIP: ConfigCI ontbreekt` en telt de toets als geslaagd. |
| `image\tests\Test-RiseAppControl.vm.ps1` | De module voor de VM in Windows PowerShell 5.1, met vervangende runners. |
| `image\tests\Test-AppControlAuditSigners.ps1` | De tool voor de ondertekenaars: invoervormen, de gemeten voorbeeldgebeurtenissen (`image\tests\fixtures\appcontrol-audit`), classificatie, ongetekend en zelf ondertekend, bekende ondertekenaars, deterministische uitvoer en de stap naar de generator. |
| `image\tests\live\Live-AppControl-Audit.ps1` | Alleen op de runner van GitHub: laadt de beleidsbestanden in **auditmodus** met CiTool en verwijdert ze weer. Meet daarna de gebeurtenissen 3076 en 3089 van een ongetekend, een zelf ondertekend en een door een derde ondertekend programma, en de ondertekenaars van de Azure Guest Agent. Nooit lokaal. |
| `image\tests\live\Live-AppControl-Edge.ps1` | Alleen op de runner: laadt de toegestane lijst in **auditmodus**, start `msedge.exe` (en de hulpprocessen) en leest welke bestanden van Edge de lijst zou weigeren (3076). Drukt ook de handtekening van de drie Edge-programma's en de andere gemelde bestanden af. Zie *Edge onder de toegestane lijst*. Nooit lokaal. |

De AppLocker-toetsen (`Test-AppLockerPolicy.ps1`, `Live-AppLocker-*.ps1`) staan in `image\policy\applocker\README.md`.

## Gemeten op de runner

De live toets `Live-AppControl-Audit.ps1` compileert de twee basisbeleiden (auditversie) en een aanvulling, laadt ze met `CiTool --update-policy` en verwijdert ze weer met `CiTool --remove-policy`. Gemeten op de runner van GitHub: Windows Server 2025 Datacenter, build 26100, 21 december 2026.

- De generators geven beleidsbestanden die `ConvertFrom-CIPolicy` compileert en die `CiTool` laadt. Het verwijderen slaagde voor alle drie.
- `CiTool --list-policies -json` geeft per beleid `PolicyID` (kleine letters, zonder accolades), `BasePolicyID`, `FriendlyName`, `Version`, `VersionString`, `IsSystemPolicy`, `IsSignedPolicy`, `IsOnDisk`, `IsEnforced`, `IsAuthorized` en `PolicyOptions`. `PolicyOptions` is een lijst met de namen van de opties, bijvoorbeeld `Enabled:Audit Mode`. Bij een aanvulling toont CiTool de opties van het basisbeleid (zonder optie 17).
- De toegestane lijst (met optie 16) en de aanvulling hadden direct `IsEnforced` en `IsAuthorized` op `true`. De verbodsbasis (zonder optie 16) had beide op `false`.
- Gebeurtenis 3099 (logboek `Microsoft-Windows-CodeIntegrity/Operational`) heeft de velden `PolicyNameBuffer`, `PolicyIdBuffer` (een versie), `PolicyGUID` (met accolades), `Status`, `Options` (hex), `PolicyHash` en `OptionsV2`. Direct na het laden stonden in de zes nieuwste gebeurtenissen alleen systeembeleiden, geen van de drie beleidsbestanden. Dat deze gebeurtenis voor beleid dat met CiTool is geladen nooit wordt geschreven, is niet vastgesteld. Voor de modus is `PolicyOptions` de bron.
- Gemeten op een werkplek met Windows 11 (build 26300) en beleid van de organisatie, alleen lezen: gebeurtenis 3099 komt bij de start van Windows en ook later, bij een update van een beleid. Hetzelfde beleids-ID had meer dan één gebeurtenis, met een andere `PolicyNameBuffer` en een andere `PolicyHash`. Een zoekactie op alleen het beleids-ID over het hele logboek kan dus bewijs van een eerdere versie of van een eerdere start teruggeven. `PolicyIdBuffer` is bij beleid van Windows een versie (`10.0.29520.0`), bij beleid van de organisatie een naam. De gebeurtenissen hebben `TimeCreated` in UTC; de start van Windows (`LastBootUpTime`) lag 11 seconden voor de eerste gebeurtenis 3099 van die start.

## Gemeten: de gebeurtenissen 3076, 3077 en 3089

Gemeten met de live toets `Live-AppControl-Audit.ps1` op de runner van GitHub (Windows Server 2025 Datacenter, build 26100, PowerShell 7.6, 21 en 22 december 2026). De toets laadt de toegestane lijst, de verbodslijst en een aanvulling in **auditmodus**. Daarna start hij drie programma's uit een tijdelijke map: `unsigned.exe` en `selfsigned.exe` (met een eigen certificaat `CN=RISE Audit Test`), allebei gebouwd met `csc.exe`, en `thirdparty.exe`, een kopie van `node.exe` van OpenJS Foundation. Er wordt niets gehandhaafd. De toets leest de gebeurtenissen, geeft ze aan de tool en ruimt alles op. De voorbeeldgebeurtenissen staan zonder machinegegevens in `image\tests\fixtures\appcontrol-audit\`.

### Veldnamen

| Gebeurtenis | Versie | Velden (in de volgorde van de gebeurtenis) |
| --- | --- | --- |
| 3076 (audit) | 5 | `FileNameLength`, `File Name`, `ProcessNameLength`, `Process Name`, `Requested Signing Level`, `Validated Signing Level`, `Status`, `SHA1 Hash Size`, `SHA1 Hash`, `SHA256 Hash Size`, `SHA256 Hash`, `SHA1 Flat Hash Size`, `SHA1 Flat Hash`, `SHA256 Flat Hash Size`, `SHA256 Flat Hash`, `USN`, `SI Signing Scenario`, `PolicyNameLength`, `PolicyName`, `PolicyIDLength`, `PolicyID`, `PolicyHashSize`, `PolicyHash`, `OriginalFileNameLength`, `OriginalFileName`, `InternalNameLength`, `InternalName`, `FileDescriptionLength`, `FileDescription`, `ProductNameLength`, `ProductName`, `FileVersion`, `PolicyGUID`, `UserWriteable`, `PackageFamilyNameLength`, `PackageFamilyName` |
| 3089 | 3 | `TotalSignatureCount`, `Signature`, `CacheState`, `Hash Size`, `Hash`, `PageHash`, `SignatureType`, `ValidatedSigningLevel`, `VerificationError`, `Flags`, `PolicyBits`, `NotValidBefore`, `NotValidAfter`, `PublisherNameLength`, `PublisherName`, `IssuerNameLength`, `IssuerName`, `PublisherTBSHashSize`, `PublisherTBSHash`, `IssuerTBSHashSize`, `IssuerTBSHash`, `OPUSInfoLength`, `OPUSInfo`, `EKUsSize`, `EKUs`, `KnownRoot` |
| 3077 (gehandhaafd) | 5 | Niet gemeten in een echte gebeurtenis: er wordt niets gehandhaafd. De providermetadata van Windows (`Get-WinEvent -ListProvider Microsoft-Windows-CodeIntegrity`) geeft voor 3077 versie 5 dezelfde veldnamen als voor 3076. |

De tool zoekt velden zonder te letten op hoofdletters en spaties, en kent ook de namen uit andere versies (`FileNameBuffer`, `PolicyNameBuffer`). Het provider-ID in elke gebeurtenis is `{4ee76bd8-3cf4-44a0-a0ac-3937643e37a3}`.

### Wat de gebeurtenissen laten zien

- **Koppeling.** Een 3089 heeft dezelfde `Correlation ActivityID` (deel `System` van de gebeurtenis) als zijn 3076. Alle 24 gebeurtenissen 3089 hadden een 3076 met hetzelfde ID.
- **Ongetekend bestand.** Learn zegt: één gebeurtenis 3089 met `TotalSignatureCount` 0. Gemeten: `TotalSignatureCount` 1, `SignatureType` 0, `PublisherName` en `IssuerName` `Unknown`, lege TBS-hashes, `EKUsSize` 0 en `KnownRoot` 0. De tool herkent beide vormen als `unsigned`.
- **Zelf ondertekend bestand.** `SignatureType` 1, `PublisherTBSHash` gevuld, `IssuerTBSHash` leeg (`IssuerTBSHashSize` 0) en `KnownRoot` 2 (Self-Signed). Zo'n bestand geeft geen ondertekenaar met een CA.
- **`VerificationError`.** 21 (*Failed to pass App Control policy*) bij elk bestand dat het beleid weigerde, ook bij een ongetekend bestand (niet 3, *File isn't signed*) en bij een geldige handtekening.
- **Pad.** `File Name` is een apparaatpad: `\Device\HarddiskVolume3\...`. Volume 3 was het systeemvolume. De tool toont het als `C:`.
- **Bestandsnaam.** `OriginalFileName`, `FileVersion` en `ProductName` staan in de 3076 en komen uit de versie-informatie van het bestand. Een regel op bestandsnaam gebruikt de originele naam. Die kan afwijken van de naam op schijf: `WaAppAgent.exe` heeft `MonitoringAgent` (statisch gemeten, zie hieronder) en de stubs `api-ms-win-*.dll` van de Guest Agent hebben `apisetstub`, zonder extensie. `ProductName` kan niet-ASCII-tekens hebben (`Microsoft® Windows® Operating System`).
- **EKU's.** `EKUs` is een blob: eerst het aantal, daarna per EKU de lengte en de bytes van de OID. Per EKU is `01` + de lengte + de bytes gelijk aan het attribuut `Value` van een EKU in een beleidsbestand (afgeleid uit de voorbeeldbeleiden van Windows).
- **TBS-hashes.** `PublisherTBSHash` is de TBS-hash van het bladcertificaat. `IssuerTBSHash` is die van het certificaat dat het blad heeft uitgegeven (gemeten voor het programma van een derde: ketenelement 1 en 2). Het algoritme verschilt per certificaat: SHA-384 (48 bytes) voor de certificaten van OpenJS Foundation en voor Microsoft Code Signing PCA 2024, SHA-256 (32 bytes) voor het blad van Microsoft Corporation en voor oudere CA's.
- **`KnownRoot`.** Decimaal in de gebeurtenis. De tabel op Learn noemt hexadecimale waarden: 22 is id `16`, *Microsoft Identity Verification Root Certificate Authority 2020*. Dat is het rootcertificaat van `node.exe` (gemeten keten hieronder).

### De TBS-hash van de tool tegen ConfigCI

De live toets vergelijkt `certRoot.value` van de tool met het `CertRoot` dat `New-CIPolicy -Level FilePublisher` (via `Get-RiseCiFileInventory`) voor hetzelfde bestand maakt, en telt de certificaten in de keten.

| Bestand | Keten | Tool tegen ConfigCI |
| --- | --- | --- |
| vier bestanden van Microsoft, .NET en Azure (CA's *Microsoft Code Signing PCA 2024* en *Azure RSA Public Services Code Signing PCA*) | 3 certificaten | gelijk |
| `node.exe` van OpenJS Foundation | 4 certificaten: *OpenJS Foundation*, *Microsoft ID Verified CS EOC CA 03*, *Microsoft ID Verified Code Signing PCA 2021*, *Microsoft Identity Verification Root Certificate Authority 2020* | **niet gelijk**: de tool heeft de TBS-hash van ketenelement 2 (`IssuerTBSHash`), ConfigCI die van element 3, het hoogste certificaat onder de root |

Bij drie certificaten is de CA onder het blad ook het hoogste certificaat onder de root; dan is de tool goed. Bij vier of meer niet. Daarom staat in *Het resultaat lezen* de controle met `Get-RiseCiFileInventory`. Welke van beide waarden een beleid bij vier certificaten laat werken, is niet gemeten; de waarde van ConfigCI is die van het gedocumenteerde pad.

### Het logboek

`Microsoft-Windows-CodeIntegrity/Operational` heeft `LogMode` Circular en `MaximumSizeInBytes` 1052672 (1 MB, het minimum). Na 24 geweigerde bestanden en het laden van de beleidsbestanden was `FileSize` gelijk aan dat maximum (181 gebeurtenissen): de oudste gebeurtenissen worden dan overschreven. Een gebeurtenis was gemiddeld 2304 tekens XML. `wevtutil sl Microsoft-Windows-CodeIntegrity/Operational /ms:67108864` zette de grootte op 64 MB; de toets zette hem daarna terug.

### Platformonderdelen op de runner

- `C:\WindowsAzure` bestaat (onder meer `GuestAgent_2.7.41491.1243_2026-12-13_210341`, `Config`, `Events`, `Logs` en `SecAgent`). `C:\Packages\Plugins` bestaat maar is leeg. `C:\Program Files\Microsoft RDInfra` bestaat niet.
- De stubs `api-ms-win-*.dll` in de map van de Guest Agent gaven bij het laden gebeurtenissen: classificatie `platform`, component `azure-guest-agent`, ondertekenaar *Microsoft Corporation* met CA *Microsoft Code Signing PCA 2024*.
- Statisch gemeten (handtekening en ConfigCI van de bestanden zelf, zonder gebeurtenissen): alle negen programma's van de Guest Agent (`BfeToolWin8.exe`, `CollectGuestLogs.exe`, `CollectVMHealth.exe`, `IpAddressAssignment.exe`, `RemoveOldGuestagentInstallation.exe`, `WaAppAgent.exe`, `WaSecAgentProv.exe`, `WindowsAzureGuestAgent.exe` en `WindowsAzureGuestAgentGateKeeper.exe`) zijn geldig ondertekend door *Microsoft Corporation* met CA *Microsoft Code Signing PCA 2024*. Het `CertRoot` van ConfigCI is bij alle negen `B52C1E712CF71D080614DDF95F8258BE0738C0722BD8A55F0AF4361BACEE35B6D73DCACB1B9DE10B5FD28508A3A50EAE` (SHA-384 van de TBS van die CA). Let op de originele bestandsnaam: `WaAppAgent.exe` heet in de versie-informatie `MonitoringAgent`, en `RemoveOldGuestagentInstallation.exe` heet `RemoveOldGuestAgentInstallation.exe`. Een regel op bestandsnaam gebruikt de naam uit de versie-informatie. Dezelfde ondertekenaar tekent ook PowerShell 7 (gemeten voor `pwsh.exe` op een werkplek: *Microsoft Corporation*, CA *Microsoft Code Signing PCA 2024*) en andere Microsoft-software: een regel op de hele uitgever staat dus veel meer toe dan de agent. Daarom is `platform-signers.json` niet op de hele uitgever gebouwd: zie *Platformonderdelen*.

### Edge onder de toegestane lijst

De runtime-eigenaar voegt Edge toe als platformapplicatie. Dat vraagt of de toegestane lijst (de basis DefaultWindows plus de regels van RISE, zonder platformonderdelen) Edge al toestaat. De live toets `Live-AppControl-Edge.ps1` laadt de lijst in **auditmodus** en start `msedge.exe` en zijn hulpprocessen. Gemeten op de runner (Windows Server 2025, build 26100, Edge 159.0.4402.55 in `C:\Program Files (x86)\Microsoft\Edge\Application`, 22 december 2026, in elke run hetzelfde resultaat):

- Gestart: `msedge.exe --version` (exitcode 0), `msedge.exe --headless=new --dump-dom about:blank` (exitcode 0, de lege pagina), `msedge_proxy.exe --version` (exitcode 0) en `msedgewebview2.exe --version` (exitcode 13, geen uitvoer; niet onderzocht, en in auditmodus weigert niets).
- **Geen enkel bestand van Edge is gemeld**: 9 gebeurtenissen 3076, 0 daarvan voor Edge, 0 gebeurtenissen 3077. `msedge.exe`, `msedgewebview2.exe` en `msedge_proxy.exe` zijn dus niet in `platform-signers.json` nodig, voor zover dit op deze machine is gemeten.
- De meting werkt: een ongetekend programma van de toets staat wel in de gebeurtenissen. De andere acht zijn `wsl.exe` en `wslserviceproxystub.dll` (`C:\Program Files\WSL`) en zes DLL's van PowerShell 7 die de testrunner zelf laadt (`Microsoft.Management.Infrastructure.*.dll`, `System.Runtime.*.dll`, `System.Threading.Tasks.dll`). Die zijn net als Edge door Microsoft ondertekend en worden wel gemeld.
- De handtekening van de drie Edge-programma's is geldig: onderwerp `CN=Microsoft Corporation`, uitgever van het certificaat `CN=Microsoft Code Signing PCA 2024`, `IsOSBinary` is `False`. Dat is dezelfde CA als van PowerShell 7 en de Azure Guest Agent.
- **Waarom Edge niet wordt gemeld, is niet vastgesteld.** `DefaultWindows_Enforced.xml` (gelezen op een werkplek met Windows 11, build 26300) noemt Edge niet, en de handtekening is niet die van Windows. De oorzaak kan in Windows Server 2025 zitten. Dat de lijst Edge ook op het Windows 11-image van de VM toestaat, is niet gemeten. De eerste bouw is een auditbouw (proef 2): die laat het zien in gebeurtenis 3076. Staat Edge daar wel bij, dan hoort hij in `platform-signers.json` (de tool `Get-AppControlAuditSigners.ps1` geeft de waarden).
- Niet gemeten: een andere versie van Edge, de updater van Edge, de overige programma's in de map van Edge (alleen de drie hierboven zijn gestart) en wat Edge laadt bij een echte sessie.

**Edge in de auditronde met de nieuwe lijst: wat het testprofiel moet veranderen.** Het testprofiel van de pipeline noemt nu alleen het testpakket (`apps: ["rise-testapp"]`): Edge zit er niet in, de positieve controle `ctl-edge` van de aanvalstest is daarom `absent` en `msedge.exe` start in de ronde nooit. Zo meet de ronde niet of DefaultWindows Edge op Windows 11 dekt (op de runner, Windows Server 2025, gaf Edge geen gebeurtenis 3076; waarom is niet vastgesteld). Wat er moet veranderen:
1. **`apps` moet `edge` noemen.** `edge` is de ingebouwde platformapplicatie (vast pad `C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`, geen pakket). De VM staat het alleen toe als `sites` niet leeg is en het plafond van het image websites heeft.
2. **`sites` niet leeg, binnen het plafond, en op de runner op te lossen.** `rise-smoke-deny.json` heeft `edge.allowedSites: ["example.com"]` en geen `postBuild.sites`; dan nemen de sites van het testprofiel dat plafond over, dus dit is al goed (en `example.com` is een echte host, anders dan `exam.example.nl`).
3. **Een startpagina is niet nodig.** Wel mogelijk: `postBuild.startPage: "https://example.com/"` (een https-URL met een host uit `sites`).
De pipeline kan dit nu niet: `New-PostBuildProfile` (`image/build/ImageBuild.Lib.ps1`) leidt `apps` alleen af van de startbestanden van de pakketten. Er is een sleutel nodig die `edge` aan `apps` toevoegt (bijvoorbeeld `postBuild.platformApps: ["edge"]`, met een weigering als de sites dan leeg zijn en een regel in `image-config.schema.json`); dat is een wijziging voor de pipeline-eigenaar. Een configuratie voor de ronde is dan `rise-smoke-deny.json` met die sleutel. Wat de ronde meet: of `ctl-edge` de uitkomst `allowed` heeft (Edge start) en of gebeurtenis 3076 voor `msedge.exe` of een hulpproces van Edge verschijnt (geen 3076 betekent dat DefaultWindows Edge op Windows 11 dekt). Zo nodig komt Edge dan met een ondertekenaar in `platform-signers.json` (dezelfde CA als PowerShell 7: dan op bestandsnaam, niet op de hele CA).

### Windows Installer-bestanden (MSI) onder de toegestane lijst

`Build-Policy.ps1` zet de twee MSI's van de AVD-agent en de boot loader op hash op de toegestane lijst (3 hashregels per MSI: `Authenticode SIP Sha256`, `Sha1` en `Sha256`; de scan van `New-CIPolicy` gaf die drie voor de echte MSI's). Wat dat bij een gehandhaafd beleid doet:
- [BRON, Learn: *Understanding App Control event IDs*, tabel *App Control block events for packaged apps, MSI installers, scripts, and COM objects*] Windows Installer-bestanden (MSI) horen bij de bestanden die een host (hier Windows Installer) aan App Control voorlegt: de gebeurtenissen staan in het logboek *AppLocker - MSI and Script* (8028 in auditmodus, 8029 gehandhaafd, 8038 voor de handtekening) en niet bij de gewone 3076 en 3077 voor uitvoerbare bestanden. Learn zegt er bij dat de host de uitkomst afdwingt: dat een MSI zonder regel onder een gehandhaafd beleid echt niet installeert, is dus een gedrag van Windows Installer dat hier niet is gemeten.
- **Niet gemeten, en niet af te leiden uit Learn:** of de hashregels van de AVD-MSI's `msiexec` onder een gehandhaafd beleid de MSI laten installeren, of een MSI op hash, op ondertekenaar of op beide wordt toegestaan, en of een zelfupdate van de AVD-agent (die met MSI's werkt) onder een gehandhaafde lijst slaagt. De auditronde laat het zien (8028 en 8029), een gehandhaafde ronde pas zeker. `register-host.ps1` controleert hash en handtekening van elke MSI tegen `manifest.json` voordat `msiexec` start; dat staat los van wat App Control daarna doet. Een aanwijzing uit de gehandhaafde ronde van core (2026.12.9, nog zonder de pad-regels voor Windows Installer): de installatie van de agent kwam bij `msiexec` tot de aangepaste acties (3077 voor hun bestanden, daarna Windows Installer 1723 en MSI 1603), dus [AFGELEID] de MSI's op hash waren niet het probleem; die bestanden zijn nu pad-regels (zie *De aangepaste acties van Windows Installer* bij *Platformonderdelen*). Een zelfupdate met een nieuwe MSI blijft NIET gemeten.

### Wat de runner niet kan vaststellen

- De ondertekenaars van de AVD-agent, de boot loader, de SxS-stack en de Geneva-agent: die onderdelen staan niet op de runner. Ze worden pas geïnstalleerd bij de registratie van de host (besluit 6) en zijn dus ook in het image niet te meten.
- De handlers van VM-extensies: `C:\Packages\Plugins` is leeg.
- Een echte gebeurtenis 3077: dat vraagt een gehandhaafd beleid, en dat is op de runner verboden.
- Wat de agent doet na een update: andere bestandsnamen of een andere ondertekenaar. Daarvoor zijn twee versies van de agent nodig.
- Het gedrag van een gehandhaafd beleid. Alles hierboven is in auditmodus gemeten.

## Open punten

Wat niet is vastgesteld, staat hier en is niet als feit in de code gezet.

1. **Platformonderdelen.** De regels per onderdeel staan in *Platformonderdelen* (pad-regels voor wat ongetekend is, `FilePublisher` voor de Run Command-handler, `gedekt` voor de AVD-onderdelen); het besluit om niet de hele CA toe te staan is genomen en de generator weigert een ondertekenaar zonder bestanden. Wat niet is vastgesteld, staat daar onder *NIET gemeten (toegestane lijst v2)*: alles op een gehandhaafde lijst, de agent na een eigen update, een nieuwe handlerversie met extra bestanden, de Geneva-agent, en of App Control de mappen boven een pad-regel meeneemt in zijn controle. Op de runner is alleen de ondertekenaar van de programma's van de Azure Guest Agent gemeten (*Microsoft Corporation*, CA *Microsoft Code Signing PCA 2024*, ook de CA van PowerShell 7).
2. **Activeren zonder herstart.** Learn beschrijft kopiëren naar `CiPolicies\Active` en herstarten, en `CiTool --update-policy` als methode. Dat een nieuw beleid daarmee zonder herstart actief wordt, is niet gedocumenteerd. De live toets laat zien wat er op de runner gebeurt (zie *Gemeten op de runner*): de toegestane lijst (met optie 16) en de aanvulling waren direct actief, de verbodsbasis (zonder optie 16) niet. Dat de herstart daarvoor nodig is en dat optie 16 het verschil maakt, is afgeleid uit één meting. Proef 2 en 16 meten het op een VM.
3. **COM-verbod naast AllKeys.** Het voorbeeldbeleid AllowAll heeft `AllKeys = true`. De verbodslijst laat dat staan en weigert de twee objecten van `scrrun.dll` (Scripting.FileSystemObject en Scripting.Dictionary) per provider. Of een verbod op één object wint van `AllKeys` in hetzelfde beleid, is niet gedocumenteerd. Proef 13 meet het.
4. **ProductName naast FileName.** Een FilePublisher-regel krijgt `FileName`, `MinimumFileVersion` en `ProductName` in één `FileAttrib`. Het schema staat dat toe en het compileert. Dat de voorwaarden samen gelden (EN), is afgeleid en niet gedocumenteerd. Gebruik `-NoProductName` als de proef iets anders laat zien.
5. **Modus van een geladen beleid.** CiTool toont `Is Currently Enforced`. Learn beschrijft dat als: het beleid is actief. Het zegt niet of de modus audit is (afgeleid). De modus komt uit `PolicyOptions` in de JSON van CiTool. Dat veld staat niet in Learn, maar het staat in de uitvoer op de runner (zie *Gemeten op de runner*). Een andere Windows-build kan het anders doen. Zonder `PolicyOptions` valt de module terug op gebeurtenis 3099, maar alleen onder strenge voorwaarden: de gebeurtenis is van de huidige start van Windows (na `LastBootUpTime`), `Status` is 0, de naam in de gebeurtenis is de naam van het geladen beleid (`RISE-AppControl-Allow` of `RISE-AppControl-Allow-Audit`: de auditversie en de gehandhaafde versie hebben hetzelfde beleids-ID, maar niet dezelfde naam) en de Id in de gebeurtenis is `RISE-` en de versie van het geladen beleid. Het nieuwste bewijs per beleids-ID telt. Voldoet het bewijs niet, dan is de modus `unknown`, staat de reden in `ModeNote` en telt het beleid niet als gehandhaafd. Wat dit niet afdekt: een beleid dat na de start met dezelfde naam en versie maar andere opties is vervangen. De generator zet de modus in de naam, dus dat kan met onze beleidsbestanden niet; een met de hand bewerkt bestand wel. Dat de velden `PolicyNameBuffer` en `PolicyIdBuffer` de naam en de Id uit de beleidsinformatie zijn, is afgeleid uit gebeurtenissen van systeembeleid en van beleid van een organisatie (zie *Gemeten op de runner*); voor een beleidsbestand van RISE dat met CiTool is geladen is dat niet gemeten, omdat er op de runner geen gebeurtenis 3099 voor kwam.
6. **Verbodslijst is niet volledig.** Microsoft verbiedt ook ruim vierhonderd bestanden met hashes (oude versies van `System.Management.Automation.dll`, `HVCIScan.exe`) en oude versies van `msxml3.dll`, `msxml6.dll` en `jscript9.dll`. Die staan hier niet. Ook `regsvr32.exe`, `rundll32.exe`, `regasm.exe`, `regsvcs.exe` en `bitsadmin.exe` zijn niet toegevoegd: ze zijn niet gemeten en een verbod kan Windows of de extensies breken. Een pakket mag ze niet toestaan (de toets weigert `regsvr32.exe` en `rundll32.exe`). `csc.exe`, `vbc.exe` en `jsc.exe` (de compilers van .NET Framework) staan er bewust niet in en `Get-RiseAppControlBlockList` weigert ze: de build en de aanvalstest gebruiken ze als SYSTEM. Voor studenten weigert AppLocker ze (`image\policy\applocker\README.md`), samen met regsvr32, regasm, regsvcs en bitsadmin; `rundll32.exe` blijft toegestaan.
7. **Catalogus-ondertekende bestanden.** De scan van het pakket maakt hash-regels voor bestanden die alleen met een catalogus zijn ondertekend. Een update van zo'n bestand vraagt een nieuwe scan. Pakketten met een updater die aanstaat worden al geweigerd (`updatesDisabled`).
8. **Alleen gecompileerd, nog niet op een VM gemeten.** De tests compileren de beleidsbestanden met `ConvertFrom-CIPolicy` en valideren ze tegen `cipolicy.xsd`. Dat de beleidsbestanden op een VM doen wat het ontwerp wil, volgt pas uit proef 2, 3, 4 en 16.

## Verzoeken aan andere eigenaren

- **Runtime (first-boot, probe, shell, register):** de RISE-scripts mogen `Scripting.FileSystemObject` en `Scripting.Dictionary` niet gebruiken. Die objecten zijn apparaatbreed geweigerd. Gebruik `Enable-RiseAppControlBase`, `Enable-RiseAppControlPack`, `Get-RiseAppControlState` en `Get-RiseAppControlBaseStatus` met deze namen. Reken op een herstart na het activeren: de verbodsbasis was op de runner direct na het laden nog niet actief (afgeleid: pas na een herstart; zie *Gemeten op de runner*). `Get-RiseAppControlBaseStatus` meldt tot die tijd `Active = false`. `Get-RiseAppControlState` heeft een eigenschap `ModeNote` (de reden dat bewijs uit gebeurtenis 3099 niet is geaccepteerd; de modus is dan `unknown` en telt niet als gehandhaafd) en een parameter `-BootTime` voor tests; `image\payload\README.md` kan dat noemen.
- **Runtime en Edge:** op de runner meldde de toegestane lijst geen enkel bestand van `msedge.exe`, `msedgewebview2.exe` en `msedge_proxy.exe` (zie *Edge onder de toegestane lijst*). Waarom niet is niet vastgesteld en op Windows 11 is het niet gemeten: de auditbouw laat het zien (gebeurtenis 3076). Voeg Edge pas aan `platform-signers.json` toe als die meting het vraagt. AppLocker heeft voor studenten een regel per applicatie van het profiel. Naast `msedge.exe` staan er 16 andere programma's in de map van Edge op de runner (onder meer `msedge_proxy.exe`, `pwahelper.exe`, `identity_helper.exe`, `msedge_pwa_launcher.exe`, `notification_helper.exe` en `setup.exe`, een deel ook in de map met het versienummer). Met alleen een regel voor `msedge.exe` zijn die voor een student allemaal `DeniedByDefault` (`Test-AppLockerPolicy`, offline, 22 december 2026). Start Edge zelf een ander programma uit die map, dan weigert AppLocker het: neem dat in `-Apps` op (ook de kindprocessen).
- **Windows-beleid (registry en services):** Microsoft raadt aan de service `WebClient` uit te zetten als de WebDAV-bestanden `davsvc.dll` en `webclnt.dll` worden geweigerd. Dat is een instelling voor de eigenaar van `image\policy\registry`.
- **Pakketten:** `pack.json` moet de kindprocessen noemen. Zonder regel in de aanvulling start een kindproces niet.
- **De teststap van de build (`image\build`, `image\tools`):** zet het logboek `Microsoft-Windows-CodeIntegrity/Operational` op de test-VM groter vóór de auditbouw (`wevtutil sl Microsoft-Windows-CodeIntegrity/Operational /ms:67108864`), haal de gebeurtenissen 3076, 3077 en 3089 op als XML (zie *Platformonderdelen vaststellen*, stap 4: `Get-WinEvent`, UTF-8) en roep `image\tools\Get-AppControlAuditSigners.ps1` aan. Het resultaat is JSON zonder machinegegevens; het mag in het logboek van de run, maar de ruwe gebeurtenissen niet (ze hebben computernaam, gebruikersnamen en paden).
- **De samenvatting van de pipeline (`image\build`, `CodeIntegrityBlocks.Lib.ps1`) voor de regels onder `C:\Windows\Installer`:** `$script:CiBlockExpectedFolders` kent alleen de Azure-onderdelen. Een regel `[pscustomobject]@{ Text = 'Windows\Installer\MSI*.tmp (de aangepaste acties van de MSI''s van de AVD-agent, pad-regels)'; Prefix = 'windows\installer\msi' }` maakt de verwachting 'geen 3076 (auditronde) of 3077 (gehandhaafde bouw) meer voor deze bestanden' compleet; de teller `PathRuleWriteable` leest de nieuwe patronen al uit `platform-signers.json`. De teksten die 'WindowsAzure en Packages\Plugins' noemen (`image\build\README.md`, `image\build\vm\README.md`, `PlatformAcl.Lib.ps1`, de reden `patterns-invalid`) tellen nu drie mappen. De lijst van mappen in `runcommand\Run-PlatformAclMeasurement.ps1` (dat de eigenaar van de payload schreef) is in dezelfde wijziging als de generator aangepast: `Test-RuntimePlatformAclMeasurement.vm.ps1` eist dat beide dezelfde mappen toestaan.
