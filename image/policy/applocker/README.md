# AppLocker: regels voor de studenten

Applicatiecontrole (App Control for Business) is de harde grens van het image voor iedereen. AppLocker is de tweede laag, alleen voor studenten (besluit 3 en bijlage C van het ontwerp). Het beleid wordt bij de eerste start van de VM gebouwd uit het examenprofiel: alleen de applicaties van het profiel krijgen een toestemmingsregel.

## Bestanden

| Bestand | Wat het is |
| --- | --- |
| `applocker.json` | Vaste gegevens: de SID's, de vaste platformregels (`platform`), de standaardregel voor de map Windows met de mappen waarin gebruikers kunnen schrijven (uitzonderingen op pad), de hulpprogramma's die studenten niet mogen starten (uitgever, originele bestandsnaam, productnaam, bron en bewijsstatus), de vorm van het verbod en de lijst met bronnen (`bronnen`). |
| `..\..\payload\scripts\lib\RiseAppControl.psm1` | De builder `Get-RiseAppLockerXml`, de functies om het beleid te zetten en te lezen, en `Get-RiseWritableWindowsFolders` (leest alleen ACL's). |

Op de VM staat `applocker.json` onder `C:\RISE\policy\applocker\`. De module leest het via `-PolicyRoot` (`C:\RISE\policy`).

## Functies

```powershell
Import-Module C:\RISE\bin\lib\RiseAppControl.psm1

$xml = Get-RiseAppLockerXml -PolicyRoot C:\RISE\policy -Apps $apps `
    -ShellPath 'C:\Program Files\RISE\RiseShell.exe'
Set-RiseAppLockerPolicy -Xml $xml            # plan: schrijft op wat er zou gebeuren
Set-RiseAppLockerPolicy -Xml $xml -Apply     # zet het beleid
Get-RiseAppLockerState                       # service en effectief beleid, voor de probe
```

- `-Apps`: objecten met `Path` (volledig pad, geen jokerteken) en optioneel `Hash` (SHA-256 zoals AppLocker die berekent), `Publisher`, `ProductName` en `BinaryName`. Een packaged app heeft `PackageName` en `Publisher`. Met `Hash` komt er een hash-regel, anders met `Publisher` een regel op uitgever en originele bestandsnaam, anders een regel op het volledige pad.
- Geef ook de kindprocessen van de pakketten mee. AppLocker beoordeelt elk programma dat een student start, ook als een applicatie het zelf start.
- `-ShellPath` en `-ShellHash`: de RISE-shell staat op hash. Zonder `-ShellHash` leest de module de hash met `Get-AppLockerFileInformation`.
- `-AuditOnly`: alle collecties op `AuditOnly` in plaats van `Enabled`.
- `-Accessibility`: de id's (`osk`, `narrator`, `magnifier`) van de hulpmiddelen voor toegankelijkheid die het profiel aanzet; voor die hulpmiddelen krijgt de regel voor de map Windows geen uitzondering (zie 'Toegankelijkheid'). `Get-RiseAppLockerAccessibility` leest uit het effectieve beleid welke hulpmiddelen een student kan starten (voor de probe).
- De uitvoer is vast: dezelfde invoer geeft dezelfde XML. De regel-ID's komen uit een naam. Dezelfde uitzondering staat maar een keer in de XML (de OpenSSH-programma's delen er een).

## Wat het beleid doet

| Collectie | Regels |
| --- | --- |
| Exe | Everyone mag de map Windows (`%WINDIR%\*`), met als uitzondering de hulpprogramma's uit `applocker.json` (op uitgever en originele bestandsnaam) en de mappen onder Windows waarin gebruikers kunnen schrijven (op pad). Beheerders mogen alles. Daarna de vaste platformprogramma's (op uitgever en originele bestandsnaam, voor Everyone of alleen voor SYSTEM, zie `platform`), één regel per applicatie van het profiel en één voor de RISE-shell (hash). De standaardregel voor `Program Files` ontbreekt. |
| Script | Alleen beheerders. Voor studenten is er geen toestemmingsregel. |
| Msi (Windows Installer) | Alleen beheerders. |
| Appx (packaged apps) | Beheerders mogen alles. Voor Everyone alleen de vaste platformpakketten en de packaged apps van het profiel. |
| Dll | `NotConfigured`: DLL-regels staan uit. App Control beoordeelt de DLL's. |
| Services | Geen handhaving (geen `RuleCollectionExtensions`). SYSTEM en de extensies blijven ongemoeid. |

Learn zegt: bestaat er voor een collectie geen regel, dan mag alles in die collectie draaien ([Understanding AppLocker rule behavior](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-applocker-rule-behavior)). Daarom staat er in elke collectie die aan staat minstens de regel voor beheerders, ook in Appx. Een lege collectie is dus nooit het gevolg van een fout.

## Vaste onderdelen (`platform`)

Een paar onderdelen van Azure Virtual Desktop, Microsoft Defender en Windows moeten starten, maar staan niet in de map Windows of zijn een packaged app. Gemeten bij de eerste aanmeldingen op een sessiehost (31 december 2026, image 2026.12.18):

| Onderdeel | Voor wie | Waarom |
| --- | --- | --- |
| `rdpstartuplauncher.exe` (`Microsoft RDInfra\StackSxS`) | Iedereen | Azure Virtual Desktop start het bij het aanmelden. |
| `DefenderSessionHelper.exe` (`ProgramData\Microsoft\Windows Defender\Platform`) | Iedereen | Defender beschermt het klembord in de sessie; draait onder het account van de aangemelde gebruiker. |
| `DefenderAiPlatformHost.exe` (zelfde map) | Iedereen | Onderdeel van Defender dat bij elke opstart onder LOCAL SERVICE start. |
| `Microsoft.AAD.BrokerPlugin` (packaged app) | Iedereen | Aanmelden met een werk- of schoolaccount (Web Account Manager), ook voor Office. |

