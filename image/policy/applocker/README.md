# AppLocker: regels voor de studenten

Applicatiecontrole (App Control for Business) is de harde grens van het image voor iedereen. AppLocker is de tweede laag, alleen voor studenten (besluit 3 en bijlage C van het ontwerp). Het beleid wordt bij de eerste start van de VM gebouwd uit het examenprofiel: alleen de applicaties van het profiel krijgen een toestemmingsregel.

## Bestanden

| Bestand | Wat het is |
| --- | --- |
| `applocker.json` | Vaste gegevens: de SID's, de standaardregel voor de map Windows, de hulpprogramma's die studenten niet mogen starten (uitgever, originele bestandsnaam, productnaam) en de vorm van het verbod. |
| `..\..\payload\scripts\lib\RiseAppControl.psm1` | De builder `Get-RiseAppLockerXml` en de functies om het beleid te zetten en te lezen. |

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
| Exe | Everyone mag de map Windows (`%WINDIR%\*`), met de hulpprogramma's uit `applocker.json` als uitzondering op uitgever en originele bestandsnaam. Beheerders mogen alles. Daarna één regel per applicatie van het profiel en één voor de RISE-shell (hash). De standaardregel voor `Program Files` ontbreekt. |
| Script | Alleen beheerders. Voor studenten is er geen toestemmingsregel. |
| Msi (Windows Installer) | Alleen beheerders. |
| Appx (packaged apps) | Beheerders mogen alles. Voor Everyone alleen de packaged apps van het profiel. |
| Dll | `NotConfigured`: DLL-regels staan uit. App Control beoordeelt de DLL's. |
| Services | Geen handhaving (geen `RuleCollectionExtensions`). SYSTEM en de extensies blijven ongemoeid. |

Learn zegt: bestaat er voor een collectie geen regel, dan mag alles in die collectie draaien ([Understanding AppLocker rule behavior](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/understanding-applocker-rule-behavior)). Daarom staat er in elke collectie die aan staat minstens de regel voor beheerders, ook in Appx. Een lege collectie is dus nooit het gevolg van een fout.

De hulpprogramma's zijn: cmd, powershell, pwsh, powershell_ise, wscript, cscript, mshta, msiexec, reg, regedit, certutil, curl, ssh, mstsc, hh, schtasks, taskmgr en shutdown.

- De regels staan op uitgever en originele bestandsnaam (`BinaryName`) en nooit op pad. Een kopie met een andere naam of op een andere plek heeft dezelfde originele bestandsnaam.
- Gemeten op een Windows-machine met `Get-AppLockerFileInformation`: de uitgever van alle achttien is `O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US`. `pwsh.exe` heeft de originele bestandsnaam `PWSH.DLL` (er staat ook een regel voor `PWSH.EXE`). `ssh.exe` heeft geen originele bestandsnaam: die regel staat op het product `OPENSSH FOR WINDOWS` en weigert alle programma's van OpenSSH voor Windows.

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
| `image\tests\Test-AppLockerPolicy.ps1` | De XML, de regels per collectie, geen pad-regel voor de hulpprogramma's, de vormen `exceptions` en `deny`, foute invoer, determinisme. Waar de module AppLocker aanwezig is, vraagt een kindproces aan `Test-AppLockerPolicy` wat er met bestanden gebeurt en of ongeldige XML wordt geweigerd. Er wordt geen beleid gezet. |
| `image\tests\Test-RiseAppControl.vm.ps1` | De module in Windows PowerShell 5.1: plan-modus, de stappen met een vervangende runner, de staat. |
| `image\tests\live\Live-AppControl-AppLocker.vm.ps1` | Alleen op de runner van GitHub, in Windows PowerShell 5.1: zet het beleid in **auditmodus**, leest het terug en maakt het leeg. Nooit lokaal. |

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
