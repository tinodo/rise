# AppLocker: regels voor de studenten

Applicatiecontrole (App Control for Business) is de harde grens van het image voor iedereen. AppLocker is de tweede laag, alleen voor studenten (besluit 3 en bijlage C van het ontwerp). Het beleid wordt bij de eerste start van de VM gebouwd uit het examenprofiel: alleen de applicaties van het profiel krijgen een toestemmingsregel.

## Bestanden

| Bestand | Wat het is |
| --- | --- |
| `applocker.json` | Vaste gegevens: de SID's, de standaardregel voor de map Windows met de mappen waarin gebruikers kunnen schrijven (uitzonderingen op pad), de hulpprogramma's die studenten niet mogen starten (uitgever, originele bestandsnaam, productnaam, bron en bewijsstatus), de vorm van het verbod en de lijst met bronnen (`bronnen`). |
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
- De uitvoer is vast: dezelfde invoer geeft dezelfde XML. De regel-ID's komen uit een naam.

## Wat het beleid doet

| Collectie | Regels |
| --- | --- |
| Exe | Everyone mag de map Windows (`%WINDIR%\*`), met als uitzondering de hulpprogramma's uit `applocker.json` (op uitgever en originele bestandsnaam) en de mappen onder Windows waarin gebruikers kunnen schrijven (op pad). Beheerders mogen alles. Daarna één regel per applicatie van het profiel en één voor de RISE-shell (hash). De standaardregel voor `Program Files` ontbreekt. |
| Script | Alleen beheerders. Voor studenten is er geen toestemmingsregel. |
| Msi (Windows Installer) | Alleen beheerders. |
| Appx (packaged apps) | Beheerders mogen alles. Voor Everyone alleen de packaged apps van het profiel. |
| Dll | `NotConfigured`: DLL-regels staan uit. App Control beoordeelt de DLL's. |
| Services | Geen handhaving (geen `RuleCollectionExtensions`). SYSTEM en de extensies blijven ongemoeid. |

Learn zegt: bestaat er voor een collectie geen regel, dan mag alles in die collectie draaien ([Understanding AppLocker rule behavior](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-applocker-rule-behavior)). Daarom staat er in elke collectie die aan staat minstens de regel voor beheerders, ook in Appx. Een lege collectie is dus nooit het gevolg van een fout.

## Hulpprogramma's die studenten niet mogen starten

`applocker.json` heeft 88 regels voor 86 bestanden. Elke regel heeft `origin` (de bron, een sleutel in `bronnen`) en `evidence` (hoe de naam is vastgesteld).

| `origin` | Regels | Wat |
| --- | --- | --- |
| `ontwerp` | 19 | De achttien van bijlage C: cmd, powershell, pwsh (met twee originele namen), powershell_ise, wscript, cscript, mshta, msiexec, reg, regedit, certutil, curl, ssh, mstsc, hh, schtasks, taskmgr en shutdown. |
| `review` | 34 | De namen uit de review van 22 december 2026: csc, vbc, jsc, ilasm, regasm, regsvcs, ieexec, msxsl, forfiles, pcalua, SyncAppvPublishingServer, bitsadmin, sc, explorer, mmc, notepad, write, wordpad, mspaint, msra, psr, osk, narrator, magnify, utilman, sethc, dxdiag, msinfo32, perfmon, resmon, runas, net, net1 en netsh. |
| `lolbas` | 35 | Programma's uit de map Windows met de categorie Execute, AWL Bypass of Compile in de [LOLBAS-lijst](https://lolbas-project.github.io/api/lolbas.json) (JSON gelezen op 22 december 2026, 251 vermeldingen), voor zover ze niet al in een andere groep staan. Niet opgenomen: wat de WDAC-verbodslijst al weigert en wat Windows zelf in een gebruikerssessie start (conhost, rundll32, verclsid, runonce, SettingSyncHost, CustomShellHost, atbroker, query, reset, change). |

`evidence`:

- `gemeten` (78 regels): de originele bestandsnaam is met `Get-AppLockerFileInformation` gelezen op een Windows 11-werkplek (build 26300). De uitgever is bij alle bestanden `O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US`.
- `afgeleid` (10 regels): het bestand stond niet op die machine (ieexec, msxsl, write, wordpad, mspaint, certoc, devtoolslauncher, diskshadow, winfile) of de naam is een tweede variant (`PWSH.EXE`). De naam is die van het bestand zelf; waar Windows het bestand kent, heeft de regel ook `paths` als tweede vangnet. `msxsl.exe` is geen onderdeel van Windows en staat er alleen zodat geen applicatie zo kan heten.

Afspraken:

- De regels staan op uitgever en originele bestandsnaam (`BinaryName`) en nooit op pad. Een kopie met een andere naam of op een andere plek heeft dezelfde originele bestandsnaam. Twee uitzonderingen: `pcalua.exe` heeft geen originele bestandsnaam (gemeten, leeg) en staat daarom op het pad, en `ssh.exe` heeft er ook geen (de regel staat op het product `OPENSSH FOR WINDOWS` en weigert alle programma's van OpenSSH voor Windows).
- Gemeten afwijkende originele namen: `narrator.exe` is `SR.EXE`, `magnify.exe` is `SCREENMAGNIFIER.EXE`, `utilman.exe` is `UTILMAN2.EXE`, `msinfo32.exe` is `MSINFO.DLL`, `mavinject.exe` is `MAVINJECT64.EXE` (System32) en `MAVINJECT32.EXE` (SysWOW64), `register-cimprovider.exe` is `REGISTER-CIMPROVIDER2.EXE`, `provlaunch.exe` is `PROVLAUNCH` (zonder extensie), `rasautou.exe` is `RASDLUI.EXE`, `wlrmdr.exe` is `WLRMNDR.EXE` en `pwsh.exe` is `PWSH.DLL`.
- Wat SYSTEM, de beheerders of de RISE-scripts nodig hebben, staat er niet in. De uitzonderingen gelden alleen voor de regel voor Everyone; de regel voor beheerders staat alles toe. Programma's die een studentsessie zelf nodig heeft (conhost, dllhost, taskhostw, RuntimeBroker, ctfmon, sihost, userinit, rdpclip, fontdrvhost, WerFault, rundll32 en andere) staan er niet in; een toets (`Test-AppLockerPolicy.ps1`) bewaakt dat.
- `csc.exe`, `vbc.exe` en `jsc.exe` staan hier en niet in de WDAC-verbodslijst (`policy\appcontrol\block-list.json`): de build en de aanvalstest gebruiken ze als SYSTEM. `Get-RiseAppControlBlockList` weigert ze in die lijst.
- Een applicatie van het profiel kan niet heten als een van deze programma's: de generator weigert dat. Een examen dat Kladblok (`notepad.exe`) of Verkenner van Windows nodig heeft, kan ze dus niet als applicatie kiezen.
- `osk.exe`, `narrator.exe`, `magnify.exe`, `utilman.exe` en `sethc.exe` hebben `toegankelijkheid: true`. Ze zijn geblokkeerd omdat de review ze noemt. Een kandidaat die ze nodig heeft, kan ze daardoor niet starten. Dat is een besluit voor de eigenaar van het ontwerp (open punt 6).

## Mappen onder Windows waarin gebruikers kunnen schrijven

De regel `%WINDIR%\*` staat ook programma's toe uit submappen waarin gewone gebruikers bestanden kunnen maken. Code die App Control al vertrouwt (een hash- of uitgeversregel, ook de aanvulling van een pakket, geldt waar het bestand ook staat) kan naar zo'n map worden gekopieerd en daar draaien, ook als het profiel die applicatie niet koos. Het oorspronkelijke pad in `Program Files` wordt wel geweigerd. Learn waarschuwt hier zelf voor: bij een padregel moet je zorgen dat er onder het pad geen submappen zijn die niet-beheerders kunnen beschrijven ([Understanding the path rule condition in AppLocker](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-the-path-rule-condition-in-applocker), gelezen 22 december 2026).

Daarom heeft de regel voor de map Windows uitzonderingen op pad voor 17 mappen (`windowsFolder.pathExceptions`). Een uitzondering `%WINDIR%\X\*` dekt ook alles onder `X`. Elke map heeft `evidence` en `source`:

| `evidence` | Mappen | Bron |
| --- | --- | --- |
| `richtlijn` (1) | `Temp` | Learn, [Understanding AppLocker default rules](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-applocker-default-rules) (bijgewerkt 24 februari 2025): Users hebben in `Temp` Create Files/Write Data en Create Folders/Append Data. |
| `gemeten` (10) | `Tasks`, `tracing`, `Registration\CRMLog`, `System32\Tasks`, `System32\Tasks_Migrated`, `SysWOW64\Tasks`, `System32\spool\drivers\color`, `debug\WIA`, de `MachineKeys` onder `System32` en onder `SysWOW64` | Een scan van de ACL's van alle mappen onder `C:\Windows` met `Get-RiseWritableWindowsFolders` op een Windows 11-werkplek (build 26300), 22 december 2026. De meting op de runner staat onder 'Gemeten op de runner'. |
| `derde` (6) | `System32\spool\PRINTERS`, `System32\spool\SERVERS`, `System32\Com\dmp`, `SysWOW64\Com\dmp`, `System32\FxsTmp`, `SysWOW64\FxsTmp` | De lijst van een derde, [UltimateAppLockerByPassList](https://github.com/api0cradle/UltimateAppLockerByPassList/blob/master/Generic-AppLockerbypasses.md) ("from W10 1803", geen bron van Microsoft). Op de werkplek niet als beschrijfbaar gemeten (de map is er niet, niet beschrijfbaar of zonder verhoging niet te lezen). Een map die niet bestaat, doet geen kwaad. |

- `Get-RiseWritableWindowsFolders` leest alleen ACL's. Een map telt als beschrijfbaar als Users, Authenticated Users, Everyone of INTERACTIVE het recht heeft om bestanden of mappen te maken (`CreateFiles` of `AppendData`, dus ook `Write`, `Modify` en `FullControl`) in een toegangsregel die voor de map zelf geldt, en een verbodsregel voor dezelfde groep dat recht niet weghaalt. Een regel met `InheritOnly` telt niet voor de map zelf; de mappen eronder krijgen hem wel. Een koppelpunt (junction) wordt niet gevolgd. De functie werkt ook in een 32-bits proces op 64-bits Windows: `System32` gaat dan via `SysNative`.
- Op de werkplek is ook `%WINDIR%\CCM\Logs` beschrijfbaar (de Configuration Manager-client). Die map is niet opgenomen: ze hoort bij die machine en niet bij het image.
- `C:\Windows\Temp` komt bij een scan zonder verhoging niet naar voren, omdat de ACL daar niet te lezen is. De scan op de runner is verhoogd.
- De generator weigert een applicatie van het profiel in een van deze mappen of met het pad van een hulpprogramma zonder originele bestandsnaam: een toestemmingsregel voor zo'n pad zou de uitzondering omzeilen.
- Alleen kijken naar de lijst is niet genoeg: een later geïnstalleerd onderdeel kan een nieuwe beschrijfbare map onder Windows maken. De live toets `Live-AppLocker-Windows.ps1` scant de map Windows op de runner en faalt bij een beschrijfbare map die geen uitzondering is. De scan hoort ook in de bouw van het image (open punt 7).

## Uitzonderingen en overlap

Een uitzondering op een toestemmingsregel geldt alleen voor die ene regel. Een andere toestemmingsregel voor Everyone die hetzelfde programma noemt, laat het toch starten. Daarom:

- Het beleid van RISE heeft maar één regel voor Everyone met uitzonderingen: die voor de map Windows. De andere regels (applicaties van het profiel, de RISE-shell) hebben er geen, en een toets controleert dat.
- `Get-RiseAppLockerXml` weigert een applicatie op uitgever en bestandsnaam die ook een hulpprogramma toestaat (zelfde bestandsnaam of een product van een hulpprogramma, ook met een `*`), een uitgever `*` en een jokerteken in de bestandsnaam.
- Wat niet offline te toetsen is: een applicatie met een **hash** die gelijk is aan die van een hulpprogramma. De generator kent de hash van de hulpprogramma's niet en vergelijkt dus niet. Dat vraagt dat het profiel alleen applicaties noemt die een pakket levert (open punt 4).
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
| `image\tests\Test-AppLockerPolicy.ps1` | De XML, de regels per collectie, geen pad-regel voor de hulpprogramma's, de vormen `exceptions` en `deny`, foute invoer, determinisme, de gegevens (bron en bewijsstatus, de lijsten uit de review), de weigeringen van de generator en de overlap. Waar de module AppLocker aanwezig is, vraagt een kindproces aan `Test-AppLockerPolicy` wat een student wel en niet start: kopieën van programma's, de originelen, scripts, de programma's voor de sessie, een proefmap die Windows nabootst (de macro's `%WINDIR%` en `%SYSTEM32%` wijzen naar de proefmap) en `%PROGRAMFILES%\*`. Er wordt geen beleid gezet. Ook de scan van `Get-RiseWritableWindowsFolders` op mappen met een eigen ACL. |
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

## Open punten

1. **Beheerders zonder verhoging.** AppLocker behandelt een beheerder die niet verhoogd draait als gewone gebruiker (UAC). Voor zo'n proces geldt dan de regel voor Everyone. Het ontwerp gaat uit van SYSTEM en verhoogde processen; dit is niet gemeten.
2. **Packaged apps van Windows zelf.** Voor studenten staat er alleen een regel voor de apps van het profiel. Onderdelen van Windows die als packaged app draaien (bijvoorbeeld de invoerlaag) kunnen daardoor geweigerd worden. Proef 4 meet dit; de uitgevers en pakketnamen komen dan in `-Apps`.
3. **De map Windows is breed.** `%WINDIR%\*` omvat ook mappen waar een gebruiker kan schrijven. Dat is de bekende zwakte van de standaardregel. App Control is hier de tweede laag; AppLocker doet het niet alleen.
4. **Andere Windows-builds.** De vingerafdruk bleef gelijk na het teruglezen op de runner (Windows Server 2025, build 26100). Dat AppLocker het beleid op een andere build ook zo teruggeeft, is niet gemeten. Wijkt het af, dan faalt `Set-RiseAppLockerPolicy -Apply` met een duidelijke melding.
5. **Kindprocessen.** `-Apps` moet de kindprocessen van de pakketten noemen. De module kan ze niet raden.