Deze regels staan los van het examenprofiel; programma's op uitgever Microsoft en originele bestandsnaam, pakketten op uitgever en naam. De twee Defender-onderdelen start SYSTEM onder een ander account (de aangemelde gebruiker of LOCAL SERVICE) en AppLocker beoordeelt dat account. Een regel voor alleen SYSTEM (zoals in image 2026.12.19) liet ze daarom nooit toe, dus gelden ze voor iedereen: het zijn onderdelen van Defender zonder eigen venster, en de RISE-shell start voor een student alleen de programma's van het profiel. De generator weigert een platformregel met een jokerteken in uitgever, bestandsnaam of pakketnaam, een ander account dan `everyone` of `system`, en een regel die een hulpprogramma uit `toolRules` zou toestaan. Op dezelfde meting geweigerd en bewust niet toegestaan: `explorer.exe` (de RISE-shell is het bureaublad van een student), `MicrosoftWindows.Client.CBS` (Windows-onderdelen zoals zoeken en delen van de taakbalk), `wlrmdr.exe`, de hulpprogramma's van Office `opushutil.exe` en `actionsserver.exe`, en `Microsoft.AccountsControl` (accountkiezer; alleen toevoegen als aanmelden in Office het nodig blijkt te hebben). `cmd.exe` als SYSTEM werd ook geweigerd: dat past bij de eigen opstartcontrole van RISE, die precies die weigering verwacht.

## Hulpprogramma's die studenten niet mogen starten

`applocker.json` heeft 113 regels voor 111 bestanden. Elke regel heeft `origin` (de bron, een sleutel in `bronnen`) en `evidence` (hoe de naam is vastgesteld).

| `origin` | Regels | Wat |
| --- | --- | --- |
| `ontwerp` | 19 | De achttien van bijlage C: cmd, powershell, pwsh (met twee originele namen), powershell_ise, wscript, cscript, mshta, msiexec, reg, regedit, certutil, curl, ssh, mstsc, hh, schtasks, taskmgr en shutdown. |
| `review` | 34 | De namen uit de review van 22 december 2026: csc, vbc, jsc, ilasm, regasm, regsvcs, ieexec, msxsl, forfiles, pcalua, SyncAppvPublishingServer, bitsadmin, sc, explorer, mmc, notepad, write, wordpad, mspaint, msra, psr, osk, narrator, magnify, utilman, sethc, dxdiag, msinfo32, perfmon, resmon, runas, net, net1 en netsh. |
| `lolbas` | 49 | Programma's uit de map Windows met de categorie Execute, AWL Bypass of Compile in de [LOLBAS-lijst](https://lolbas-project.github.io/api/lolbas.json) (JSON gelezen op 22 december 2026, 251 vermeldingen; een tweede lezing op 25 december 2026, 254 vermeldingen, voor de veertien hieronder), voor zover ze niet al in een andere groep staan. Niet opgenomen: wat de WDAC-verbodslijst al weigert en wat Windows zelf in een gebruikerssessie start (conhost, rundll32, verclsid, runonce, SettingSyncHost, CustomShellHost, atbroker, query, reset, change). Toegevoegd op 25 december 2026 (categorie bij elke regel in `note`): `diantz`, `makecab` (ADS, Download, Execute), `fsutil` (Tamper, Execute), `ie4uinit`, `ngentask`, `pnputil`, `setres`, `stordiag`, `unregmp2`, `setupugc`, `dnscmd` en de OpenSSH-programma's `scp`, `sftp` en `ssh-keygen` (Execute). |
| `learn-bypass` | 11 | De aanbevolen blokkeerlijst van Microsoft ([Applications that can bypass App Control and how to block them](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/design/applications-that-can-bypass-appcontrol), door Learn bijgewerkt op 13 mei 2026, gelezen op 25 december 2026): `msbuild`, `wsl`, `wslconfig`, `bash`, `installutil` (staat in de XML van Microsoft, niet in de lijst erboven), `addinprocess`, `addinprocess32`, `addinutil`, `aspnet_compiler`, `infdefaultinstall` en `Microsoft.Workflow.Compiler`. De verbodsbasis van App Control (`block-list.json`) weigerde ze al (en de aanvalstest liet in de auditrondes van 25 december zien dat AppLocker `msbuild` en `wsl` toeliet): nu weigert ook AppLocker ze, dus twee lagen. Microsoft laat `msbuild.exe` op een ontwikkelmachine toe; een examen-VM bouwt niets. |

`evidence`:

- `gemeten` (104 regels): de originele bestandsnaam is met `Get-AppLockerFileInformation` gelezen op een Windows 11-werkplek (build 26300) of op de runner van GitHub (Windows Server 2025, build 26100), 22 december 2026; de nieuwe regels van 25 december 2026 op de werkplek (build 26300, zie `meting-werkplek-25dec` in `bronnen`). De uitgever is bij alle bestanden `O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US`. De runner bevestigde de afwijkende namen hieronder (behalve die van `pwsh.exe`, dat niet in de map Windows staat) en las `ieexec`, `mspaint`, `certoc` en `diskshadow` zelf, die op de werkplek ontbraken. `scp.exe`, `sftp.exe` en `ssh-keygen.exe` hebben, zoals `ssh.exe`, geen originele bestandsnaam maar het product `OPENSSH FOR WINDOWS`: de regel is dezelfde en de generator schrijft hem een keer.
- `afgeleid` (9 regels): het bestand stond op geen van beide machines (msxsl, write, wordpad, devtoolslauncher, winfile, en op 25 december diantz, setres en dnscmd) of de naam is een tweede variant (`PWSH.EXE`). De naam is die van het bestand zelf; waar Windows het bestand kent, heeft de regel ook `paths` als tweede vangnet. `msxsl.exe` is geen onderdeel van Windows en staat er alleen zodat geen applicatie zo kan heten. `pwsh.exe` staat niet in de map Windows, dus de zoektocht van de live toets vindt het niet. `diantz.exe` kan een kopie van `makecab.exe` zijn met de originele naam `MAKECAB.EXE`: die naam is al geweigerd.

**Controle voor de nieuwe uitzonderingen (25 december 2026): blokkeren ze iets wat een studentsessie of de agent nodig heeft?** De uitzonderingen gelden alleen voor de regel voor Everyone op `%WINDIR%\*`; SYSTEM valt onder de regel voor beheerders (alles), dus de Azure-agent, de handlers van de extensies, Run Command en de RISE-scripts als SYSTEM merken er niets van (**afgeleid** uit de regels van het beleid; dat deze processen als SYSTEM draaien, is voor de handlers **niet gemeten**). Wat een student start:

- **RISE zelf (gemeten in de code):** geen script of module van `image\payload` of `image\build\vm` start een van de 25 namen als student; alleen de aanvalstest start `msbuild`, `bash` en `wsl` bewust als aanvalspoging. Een toets (`Test-AppLockerPolicy.ps1`) controleert dat geen programma van een pakket (`startFiles` en `children` in `image\packs\*\pack.json`) een van de namen heeft en dat geen naam die de sessie nodig heeft (conhost, userinit, svchost, WerFault, rundll32 en andere) erbij staat.
- **Windows in een gebruikerssessie (gemeten op de werkplek, build 26300, alleen lezen):** van de 25 namen noemt alleen Active Setup (HKLM) er twee: `ie4uinit.exe -UserConfig` en `unregmp2.exe /FirstLogon` (en `/ShowWMP`). Dat zijn per-gebruiker eerste-aanmelding-taken voor Internet Explorer en Windows Media Player; een student heeft ze niet nodig en een geweigerde start geeft alleen een AppLocker-gebeurtenis 8004. **Niet gemeten:** of Active Setup bij de RISE-shell (zonder Verkenner) wordt uitgevoerd. Geen enkele van de 228 geplande taken (als gebruiker of als SYSTEM) en geen Run-sleutel van HKLM noemt een van de namen.
- **Niet gemeten op een VM met het image:** of een onderdeel van Windows of van Edge ze toch start als student (bijvoorbeeld `makecab.exe` of `fsutil.exe` via een ander programma). De AppLocker-gebeurtenissen 8004 van de enforced ronde laten dat zien; de volgende meting moet 8004 voor deze namen met `TargetUser` van een student tellen.

Afspraken:

- De regels staan op uitgever en originele bestandsnaam (`BinaryName`) en nooit op pad. Een kopie met een andere naam of op een andere plek heeft dezelfde originele bestandsnaam. Twee uitzonderingen: `pcalua.exe` heeft geen originele bestandsnaam (gemeten, leeg) en staat daarom op het pad, en `ssh.exe` heeft er ook geen (de regel staat op het product `OPENSSH FOR WINDOWS` en weigert alle programma's van OpenSSH voor Windows: `ssh`, `scp`, `sftp`, `ssh-keygen` en wat erbij hoort).
- Gemeten afwijkende originele namen: `narrator.exe` is `SR.EXE`, `magnify.exe` is `SCREENMAGNIFIER.EXE`, `utilman.exe` is `UTILMAN2.EXE`, `msinfo32.exe` is `MSINFO.DLL`, `mavinject.exe` is `MAVINJECT64.EXE` (System32) en `MAVINJECT32.EXE` (SysWOW64), `register-cimprovider.exe` is `REGISTER-CIMPROVIDER2.EXE`, `provlaunch.exe` is `PROVLAUNCH` (zonder extensie), `rasautou.exe` is `RASDLUI.EXE`, `wlrmdr.exe` is `WLRMNDR.EXE` en `pwsh.exe` is `PWSH.DLL`.
- Wat SYSTEM, de beheerders of de RISE-scripts nodig hebben, staat er niet in. De uitzonderingen gelden alleen voor de regel voor Everyone; de regel voor beheerders staat alles toe. Programma's die een studentsessie zelf nodig heeft (conhost, dllhost, taskhostw, RuntimeBroker, ctfmon, sihost, userinit, rdpclip, fontdrvhost, WerFault, rundll32 en andere) staan er niet in; een toets (`Test-AppLockerPolicy.ps1`) bewaakt dat.
- `csc.exe`, `vbc.exe` en `jsc.exe` staan hier en niet in de WDAC-verbodslijst (`policy\appcontrol\block-list.json`): de build en de aanvalstest gebruiken ze als SYSTEM. `Get-RiseAppControlBlockList` weigert ze in die lijst.
- Een applicatie van het profiel kan niet heten als een van deze programma's: de generator weigert dat. Een examen dat Kladblok (`notepad.exe`) of Verkenner van Windows nodig heeft, kan ze dus niet als applicatie kiezen.
- `osk.exe`, `narrator.exe`, `magnify.exe`, `utilman.exe` en `sethc.exe` hebben `toegankelijkheid: true`. Standaard zijn ze geweigerd. Een profiel kan `osk`, `narrator` en `magnifier` aanzetten (zie 'Toegankelijkheid' hieronder); `utilman.exe` en `sethc.exe` blijven altijd geweigerd.

## Toegankelijkheid: een instelling van het profiel (25 december 2026)

De blokkade van `osk.exe`, `narrator.exe` en `magnify.exe` is geen vaste keuze meer maar een instelling. **Standaard staan ze allemaal uit** (AppLocker weigert ze); een examen dat ze voor een kandidaat nodig heeft, zet ze aan.

**Ontwerp.**

| Onderdeel | Wat |
| --- | --- |
| Profiel (`profile.schema.json`) | optioneel veld `accessibility`: een object met `magnifier`, `narrator` en `osk` (elk boolean). `true` zet aan, `false` of een ontbrekende naam laat uit. Een andere naam (`utilman`, `sethc`) is een fout (`accessibility-unknown`), een waarde die geen boolean is ook (`accessibility-value`). |
| Plafond (`ceiling.schema.json`, `policy\ceiling.json`) | optionele lijst `accessibility`: welke van de drie een profiel mag aanzetten. Zonder de lijst mag er geen. De build schrijft hem uit `accessibility.allowed` van de configuratie (`image-config.schema.json`); `Build-Policy.ps1` zet de eigenschap alleen als de lijst niet leeg is. `true` buiten het plafond is `accessibility-outside-ceiling`; `utilman` en `sethc` kunnen er niet in. |
| Gegevens (`applocker.json`) | `osk.exe`, `narrator.exe` en `magnify.exe` hebben `accessibilityId` (`osk`, `narrator`, `magnifier`); `utilman.exe` en `sethc.exe` hebben `toegankelijkheid: true` maar geen id. Een toets houdt de id's gelijk aan die in de drie schema's en in `RiseVm.psm1`. |
| Generator | `Get-RiseAppLockerXml -Accessibility <id's>` laat de uitzondering op `OSK.EXE`, `SR.EXE` of `SCREENMAGNIFIER.EXE` weg voor de genoemde hulpmiddelen. Alles anders blijft hetzelfde; een onbekend id is een fout. `apply-profile.ps1` geeft `accessibility` van het profiel door (de uitvoer noemt `toegankelijkheid <id's>`). |
| Balk (`RiseShell.exe`, 31 december 2026) | een knop voor elk hulpmiddel dat aan staat (Vergrootglas, Verteller, Schermtoetsenbord), na de applicaties: een vast pad in `System32`, zonder argumenten. Deze drie vragen `uiAccess` en starten daarom met ShellExecute (CreateProcess geeft fout 740). ShellExecute leest de koppeling van `.exe` ook uit `HKCU`: staat daar een eigen sleutel `.exe` of `exefile`, dan start de balk het hulpmiddel niet en meldt hij dat. |
| Probe | check `accessibilityMatches` (reden `accessibility-differs`): `Get-RiseAppLockerAccessibility` leest de uitzonderingen in het **effectieve** beleid; de hulpmiddelen zonder uitzondering zijn precies die waar het profiel `true` bij zet en `utilman.exe` en `sethc.exe` hebben er nog een. |
| Aanvalstest | `acc-osk`, `acc-magnify` en `acc-narrator` (sinds PR 1 informatief) krijgen een oordeel zodra het profiel de naam noemt: aan = moet starten, uit = moet geblokkeerd zijn. Voor de test-VM zet `postBuild.accessibility` (met `accessibility.allowed`) het testprofiel; zonder die sleutel blijven ze informatief. |

**Wat App Control (WDAC) moet toestaan.** Niets extra's volgens de huidige beleidsbestanden: `osk.exe`, `narrator.exe` en `magnify.exe` zijn door Microsoft ondertekende bestanden in `System32` en de verbodsbasis noemt ze niet (`block-list.json`). In de toegestane lijst vallen ze onder de Windows-regels. **NIET GEMETEN op een VM met handhaving**: of dat zo is, en of hun hulpprocessen (Narrator start onder meer eigen hulpprogramma's, het vergrootglas laadt eigen onderdelen) ook slagen, toont de gehandhaafde ronde (App Control 3077 voor deze namen is dan een afwijking van de verwachting).

**Risico's per hulpmiddel (afgeleid; niet op een VM gemeten).**

| Hulpmiddel | Wat het kan | Reden voor zorg | Gevolg bij aanzetten |
| --- | --- | --- | --- |
| Schermtoetsenbord (`osk.exe`) | tekst invoeren in het venster dat focus heeft, ook in vensters die geen fysiek toetsenbord accepteren | het kan, net als Narrator Home, andere programma's of koppelingen openen (zijn opties en hulp verwijzen naar Windows-onderdelen); welke precies is **niet gemeten** | een programma dat de student niet mocht starten, geeft een AppLocker-gebeurtenis 8004 en geen venster; een koppeling naar een website volgt het beleid van Edge (lijst van sites) |
| Narrator (`narrator.exe`) | schermlezer; leest voor wat op het scherm staat, ook de tekst van de examenopgave | Narrator Home en de Narrator-gids kunnen andere programma's of koppelingen openen (webinhoud via de standaardbrowser, instellingen) | Edge staat op een lijst van sites (beleid) en de Instellingen zijn een packaged app zonder regel; **niet gemeten** welke koppelingen Narrator probeert te openen en wat daarvan door AppLocker, App Control en de firewall wordt tegengehouden |
| Vergrootglas (`magnify.exe`) | vergroot het scherm | het kleinste risico: geen invoer; zijn instellingen openen in de Instellingen-app | de Instellingen-app is een packaged app: geweigerd zonder regel (afgeleid) |
| `utilman.exe`, `sethc.exe` | Hulpprogramma's voor toegankelijkheid op het aanmeldscherm en Plaktoetsen (vijf keer Shift) | beide zijn de klassieke vervanger-op-het-aanmeldscherm-aanval (een bestandsvervanging start een opdrachtregel als SYSTEM) | blijven altijd geweigerd (buiten het plafond); een student mist Plaktoetsen. Beide draaien op het aanmeldscherm als SYSTEM en vallen onder de regel voor beheerders (afgeleid) |

**Gemeten (Test-AppLockerPolicy, werkplek build 26300, 25 december 2026).** Met het echte AppLocker van Windows (offline, `-User` Users): zonder `-Accessibility` geeft het beleid voor `osk.exe`, `narrator.exe`, `magnify.exe`, `utilman.exe` en `sethc.exe` `DeniedByDefault`; met `osk` alleen `osk.exe` `Allowed` (regel 'Standaardregel: alle bestanden in de map Windows'); met alle drie de drie `Allowed`; `utilman.exe`, `sethc.exe` en `cmd.exe` blijven `DeniedByDefault`; voor beheerders is alles `Allowed`. Een toets (`Test-AppLockerPolicy.ps1`) doet dat bij elke run waar AppLocker aanwezig is. **Gemeten op een VM met het image** (run 52470506762, gehandhaafd; het testprofiel zet alleen `magnifier` aan): `acc-osk` en `acc-narrator` zijn geblokkeerd door AppLocker (`create:1260`, gebeurtenis 8004) en `acc-magnify` kwam door AppLocker (8002), maar de launcher kon het niet starten (`create:740`, net als op de runner). **NIET GEMETEN:** het gedrag van de hulpmiddelen in een AVD-sessie (RemoteApp of desktop), of de knop op de balk ze daar start (de aanvalstest draait in sessie 0 en start met CreateProcess), of de verteller geluid geeft (de host pool moet dan `audiomode:i:0` hebben) en wat Narrator en het schermtoetsenbord zelf starten.

## Mappen onder Windows waarin gebruikers kunnen schrijven

De regel `%WINDIR%\*` staat ook programma's toe uit submappen waarin gewone gebruikers bestanden kunnen maken. Code die App Control al vertrouwt (een hash- of uitgeversregel, ook de aanvulling van een pakket, geldt waar het bestand ook staat) kan naar zo'n map worden gekopieerd en daar draaien, ook als het profiel die applicatie niet koos. Het oorspronkelijke pad in `Program Files` wordt wel geweigerd. Learn waarschuwt hier zelf voor: bij een padregel moet je zorgen dat er onder het pad geen submappen zijn die niet-beheerders kunnen beschrijven ([Understanding the path rule condition in AppLocker](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-the-path-rule-condition-in-applocker), gelezen 22 december 2026).

Daarom heeft de regel voor de map Windows uitzonderingen op pad voor 17 mappen (`windowsFolder.pathExceptions`). Een uitzondering `%WINDIR%\X\*` dekt ook alles onder `X`. Elke map heeft `evidence` en `source`. Gemeten is op twee plaatsen: een Windows 11-werkplek (build 26300, alleen lezen, zonder verhoging) en de runner van GitHub (Windows Server 2025, build 26100, verhoogd), allebei op 22 december 2026, met `Get-RiseWritableWindowsFolders`.

| Map (onder `%WINDIR%`) | Gemeten op | Rechten voor gewone gebruikers | Overige bron |
| --- | --- | --- | --- |
| `Temp` | runner | Users: Full Control | Learn, [Understanding AppLocker default rules](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-applocker-default-rules) (bijgewerkt 24 februari 2025): Users hebben in `Temp` Create Files/Write Data en Create Folders/Append Data |
| `Tasks` | werkplek, runner | Authenticated Users: Create Files | derde |
| `tracing` | werkplek, runner | Users: Create Files en Append Data | derde |
| `Registration\CRMLog` | werkplek, runner | Users: Create Files | derde |
| `System32\Tasks` | werkplek, runner | Authenticated Users: Write | derde |
| `System32\Tasks_Migrated` | werkplek | Authenticated Users: Write | derde |
| `SysWOW64\Tasks` | werkplek, runner | Authenticated Users: Write | derde |
| `System32\spool\drivers\color` | werkplek, runner | Users: Create Files | derde |
| `debug\WIA` | werkplek | Authenticated Users: Modify | review |
| `System32\Microsoft\Crypto\RSA\MachineKeys` | werkplek, runner | Everyone: Write | derde |
| `SysWOW64\Microsoft\Crypto\RSA\MachineKeys` | werkplek | Everyone: Write | |
| `System32\spool\PRINTERS` | runner | Users: Create Files en Append Data | derde, review |
| `System32\spool\SERVERS` | runner | Users: Create Files en Append Data | derde |
| `System32\Com\dmp` | runner | Users: Create Files en Append Data | derde, review |
| `SysWOW64\Com\dmp` | runner | Users: Create Files en Append Data | derde |
| `System32\FxsTmp`, `SysWOW64\FxsTmp` | niet gemeten (de map bestaat op geen van beide machines) | | derde |

De derde is de lijst [UltimateAppLockerByPassList](https://github.com/api0cradle/UltimateAppLockerByPassList/blob/master/Generic-AppLockerbypasses.md) ("from W10 1803", geen bron van Microsoft). `evidence` is `gemeten` voor 15 mappen en `derde` voor de twee `FxsTmp`-mappen. Een map die niet bestaat, doet geen kwaad.

- `Get-RiseWritableWindowsFolders` leest alleen ACL's. Een map telt als beschrijfbaar als Users, Authenticated Users, Everyone of INTERACTIVE het recht heeft om bestanden of mappen te maken (`CreateFiles` of `AppendData`, dus ook `Write`, `Modify` en `FullControl`) in een toegangsregel die voor de map zelf geldt, en een verbodsregel voor dezelfde groep dat recht niet weghaalt. Een regel met `InheritOnly` telt niet voor de map zelf; de mappen eronder krijgen hem wel. Een koppelpunt (junction) wordt niet gevolgd. De functie werkt ook in een 32-bits proces op 64-bits Windows: `System32` gaat dan via `SysNative`.
- Op de werkplek is ook `%WINDIR%\CCM\Logs` beschrijfbaar (de Configuration Manager-client). Die map is niet opgenomen: ze hoort bij die machine en niet bij het image.
- De map Windows zelf (`C:\Windows`) is niet beschrijfbaar voor gewone gebruikers: de scan begint daar en meldt haar niet. `Get-RiseWritableWindowsFolders` meldt ook mappen op alle niveaus eronder, tot in `WinSxS`; daar vond de scan niets.
- `C:\Windows\Temp` komt bij een scan zonder verhoging niet naar voren, omdat de ACL daar niet te lezen is. De scan op de runner is verhoogd.
- De generator weigert een applicatie van het profiel in een van deze mappen of met het pad van een hulpprogramma zonder originele bestandsnaam: een toestemmingsregel voor zo'n pad zou de uitzondering omzeilen.
- Alleen een vaste lijst is niet genoeg: software op het image kan een nieuwe beschrijfbare map onder Windows maken. Op de runner staan er bijvoorbeeld mappen van de updaters van Google en Mozilla onder `System32\Tasks`. Daarom scant `Build-Policy.ps1 -Apply` de map Windows op de build-VM en zet elke beschrijfbare map die nog geen uitzondering is in de gekopieerde `applocker.json` (`source` `meting-bouw`, zie `image\build\vm\README.md`). De live toets `Live-AppLocker-Windows.ps1` scant de map Windows op de runner en faalt bij een beschrijfbare map die geen uitzondering is. Wat daarna ontstaat (eerste start, extensies), dekt dit niet (open punt 3).

## Uitzonderingen en overlap

Een uitzondering op een toestemmingsregel geldt alleen voor die ene regel. Een andere toestemmingsregel voor Everyone die hetzelfde programma noemt, laat het toch starten. Daarom:

- Het beleid van RISE heeft maar één regel voor Everyone met uitzonderingen: die voor de map Windows. De andere regels (applicaties van het profiel, de RISE-shell) hebben er geen, en een toets controleert dat.
- `Get-RiseAppLockerXml` weigert een applicatie op uitgever en bestandsnaam die ook een hulpprogramma toestaat (zelfde bestandsnaam of een product van een hulpprogramma, ook met een `*`), een uitgever `*` en een jokerteken in de bestandsnaam.
- Wat niet offline te toetsen is: een applicatie met een **hash** die gelijk is aan die van een hulpprogramma. De generator kent de hash van de hulpprogramma's niet en vergelijkt dus niet. Dat vraagt dat het profiel alleen applicaties noemt die een pakket levert (open punt 7).
- Gemeten met `Test-AppLockerPolicy` (alleen lezen): een kopie van `cmd.exe` in een map die een extra toestemmingsregel voor Everyone dekt, krijgt `Allowed`; de originelen in `System32` blijven `DeniedByDefault`. De toets `Test-AppLockerPolicy.ps1` laat dat zien.
- `%PROGRAMFILES%\*` dekt op 64-bits Windows zowel `C:\Program Files` als `C:\Program Files (x86)` (beide `Allowed`) en niets in `C:\Windows` (`DeniedByDefault`). Gemeten op de werkplek en op de runner.

## Afwijking van de opdracht: uitzonderingen in plaats van Deny-regels

De opdracht noemde Deny-regels voor de studentengroep. De standaardvorm is een toestemmingsregel met uitzonderingen. De reden staat in Learn: een verbod wint in alle gevallen van een toestemming, en Learn raadt toestemmingsregels met uitzonderingen aan (zelfde pagina als hierboven). Een Deny-regel voor Everyone of Users zou ook de beheerders treffen: een beheerder is lid van die groepen. Het ontwerp wil dat beheerders (de engine, de extensies, Run Command) ongemoeid blijven.

- Effect voor een student: gemeten met `Test-AppLockerPolicy -User Everyone`. `cmd.exe`, `powershell.exe`, `reg.exe` en `ssh.exe` krijgen `DeniedByDefault`, een gewoon programma uit Windows (`whoami.exe`) `Allowed`.
- De vorm `deny` bestaat ook: zet `toolRules.mode` op `deny` en geef een studentengroep (`studentGroupSid` of `-StudentGroupSid`). De module weigert Everyone, Users, Authenticated Users en Administrators. Gebruik die vorm alleen met een groep zonder beheerders.

## De service Application Identity

AppLocker handhaaft alleen als de service Application Identity (`appidsvc`) draait. Het is een beschermde service: `Set-Service` faalt. `Set-RiseAppLockerPolicy` zet hem daarom op automatisch met `sc.exe config appidsvc start= auto`. De plan-modus noemt dit als eigen stap (`appid-auto`). De service wordt niet gestart: de herstart na de eerste start doet dat.

De stappen van `Set-RiseAppLockerPolicy -Apply`, in deze volgorde:

1. `validate-policy`: `Test-AppLockerPolicy -XmlPolicy <bestand>`. De cmdlet leest en controleert het beleid en geeft een fout bij ongeldige XML. Het .NET-type van AppLocker is niet nodig: na `Import-Module` is dat type niet op elke machine al geladen.
2. `appid-auto`: `sc.exe config appidsvc start= auto`.
3. `set-policy`: `Set-AppLockerPolicy -XmlPolicy <bestand>`.
4. `local-policy`: het lokale beleid teruglezen en de vingerafdruk vergelijken.

De service gaat eerst. Een mislukking daarna laat een beleid achter dat nog niet handhaaft, nooit andersom. De vingerafdruk is een SHA-256 over de collecties en regels, zonder naam, beschrijving en ID. AppLocker mag de opmaak en de namen veranderen.

## Tests

| Bestand | Wat |
| --- | --- |
| `image\tests\Test-AppLockerPolicy.ps1` | De XML, de regels per collectie, geen pad-regel voor de hulpprogramma's, de vormen `exceptions` en `deny`, foute invoer, determinisme, de gegevens (bron en bewijsstatus, de lijsten uit de review en de lijst van Microsoft en LOLBAS van 25 december 2026, en dat geen programma van een pakket erbij staat), de weigeringen van de generator en de overlap, `-Accessibility` (id's, uitzonderingen, vingerafdruk, foute id's, de vorm `deny`) en `Get-RiseAppLockerAccessibility`. Waar de module AppLocker aanwezig is, vraagt een kindproces aan `Test-AppLockerPolicy` wat een student wel en niet start: kopieën van programma's, de originelen, scripts, de programma's voor de sessie, de hulpmiddelen voor toegankelijkheid met en zonder de instelling, een proefmap die Windows nabootst (de macro's `%WINDIR%` en `%SYSTEM32%` wijzen naar de proefmap) en `%PROGRAMFILES%\*`. Er wordt geen beleid gezet. Ook de scan van `Get-RiseWritableWindowsFolders` op mappen met een eigen ACL. |
| `image\tests\AppLockerEvalHelpers.ps1` | Hulpfuncties voor de toetsen en de live toetsen: het kindproces met 64-bits Windows PowerShell voor `Test-AppLockerPolicy` en `Get-AppLockerFileInformation`, en een proefmap. |
| `image\tests\Test-RiseAppControl.vm.ps1` | De module in Windows PowerShell 5.1: plan-modus, de stappen met een vervangende runner, de staat, de uitzonderingen op pad en de scan van ACL's. |
| `image\tests\live\Live-AppControl-AppLocker.vm.ps1` | Alleen op de runner van GitHub, in Windows PowerShell 5.1: zet het beleid in **auditmodus**, leest het terug en maakt het leeg. Nooit lokaal. |
| `image\tests\live\Live-AppLocker-Student.ps1` | Alleen op de runner: een tijdelijk lokaal studentenaccount, offline geëvalueerd met `Test-AppLockerPolicy -User`, en `%PROGRAMFILES%\*`. |
| `image\tests\live\Live-AppLocker-Windows.ps1` | Alleen op de runner: een volledige scan van de map Windows, de hulpprogramma's uit `applocker.json` met hun originele namen, en een kopie van een toegestaan programma in elke beschrijfbare map (gemaakt en weer verwijderd). |

## Gemeten op de runner

De live toets `Live-AppControl-AppLocker.vm.ps1` zet het beleid in auditmodus, leest het terug en maakt het leeg. Gemeten op de runner van GitHub: Windows Server 2025 Datacenter, build 26100, 21 december 2026, Windows PowerShell 5.1 en AppLocker-module 2.0.0.0.

- `Set-RiseAppLockerPolicy -Apply` slaagde. `Get-AppLockerPolicy -Local -Xml` en het effectieve beleid hebben daarna dezelfde vingerafdruk als het gezette beleid.
- De service Application Identity ging met `sc.exe config appidsvc start= auto` op `Automatic`. Hij bleef `Stopped`, zoals bedoeld.
- `Set-AppLockerPolicy -XmlPolicy` met `<AppLockerPolicy Version="1" />` maakte het beleid weer leeg.
- In PowerShell 7 laadt `Import-Module AppLocker` de module in een compatibiliteitssessie van Windows PowerShell. Het .NET-type van AppLocker is daar en na `Import-Module` in Windows PowerShell niet altijd geladen. De module gebruikt daarom alleen cmdlets.

### De map Windows (22 december 2026)

Gemeten met de live toetsen `Live-AppLocker-Windows.ps1` en `Live-AppLocker-Student.ps1`, op dezelfde runner (Windows Server 2025, build 26100, verhoogd, PowerShell 7.6).

- **Scan.** `Get-RiseWritableWindowsFolders` las 41281 mappen onder `C:\Windows` in 56 seconden (6 niet te lezen) en vond er 20 waarin Users, Authenticated Users, Everyone of INTERACTIVE kunnen schrijven. Alle 20 vallen onder een uitzondering in `applocker.json`. Naast de mappen uit de tabel zijn dat submappen van `System32\Tasks` (`GoogleSystem`, `GoogleSystem\GoogleUpdater`, `Microsoft\Windows\RemoteApp and Desktop Connections Update`, `Microsoft\Windows\SyncCenter` met alleen Append Data, `Mozilla`) en van `SysWOW64\Tasks` (`Microsoft\Windows\PLA\System` met Everyone: Create Files, `RemoteApp and Desktop Connections Update` en `SyncCenter`). De submappen van Google en Mozilla komen van software op het image van de runner.
- **Een kopie in elke beschrijfbare map.** De toets kopieerde `whoami.exe` naar elk van die 20 mappen en vroeg `Test-AppLockerPolicy` (BUILTIN\Users, offline) wat er gebeurt. Voor een student: `DeniedByDefault` in alle 20. Zonder de uitzonderingen op pad (een beleid zonder `pathExceptions`): `Allowed` in alle 20. Voor beheerders: `Allowed`. Een nieuwe map onder Windows die geen uitzondering is, en het origineel in `System32`: `Allowed`. De kopieën zijn weer verwijderd.
- **Hulpprogramma's.** De zoektocht naar de 86 bestandsnamen onder `C:\Windows` (7 seconden) vond 381 programma's (bestanden die met `MZ` beginnen) en 116 andere bestanden met zo'n naam: verschildelta's in de submap `r` van WinSxS en de bestanden van `msra.exe` in WinSxS (Remote Assistance is op de runner niet geïnstalleerd). Alle 381 programma's zijn voor een student geweigerd, ook die in `WinSxS`. Voor elk hulpprogramma dat als programma op de runner staat, noemt minstens een kopie de originele naam uit `applocker.json`. Niet als programma aanwezig op de runner: `pwsh.exe` (staat niet in Windows), `msxsl.exe`, `write.exe`, `wordpad.exe`, `devtoolslauncher.exe`, `winfile.exe` en `msra.exe`.
- **WinSxS.** De kopie van `pcalua.exe` in een componentmap van WinSxS (en in de submap `r`) heeft net als het origineel in `System32` geen originele bestandsnaam. De uitzondering op uitgever helpt dan niet. Daarom heeft `pcalua.exe` ook het pad `%WINDIR%\WinSxS\*\pcalua.exe`. Dat het zonder dat pad niet was geweigerd, is afgeleid (de uitzondering stond alleen op `System32`) en op de runner niet los gemeten.
- **`ssh.exe`.** De drie kopieën (in `System32\OpenSSH` en twee in WinSxS) hebben geen originele naam maar het product `OPENSSH FOR WINDOWS`; de regel op product dekt ze.
- **De wildcard in een pad.** `Test-AppLockerPolicy` (offline): `<map>\WinSxS\*\pcalua.exe` dekt `WinSxS\a\pcalua.exe` en `WinSxS\a\b\pcalua.exe`, niet `WinSxS\pcalua.exe` en niet `WinSxS\a\xpcalua.exe`.

## Open punten

1. **Beheerders zonder verhoging.** AppLocker behandelt een beheerder die niet verhoogd draait als gewone gebruiker (UAC). Voor zo'n proces geldt dan de regel voor Everyone. Het ontwerp gaat uit van SYSTEM en verhoogde processen; dit is niet gemeten.
2. **Packaged apps van Windows zelf.** Voor studenten staan er alleen regels voor de platformpakketten en de apps van het profiel. Andere onderdelen van Windows die als packaged app draaien, worden geweigerd. Bij de eerste aanmeldingen op een sessiehost (31 december 2026) waren dat `Microsoft.AAD.BrokerPlugin` (nu een platformregel), `Microsoft.AccountsControl` en `MicrosoftWindows.Client.CBS` (bewust niet toegestaan). Of Office onder de shell zonder accountkiezer kan aanmelden, en hoe de invoerlaag zich gedraagt, is nog niet gemeten.
3. **Beschrijfbare mappen die later ontstaan.** De uitzonderingen op pad dekken de mappen uit `applocker.json` en wat de scan van de bouw vond. Een map onder Windows die daarna ontstaat (eerste start, een extensie, een stap na de lockdown) is geen uitzondering. Dat gat is niet gedicht: er is geen controle na de eerste start. Padregels zijn bovendien een bekende zwakte; App Control (de eerste laag) weigert nog steeds wat het niet vertrouwt. Niet onderzocht: de omwegen die de lijst van de derde noemt buiten beschrijfbare mappen (alternate data streams, harde koppelingen, de beschrijfbare `AppCache.dat`-bestanden onder `System32\AppLocker`).
4. **Andere Windows-builds.** De vingerafdruk bleef gelijk na het teruglezen op de runner (Windows Server 2025, build 26100) en op de VM met het image (Windows 11, build 26200.10251): daar was de probe-check `appLockerRulesMatch` waar en had het effectieve beleid Appx 1, Exe 5 (8 met het Office-pakket), Msi 1 en Script 1 regels [GEMETEN run 52459684480 en 52470506762]; de platformregels van 31 december 2026 komen daar nog bij. Op nog een andere build is het niet gemeten. Wijkt het af, dan faalt `Set-RiseAppLockerPolicy -Apply` met een duidelijke melding. De originele namen en de beschrijfbare mappen zijn gemeten op build 26300 (werkplek) en 26100 (runner); de beschrijfbare mappen onder Windows op de multi-session-image van de VM zijn niet gemeten (alleen de platformpaden, zie `image/payload/README.md`).
5. **Kindprocessen.** `-Apps` moet de kindprocessen van de pakketten noemen. De module kan ze niet raden.
6. **Toegankelijkheid en geblokkeerde Windows-programma's.** De review noemt `osk.exe`, `narrator.exe`, `magnify.exe`, `utilman.exe` en `sethc.exe`. Sinds 25 december 2026 zijn `osk`, `narrator` en `magnifier` een instelling van het profiel (standaard uit, zie 'Toegankelijkheid'); `utilman.exe` en `sethc.exe` blijven altijd geweigerd. Of de eigenaar de hulpmiddelen voor een examen wil toestaan en welke, is een besluit per examen; het ontwerp en de risico's staan hierboven. Hetzelfde geldt voor `dfsvc.exe` (ClickOnce), `explorer.exe` en `notepad.exe`: een examen dat die van Windows nodig heeft, kan ze niet als applicatie kiezen. Niet in de lijst, bewust: `rundll32.exe` en de programma's die een studentsessie zelf start (zie hierboven). Of de lijst een sessie van een student echt laat opstarten, is alleen op een VM met handhaving te meten.
7. **Een applicatie met dezelfde hash als een hulpprogramma.** De generator vergelijkt alleen uitgever, productnaam, bestandsnaam en pad. Een applicatie met een `Hash` die gelijk is aan die van een hulpprogramma wordt niet herkend: die hash is offline niet te vergelijken.
8. **Wat AppLocker offline niet zegt.** `Test-AppLockerPolicy -User` evalueert de regels voor een gebruiker zonder aanmelding: een echt lokaal account (in Users) en de groepen werken, SYSTEM krijgt `AllowedByDefault` en een onbekende gebruiker geeft een fout. Handhaving zelf, de service Application Identity en het echte token van een sessie zijn niet te meten zonder beleid te zetten.
9. **Niet gemeten.** `FxsTmp` (twee mappen, alleen van de derde), de submappen van `System32\Tasks` die niet op de runner of werkplek bestaan, en de uitkomst van een student die een kopie echt start.
