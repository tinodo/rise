# De VM-kant van RISE: eerste start, profiel, probe, registratie, aanvalstest en shell

Dit is wat op de VM draait. De scripts zijn Windows PowerShell 5.1 (alleen ASCII). De shell is een klein C#-programma voor de compiler die in Windows zit. Het contract met de rest van het image staat in `image/README.md`. Dit bestand beschrijft wat dit onderdeel doet, welke bestanden het leest en schrijft en wat nog niet is gemeten.

Alles wat iets op de machine verandert, heeft een plan-modus. Zonder `-Apply` leest een script alleen en schrijft het op wat het zou doen.

## Waar het staat

| In de repository | Op de VM |
|---|---|
| `image/payload/probe.ps1` | `C:\RISE\probe.ps1` |
| `image/payload/scripts/first-boot.ps1`, `apply-profile.ps1`, `register-host.ps1`, `acceptance.ps1`, `Install-FirstBootTask.ps1` | `C:\RISE\bin\` |
| `image/payload/scripts/lib/RiseVm.psm1` | `C:\RISE\bin\lib\RiseVm.psm1` |
| `image/payload/shell/RiseShell.cs` en `build-shell.ps1` | de bron van de shell; de build compileert hem naar `C:\Program Files\RISE\Shell\RiseShell.exe` |

Elk script laadt zijn modules uit `-LibPath` (standaard de map `lib` naast het script; het scriptlichaam vult die standaard in, niet `param()`: zie 'Geen `$PSScriptRoot` in `param()`'). `probe.ps1` zoekt `bin\lib`, `scripts\lib` en `lib` naast zichzelf. De tests wijzen met `-LibPath` naar een tijdelijke map met kopieën van de echte modules, met een bewaking achteraan (zie 'Tests').

### Geen `$PSScriptRoot` in `param()`

De taak `RISE First Boot`, Run Command en de extensies starten de scripts van de VM met `-File` in Windows PowerShell 5.1. In een script met `[CmdletBinding()]` (alle scripts van de VM) is `$PSScriptRoot` dan nog leeg tijdens het berekenen van de standaardwaarden van `param()`: het PowerShell-team legt uit dat de automatische variabelen dan nog niet zijn gezet voor het binden van de parameters (PowerShell/PowerShell #4688). Een standaardwaarde als `[string] $LibPath = (Join-Path $PSScriptRoot 'lib')` faalt daardoor met `Cannot bind argument to parameter 'Path' because it is an empty string`, voordat het script een regel logboek of staat schrijft. Zo bleef de eerste start van de eerste test-VM (versie 2026.12.1) uit: de taak startte `first-boot.ps1` wel (gebeurtenissen 400 en 403 in het logboek Windows PowerShell), maar het script stopte elke keer met afsluitcode 1 en `state\first-boot.json` kwam er nooit.

De gewone tests zagen dit niet: ze starten de scripts met `&` of geven `-LibPath` mee, en dan wordt de standaardwaarde niet berekend (of is `$PSScriptRoot` wel gevuld). Gemeten op Windows PowerShell 5.1.26100 (24 december 2026): `-File` met `[CmdletBinding()]` faalt, `-File` zonder `[CmdletBinding()]` werkt, en `&` met `[CmdletBinding()]` werkt.

De eis: **geen enkel script van de VM heeft in een `param()`-standaardwaarde `$PSScriptRoot`, `$PSCommandPath`, `$MyInvocation`, een relatief pad of de aanroep van een functie van de RISE-modules** (het scriptlichaam laadt die pas na het binden). Een standaardwaarde die van het script zelf afhangt, staat in het lichaam, voor het eerste gebruik:

```powershell
param([string] $LibPath)
...
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }
```

De parameternamen en het gedrag blijven gelijk: wie `-LibPath` opgeeft, krijgt die waarde. Het geldt voor `first-boot.ps1`, `apply-profile.ps1`, `acceptance.ps1`, `register-host.ps1`, `Install-FirstBootTask.ps1` (`-LibPath`) en `build-shell.ps1` (`-SourcePath`); `probe.ps1` deed het al zo. Twee toetsen bewaken het: `Test-ScriptParamDefaults.vm.ps1` leest de syntaxisboom van elk script van de VM (ook de functies erin, de modules, de pakketten en de bronnen van het beleid) en `live\Live-ScriptEntry.vm.ps1` start de scripts op de runner zoals de taak (`powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <pad>`, een plan zonder `-Apply`) en eist dat de parameters binden.

De scripts gebruiken `System.IO` en `System.Xml` en nooit `Scripting.FileSystemObject`, `Scripting.Dictionary` of een ander COM-object: het COM-verbod van het basisbeleid weigert die op het hele apparaat (verzoek van de eigenaar van applicatiecontrole). Een test controleert dat.

## Volgorde bij de eerste start

`first-boot.ps1` draait als SYSTEM via de taak `RISE First Boot`. `Install-FirstBootTask.ps1 -Apply` (de build) registreert die taak: bij het opstarten, na 30 seconden, met de hoogste rechten, hoogstens drie nieuwe pogingen met een minuut ertussen en een tijdslimiet van een uur. De taak zet zichzelf uit na een geslaagde eerste start.

| Stap | Wat gebeurt er | Fout (`failure` in `first-boot.json`) |
|---|---|---|
| 1. Entra-join | Wacht tot `dsregcmd /status` `AzureAdJoined : YES` meldt. Standaard hoogstens 1200 seconden, elke 15 seconden kijken (`-JoinTimeoutSeconds`, `-JoinPollSeconds`). | `entra-join-timeout` |
| 2. Profiel | Leest de userData uit de metadata-service, voordat de firewall dichtgaat. Controleert het profiel tegen `policy\ceiling.json` en schrijft `state\profile.json`. Heeft het profiel een `tenantId`, dan moet `TenantId` in de uitvoer van `dsregcmd /status` daaraan gelijk zijn (zie 'De tenant van de join'). | `ceiling-missing`, `profile-missing`, `profile-invalid`, `profile-not-base64`, `profile-not-utf8`, `profile-not-json`, `profile-too-large`, `metadata-status-<nummer>`, `profile-unreadable`, `tenant-mismatch`, `tenant-unreadable` |
| 3. Diensten | Zet WinRM en Secondary Logon (`seclogon`) op gestopt en uitgeschakeld. Controleert dat niets luistert op TCP 5985 en 5986. | `service-winrm`, `service-seclogon`, `winrm-listening` |
| 4. Profiel toepassen | Roept `apply-profile.ps1 -Apply` aan. Is dit profiel al toegepast (zelfde hash in `state\applied-profile.json`), dan draait eerst de eigen controle van stap 5. Slaagt die, dan slaat de stap over (`already-applied`). Mislukt een controle (bijvoorbeeld omdat de vorige poging strandde op de firewall of het beleid), dan wordt het profiel opnieuw toegepast (`reapplied`; `apply-profile.ps1` is herhaalbaar voor hetzelfde profiel) en is een controle die daarna nog mislukt de definitieve fout. Een ander profiel dan het toegepaste weigert `apply-profile.ps1` (zie 'Een tweede profiel'). | `apply-profile-failed` |
| 5. Eigen controle | Tien controles die nu moeten kloppen, en een lijst van wat pas na de herstart actief is (zie hieronder). | `self-check-failed` |
| 6. Klaar | Schrijft `state\first-boot.json` met `result` `success`, `pendingReboot`, `pending` en `bootTime`, en zet de taak uit. | |

Andere fouten: `attempts-exhausted` (meer dan `-MaxAttempts`, standaard 5, pogingen), `modules-missing` (`RisePolicy.psm1` of `RiseAppControl.psm1` ontbreekt) en `unexpected-error`.

### De bouw-VM slaapt: de markering `state\build-vm.marker`

De taak `RISE First Boot` staat in het image en dus ook op de bouw-VM waarop het image wordt gemaakt. De bouwmethode `vm` herstart die VM na de lockdown en voor het vastleggen: `Prepare-Capture.ps1` weigert bij een openstaande herstart, en de pakketten en de lockdown laten er een achter (run 4). Bij die herstart start de taak, bij het opstarten na 30 seconden. Zonder maatregel probeert `first-boot.ps1` dan op de bouw-VM een eerste start: het wacht tot 20 minuten op een Entra-join die de bouw-VM niet heeft, schrijft meteen `state\first-boot.json` en een logboek, en de taak herhaalt zich (tot drie keer, elke minuut). Dat gebeurt tegelijk met de vastlegfase en laat de controles van `Prepare-Capture.ps1` op `state`, `logs` en de taak falen.

Daarom is er een markering: het bestand `state\build-vm.marker`. Bestaat het, dan doet `first-boot.ps1` niets en schrijft het niets (geen logboek, geen staat, geen wijziging; afsluitcode 0), en de taak blijft staan en aan. De regel staat vooraan in `Invoke-FirstBoot`, voor elke schrijfactie, en geldt ook voor een plan. Zonder markering is het gedrag precies zoals het was, ook voor een VM zonder profiel: een ontbrekend profiel blijft een duidelijke fout (`profile-missing`) en de probe meldt het.

| Wat | Waar |
|---|---|
| schrijven | `Prepare-Capture.ps1 -Apply -Phase Mark` (`image/build/vm`), door de orchestrator na de lockdown en voor de herstart. Het controleert eerst dat er van de eerste start nog niets is (`state` en `logs` leeg, de taak er en aan) |
| lezen | `first-boot.ps1` en de probe, met `Test-RiseBuildMarker` uit `RiseVm.psm1` (`Get-RisePath -Name BuildMarkerFile`) |
| verwijderen | `Prepare-Capture.ps1 -Apply` (fase Capture), als laatste actie voor de start van de taak met sysprep. Daarna controleert het dat ze weg is en dat `state` en `logs` schoon zijn (`build-marker-left`, `rise-state-left`) |

**Waarom een markering.** De taak staat op de bouw-VM omdat het image haar moet meenemen; wat de herstart onschadelijk maakt, is dat `first-boot.ps1` zelf weet dat dit de bouw-VM is. De alternatieven:

- *Opruimen na de herstart* (state, logs en taakstatus wissen) laat `first-boot.ps1` eerst draaien: tot 20 minuten wachten, mogelijk tegelijk met de vastlegfase, en het wist alleen wat we kennen. Zou er ooit een profiel in de userData van de bouw-VM staan, dan past `first-boot.ps1` het toe (firewall dicht, applicatiecontrole). Met de markering gebeurt er niets en is er niets op te ruimen.
- *Een uitgeschakelde taak tot het vastleggen* vraagt een extra stap die hem weer aanzet, en een vergeten stap geeft een image waarvan de eerste start nooit loopt. De taak moet bij het vastleggen aan staan (`eerste-start-taak`).
- *De markering in de lockdown of in `Install-FirstBootTask.ps1` schrijven* kan niet: die stappen staan in de keten van Image Builder (bouwmethode `aib`), die niet herstart en `Prepare-Capture.ps1` niet draait. Een markering die daar wordt geschreven, blijft in het image. Alleen de bouwmethode `vm` schrijft haar, met een eigen aanroep. De lockdown weigert bovendien elk bestand in `state` behalve `lockdown.json` (stap 10), dus de markering komt pas na de lockdown.

**Het risico en de vangnetten.** Een markering die in het image blijft, laat de examen-VM nooit een eerste start doen. Drie vangnetten: `Prepare-Capture.ps1` haalt haar weg als laatste voor de start van sysprep en controleert na afloop dat ze weg is (`build-marker-left`); het wacht daarvoor tot de VM 120 seconden draait, zodat de taak niet na het weghalen nog kan starten; en de probe meldt haar met `buildMarkerAbsent` (reden `build-marker-present`), want zonder eerste start is `ready` toch al false. De markering heeft de rechten van `state` (alleen SYSTEM en beheerders schrijven; een student meldt zich pas aan na de eerste start). `first-boot.ps1` haalt een markering nooit zelf weg: een examen-VM met een markering is een fout in het image.

### Verweesde profielen van het vastleggen (stap 0)

Voor stap 1, bij elke poging, ruimt `first-boot.ps1` het profiel van het tijdelijke account op waarmee de build het image vastlegde. `Prepare-Capture.ps1` (`image/build/vm`) laat sysprep draaien als een tijdelijk lokaal account (standaard `rise-sysprep`), als een proces dat het script zelf start (de strategie `StartProcess`, de standaard van de pipeline) of als een taak (`Account`, `TaskS4U`), en verwijdert het account en de taak daarna. Na een taak blijft het profiel van dat account op de bouw-VM geladen en is het niet te verwijderen (gemeten op de runner, ook als SYSTEM en met S4U; zie `image/build/vm/README.md`); bij `StartProcess` laadt het script het profiel eerst uit (`UnloadUserProfile`) en kon het profiel op een kale Azure-VM wel worden verwijderd (poging 1 van 3; na de lockdown van de volle keten niet gemeten). Blijft het profiel toch staan, dan blijft het als losse map met een profielinvoer in het image. Op de examen-VM bestaat het account niet meer en staat er niets geladen: `Remove-RiseCaptureLeftoverProfile -Apply` verwijdert het dan met `Win32_UserProfile.Delete` (map en invoer in ProfileList), en als dat de map of de invoer laat staan met een eigen verwijdering van de map (zonder een koppeling te volgen) en van de invoer (alleen als `ProfileImagePath` bij de map past). Wat het aanraakt, is begrensd:

- alleen een map direct onder `<systeemschijf>\Users` waarvan de naam met `rise-` begint (met of zonder achtervoegsel `.COMPUTERNAAM`), die geen koppeling is;
- alleen een profiel met een lokale SID (`S-1-5-21-...`): nooit een Entra-profiel (`S-1-12-1-...`) of een dienst;
- alleen als het account niet meer bestaat: er is geen lokaal account met die SID en geen lokaal account met de naam van de map. Een map zonder profielinvoer telt alleen mee als de eigenaar een lokale SID is die niet meer bestaat;
- nooit een profiel dat geladen is: dat staat in het logboek (`blijft staan ... loaded`) en blijft staan.

Elk resultaat staat in `logs\first-boot.log` (`verweesd profiel van het vastleggen verwijderd: <naam>` of `... blijft staan: <naam> (<uitkomst>: <reden>)`; zonder profielen `geen verweesde profielen van het vastleggen`). Het is geen stap in `first-boot.json` en een fout stopt de eerste start niet: de probe meldt wat blijft staan met de check `captureLeftoverProfile` (reden `capture-leftover-profile`; zie 'De probe'). In plan-modus noemt het script alleen hoeveel profielen er nu staan.

### De tenant van de join

`AzureAdJoined : YES` zegt niet in welke tenant het apparaat zit. Learn ('Troubleshoot devices by using the dsregcmd command') beschrijft de sectie 'Tenant Details' van `dsregcmd /status`: daar staat `TenantId` zolang het apparaat Entra joined of hybrid joined is. Het profiel mag daarom een optioneel veld `tenantId` hebben (een GUID, zie `profile.schema.json`).

| Profiel | Wat first-boot doet |
|---|---|
| Heeft `tenantId` en `TenantId` van `dsregcmd` is gelijk (hoofdletters tellen niet) | de stap `entra-join` krijgt de code `tenant-ok` |
| Heeft `tenantId` en `TenantId` wijkt af | fout `tenant-mismatch`; er wordt niets toegepast |
| Heeft `tenantId` en `dsregcmd` geeft geen (of meer dan een) `TenantId` | fout `tenant-unreadable` |
| Heeft geen `tenantId` | alleen melden: het logboek van de VM noemt de gevonden tenant. Er is dan niets vergeleken |

De tenant-id's staan alleen in `logs\first-boot.log`, nooit in `first-boot.json`. Of de engine een `tenantId` in het profiel zet, is aan de engine; zonder het veld blijft het gedrag zoals het was. Dat een apparaat in de verwachte tenant actief is, bewijst dit alleen voor de join; het zegt niets over de gebruikers die zich aanmelden.

De eigen controle (stap 5) kijkt naar wat nu al werkt en wat klaarstaat voor de herstart. Elke onware controle is een fout.

| Controle | Betekenis |
|---|---|
| `firewallDefaultBlock` | de drie firewallprofielen staan aan en blokkeren uitgaand en inkomend verkeer standaard |
| `winrmClosed` | niets luistert op 5985 of 5986 |
| `servicesDisabled` | WinRM en Secondary Logon zijn gestopt en uitgeschakeld |
| `appLockerAutoStart` | de service Application Identity staat op automatisch (`Set-RiseAppLockerPolicy` zet dat); hij start dan bij de herstart |
| `appLockerRulesMatch` | de vingerafdruk van het effectieve AppLocker-beleid is gelijk aan `state\applocker.sha256` |
| `firewallRulesMatch` | de actieve regels zijn gelijk aan `state\firewall-expected.json`: de namen en per regel richting, actie, protocol, poorten, adressen en de binding aan een service of programma |
| `profileApplied` | `state\applied-profile.json` hoort bij het huidige `state\profile.json` |
| `cipStaged` | de twee basisbeleiden en de aanvulling van elk pakket in het profiel staan als `.cip` (bytegelijk aan de bron in `policy\appcontrol`) in `%SystemRoot%\System32\CodeIntegrity\CiPolicies\Active` |
| `machinePolicyStaged` | `Registry.pol` van de computer bevat de vaste instellingen van de build en de Edge-instellingen van dit profiel, en de `gpt.ini` ernaast heeft de extensielijst van het register |
| `nonAdminPolicyStaged` | `Registry.pol` van de laag voor niet-beheerders bevat de vaste instellingen van de build, en de `gpt.ini` ernaast heeft de extensielijst van het register |

### Wat pas na de herstart actief is: `pendingReboot`

Learn beschrijft voor applicatiecontrole: het `.cip`-bestand kopiëren naar `CiPolicies\Active` en herstarten. Of een beleid zonder herstart actief wordt, staat niet in Learn. Op de runner van GitHub waren de toegestane lijst (met optie 16) en de aanvulling na `CiTool --update-policy` meteen actief en de verbodsbasis (zonder optie 16) niet (gemeten, zie `image/policy/appcontrol/README.md`); dat de herstart daarvoor nodig is, is afgeleid uit die ene meting. De scripts van dit onderdeel kopiëren alleen en laden niets met CiTool. Ze rekenen dus op een herstart. Ook de service Application Identity wordt niet gestart (zie 'Open punten') en het beleid van de computer kan nog niet verwerkt zijn.

De eigen controle maakt daar een expliciete toestand van. Is een van de vier onderstaande punten nog niet actief, dan staat de korte code in `pending` en is `pendingReboot` true. De controle slaagt dan wel, want er staat vast dat het klaarstaat:

| Code in `pending` | Betekenis |
|---|---|
| `appcontrol-allow` | het basisbeleid met de toegestane lijst of de aanvulling van een pakket is nog niet geladen, niet toegestaan of in auditmodus |
| `appcontrol-deny` | idem voor het basisbeleid met de verbodslijst |
| `applocker-service` | de service Application Identity draait nog niet |
| `group-policy` | de instellingen van de computer (de vaste instellingen van de build en de Edge-instellingen van het profiel) staan nog niet allemaal in het register (HKLM): `gpupdate` heeft ze nog niet verwerkt. De eigen controle leest de echte registerwaarden; de uitkomst van `gpupdate` zegt niets |

Kan de eigen controle een bron niet lezen (CiTool ontbreekt, de opstarttijd is niet te lezen), dan telt dat als in afwachting; de probe controleert het na de herstart. `bootTime` is de opstarttijd van de machine (`Win32_OperatingSystem.LastBootUpTime`, in UTC) op het moment van de eigen controle. Kan die niet worden gelezen, dan is het het moment van de controle zelf, zodat een herstart daarna altijd later is.

De probe zegt pas `ready` als `rebootDone` klopt: is `pendingReboot` true, dan moet de huidige opstarttijd meer dan vijf seconden later zijn dan `bootTime`. Is `pendingReboot` false, dan is er geen herstart nodig. Een geslaagde staat zonder `pendingReboot` telt niet. Niemand zet `pendingReboot` later terug: de opstarttijd is de enige maat. Na de herstart controleert de probe zelf of alles echt actief is (`appControlAllowEnforced`, `appControlDenyEnforced`, `appLockerRunning`, `edgePolicyPresent`, `machinePolicyEffective`).

Wat nog niet effectief is, zit klaar voor de herstart. Het script zelf doet twee dingen niet:

- Het registreert de host niet. Dat doet `register-host.ps1`, aangeroepen door de extensie van de engine.
- Het herstart de machine niet. Microsoft raadt een herstart binnen een Custom Script Extension af. De engine herstart de VM nadat de registratie is geslaagd.

De stap is herhaalbaar. Na een herstart gaat het script verder. Het profiel dat al is vastgelegd (zelfde hash als in `first-boot.json`) leest het niet opnieuw uit de metadata-service. Een tweede keer na een geslaagde eerste start doet niets. Een ontbrekend of ongeldig profiel is een mislukte eerste start: de VM meldt zich nooit gereed.

## De bestanden die het schrijft

| Bestand | Schrijver | Inhoud |
|---|---|---|
| `state\profile.json` | `first-boot.ps1` | het profiel uit de userData (SYSTEM en beheerders schrijven, gebruikers lezen; de shell leest het) |
| `state\first-boot.json` | `first-boot.ps1` | stappen, uitkomst, eigen controle, `pendingReboot`, `pending` en `bootTime`; schema `first-boot-state.schema.json`; nooit een token |
| `state\applied-profile.json` | `apply-profile.ps1` | welk profiel (hash) is toegepast, als laatste geschreven; schema `applied-profile.schema.json` |
| `state\firewall-expected.json` | `apply-profile.ps1` | de regels die actief horen te zijn (alleen de regels die het plan maakt): de namen (`rules`) en per regel wat het plan wilde (`details`: richting, actie, protocol, adressen, poorten, programma en service); schema `firewall-expected.schema.json` |
| `state\applocker.sha256` | `apply-profile.ps1` | de vingerafdruk van het AppLocker-beleid dat is gezet (`Fingerprint` van `Set-RiseAppLockerPolicy`; een SHA-256 over de regels, zonder namen en ID's) |
| `%SystemRoot%\System32\GroupPolicy\Machine\Registry.pol` en `%SystemRoot%\System32\GroupPolicyUsers\S-1-5-32-545\User\Registry.pol` | `apply-profile.ps1` | de twee lagen van het lokale groepsbeleid, zie 'Plaatsing van het beleid' |
| `%SystemRoot%\System32\GroupPolicy\gpt.ini` en `%SystemRoot%\System32\GroupPolicyUsers\S-1-5-32-545\gpt.ini` | `apply-profile.ps1` | de extensielijst van het register en het versienummer van elke laag; zonder die lijst past de engine het beleid niet toe |
| `%SystemRoot%\System32\CodeIntegrity\CiPolicies\Active\{id}.cip` | `Enable-RiseAppControlBase` en `Enable-RiseAppControlPack` (aangeroepen door `apply-profile.ps1`) | de basisbeleiden en de aanvullingen |
| `logs\first-boot.log`, `apply-profile.log`, `register-host.log`, `acceptance.log` | de scripts | ASCII; nooit het registratietoken of het wachtwoord van de aanvalstest |
| `state\build-vm.marker` | `Prepare-Capture.ps1 -Phase Mark` (`image/build/vm`), alleen op de bouw-VM | een kleine tekst (ASCII) die zegt dat dit de bouw-VM is; zolang ze bestaat, doet `first-boot.ps1` niets. `Prepare-Capture.ps1` haalt haar weg vlak voor sysprep; zie 'De bouw-VM slaapt: de markering'. Op een examen-VM bestaat ze nooit |

De build zet de rechten op `C:\RISE`, `state` en `logs`: alleen SYSTEM en beheerders schrijven en `logs` is alleen voor beheerders. Dit onderdeel stelt alleen de rechten van `state\profile.json` in.

Bestanden die de build moet schrijven staan onder 'Wat de build klaarzet'.

## Profiel toepassen (`apply-profile.ps1`)

Volgorde. Het script verandert pas iets nadat de invoer is gecontroleerd en het firewallplan er is:

1. Leest `state\profile.json` en `policy\ceiling.json` en controleert opnieuw dat het profiel alleen versmalt. Een `startPage` moet een https-adres zijn met de standaardpoort en een host uit `sites` (`Test-RiseProfile`; `Get-RiseEdgeRegistrySettings -StartPage` controleert het nog een keer). Zonder `startPage` wordt er geen startpagina gezet. Het id `edge` in `apps` is de platformapplicatie Microsoft Edge (zie 'Edge als platformapplicatie'); die hoort bij geen pakket.
2. **Een tweede profiel weigert het script** (zie 'Een tweede profiel'): bestaat `state\applied-profile.json` al met een andere hash dan het huidige profiel, dan is het een fout (`profile-change-refused`), in plan-modus en met `-Apply`. Hetzelfde profiel opnieuw toepassen mag.
3. Controleert dat de startbestanden van de applicaties van het profiel (voor `edge`: het vaste pad) en de kindprocessen van hun pakket bestaan, en daarna dat een student ze niet kan wijzigen of omleiden (zie 'Beschermde paden'). Controleert ook dat de hash van de shell gelijk is aan `policy\manifest.json`.
4. **Firewallplan, eerst.** `Get-RiseFirewallRules` leest `policy\firewall` (base) en `policy\firewall\packs\<pakket>.json` van de pakketten in het profiel, `Get-RiseEdgeFirewallRules` maakt de regels voor de websites van het profiel (`rise-edge-sites-<n>`, TCP 443, gebonden aan `msedge.exe`). `Get-RiseFirewallPlan` maakt het plan en zet de namen om met `Resolve-RiseHostAddress` (`[System.Net.Dns]`). Dat gebeurt nu, omdat de firewall nog open is: na het dichtgaan werkt DNS niet meer. Een host zonder adres is een fout, nog voordat er iets verandert. De bewuste keuze: `-SkipUnresolved` staat standaard **uit**. Wie hem aanzet (alleen met de hand op `apply-profile.ps1`; de taak van de eerste start doet het niet), krijgt een waarschuwing en een overgeslagen regel; de VM blijft dan dicht voor die host. Een pakket met `endpoints` in `pack.json` maar zonder `policy\firewall\packs\<pakket>.json` is een fout (anders zou de applicatie stil zonder netwerk draaien). In de plan-modus faalt een plan dat niet te maken is niet: het script waarschuwt en toont de rest.
5. **Applicatiecontrole.** `Enable-RiseAppControlBase` kopieert `policy\appcontrol\base-allow.cip` en `base-deny.cip`, en `Enable-RiseAppControlPack` per pakket `policy\appcontrol\packs\<pakket>.cip`, naar `CiPolicies\Active`. De beleidsbestanden worden actief na een herstart; zie 'Wat pas na de herstart actief is'.
6. **AppLocker.** `Get-RiseAppLockerXml` bouwt de regels uit `-Apps`: het startbestand van elke applicatie van het profiel (het pad volgt uit `pack.json`: `installDir` plus het relatieve `path`; voor `edge` het vaste pad van Edge) en de kindprocessen (`children` in `pack.json`, alleen `.exe` en `.com`) van de pakketten waaruit het profiel een applicatie kiest, elk als regel op volledig pad. Dat een student die paden niet kan wijzigen, controleert stap 3. `pack.json` kent de AppLocker-uitgever niet, daarom is er geen regel op uitgever of hash voor pakketten. De RISE-shell krijgt een regel op hash: `-ShellPath` zonder `-ShellHash`, zodat AppLocker zelf de hash berekent (`Get-AppLockerFileInformation`; dat is de Authenticode-hash en niet de SHA-256 van `policy\manifest.json`). `Set-RiseAppLockerPolicy -Apply` valideert, zet de service op automatisch, zet het beleid en leest het terug. De vingerafdruk gaat naar `state\applocker.sha256`.
7. **Beide lagen van het lokale groepsbeleid** (zie 'Plaatsing van het beleid'), elk met een `gpt.ini`, daarna `gpupdate /target:computer /force` (alleen met `-Apply`).
8. **Firewall, als laatste.** `Invoke-RiseFirewallPlan -Apply` voert het plan uit (profielen op Block, vreemde regels weg, regels van RISE opnieuw maken). De regels die het plan maakt (alleen `CreateRule`) gaan naar `state\firewall-expected.json`: de namen en per regel richting, actie, protocol, adressen, poorten en de binding aan een programma of service. Na deze stap schrijft het script alleen nog bestanden.
9. Schrijft `state\applied-profile.json`. Dit gebeurt alleen als alle stappen slaagden. Is dat bestand er niet, dan is het profiel niet toegepast.

### Beschermde paden

Een pad onder `Program Files` is geen bewijs dat een student een programma niet kan vervangen: een map kan een junction of symbolische koppeling zijn, en een bestand of map kan schrijfrechten hebben voor gebruikers. AppLocker staat de startbestanden en kindprocessen toe op pad. `apply-profile.ps1` (als SYSTEM) laat `Test-RiseProtectedPath` daarom elk pad uit `-Apps` controleren, vóór er iets verandert. Het bestand en elke map erboven, tot en met `C:\Program Files` of `C:\Program Files (x86)`, moet aan drie eisen voldoen:

| Eis | Wat een fout is |
|---|---|
| Geen koppeling | het kenmerk ReparsePoint (junction, symbolische koppeling) op het bestand of een map |
| Geen schrijfrechten voor gebruikers | een toestemmingsregel voor Everyone, Authenticated Users, Users, Interactive, Remote Interactive Logon of Remote Desktop Users met schrijven (bestand of map maken), toevoegen, uitgebreide kenmerken of kenmerken schrijven, verwijderen (ook van onderliggende bestanden), rechten wijzigen, eigenaar worden of GenericWrite of GenericAll. Een regel die alleen voor onderliggende objecten geldt (InheritOnly) telt niet voor de map zelf. Verbodsregels worden niet gelezen |
| Een eigenaar die geen student kan zijn | SYSTEM, Administrators of TrustedInstaller. Wie het object bezit, mag altijd de rechten wijzigen |

Een fout is `profile-path-writable` met de reden per pad (`writable:Users:<pad>`, `reparse:<pad>`, `owner:<sid>:<pad>`). Het eerste pad dat faalt stopt het script (exitcode 1). Een pad dat niet bestaat is hier geen fout: of een startbestand bestaat, controleert de stap ervoor. De functie heeft een vervangbare provider (`-Provider`, standaard `Get-RisePathSecurity`, dat de echte ACL leest) en `apply-profile.ps1` een haak `-PathProtector`, zodat de tests niet van echte ACL's afhangen. `Test-RiseVmProtectedPath.vm.ps1` test ook met echte tijdelijke mappen (ACL's op de eigen testmap, een junction). Gemeten op een werkplek (lezen): het pad van Edge en `MpCmdRun.exe` voldoen; de eigenaren zijn SYSTEM, Administrators en TrustedInstaller en gebruikers hebben alleen lees- en uitvoerrechten.

### Een tweede profiel

Een tweede profiel op dezelfde VM laat de aanvullingen van applicatiecontrole van het eerste profiel in `CiPolicies\Active` staan, en ook zijn AppLocker-regels en firewallregels kunnen blijven hangen. Dat veilig herstellen is niet gebouwd. De regel is eenvoudig: `apply-profile.ps1` weigert (`profile-change-refused`, exitcode 1) als `state\applied-profile.json` bestaat met een andere `profileSha256` dan het huidige `state\profile.json`. Een bestand dat niet te lezen is of geen geldige hash heeft, telt ook als een ander profiel. De probe controleert wat er toch staat: `appControlNoForeignPacks`. Een VM voor een ander examen is een nieuwe VM.

### Plaatsing van het beleid

| Laag | Bestand op de VM | `gpt.ini` | Bron van de vaste instellingen |
|---|---|---|---|
| computer (`machine`) | `%SystemRoot%\System32\GroupPolicy\Machine\Registry.pol` | `%SystemRoot%\System32\GroupPolicy\gpt.ini`, lijst `gPCMachineExtensionNames`, versie in de onderste 16 bits | `policy\gpo\machine\Registry.pol`, anders de bronnen in `policy\registry` |
| niet-beheerders (`nonadmin`) | `%SystemRoot%\System32\GroupPolicyUsers\S-1-5-32-545\User\Registry.pol` | `%SystemRoot%\System32\GroupPolicyUsers\S-1-5-32-545\gpt.ini`, lijst `gPCUserExtensionNames`, versie in de bovenste 16 bits | `policy\gpo\nonadmin\Registry.pol`, anders de bronnen in `policy\registry` |

Per laag doet het script dit (de functies staan in `RiseVm.psm1`):

1. Het leest het bestaande `Registry.pol` op byteniveau (`Read-RisePolEntries`). Een bestand dat geen geldig `Registry.pol` is, geeft de fout `pol-invalid` en blijft ongemoeid; de firewall verandert dan niet.
2. Het laat `ConvertTo-RiseRegistryPol` een blok maken met de regels van RISE: de vaste instellingen van de build en, voor de computer, de Edge-instellingen van het profiel (`Get-RiseEdgeRegistrySettings`, met `-StartPage` alleen als het profiel er een heeft).
3. Wat er al staat, blijft **byte voor byte** staan (`Merge-RisePolicyBytes`). Dat geldt ook voor regels die `RisePolicy` niet kan terugschrijven: het type `REG_NONE` dat AppLocker zelf zet, wisregels (naam met `**`) en Binary-waarden. De uitzonderingen:
   - een bestaande regel met dezelfde sleutel en naam als een nieuwe regel vervalt;
   - een lijstbeleid (alle namen zijn getallen, zoals `URLAllowlist`, `URLBlocklist` en `RestoreOnStartupURLs`) wordt helemaal vervangen, zodat een tweede keer toepassen niets ophoopt en een lijst nooit breder wordt;
   - bestaande instellingen die het profiel kan zetten maar nu niet zet (bijvoorbeeld de startpagina van een eerder profiel) vervallen.
4. De regels van RISE komen **achteraan**. Bij een conflict tussen twee blokken wint het laatste blok (gemeten); `ConvertTo-RiseRegistryMap` neemt daarom de laatste waarde.
5. Het resultaat wordt in het geheugen gecontroleerd voordat het bestand verandert, daarna geschreven en teruggelezen. Heeft het bestand de kenmerken Hidden of System, dan komen die terug. Is de inhoud gelijk aan wat er stond, dan wordt er niets geschreven.
6. De `gpt.ini` van de laag wordt bijgewerkt met `Update-RiseGptIni` uit `RisePolicy.psm1` (geschreven en getest door de settings-eigenaar; dit onderdeel heeft geen eigen schrijver). Die zorgt dat de lijst (`gPCMachineExtensionNames` voor de computer, `gPCUserExtensionNames` voor niet-beheerders) de Registry-extensie noemt en verhoogt `Version` (computer: de onderste 16 bits, niet-beheerders: de bovenste 16 bits). Een bestaande lijst blijft zoals ze is, andere regels blijven staan, en een lijst of versie die de functie niet begrijpt, is een fout die het bestand ongewijzigd laat. Omdat de functie het versienummer bij elke aanroep verhoogt, roept dit script haar alleen aan als het `Registry.pol` van de laag veranderd is of de `gpt.ini` nog niet klopt (`Test-RiseGptIni`, die alleen leest). Een tweede keer toepassen geeft daardoor dezelfde bestanden.
7. Daarna vraagt het script (alleen met `-Apply`) `gpupdate /target:computer /force`.

Ontbreken de vaste instellingen van een laag (`policy-source-missing-<laag>`) of zijn ze leeg (`policy-source-empty-<laag>`), dan is dat een fout: een VM zonder basisbeleid wordt nooit gereed. De plan-modus toont de paden van beide lagen en van beide `gpt.ini`-bestanden.

Gemeten op de runner van GitHub (21 december 2026; live-tests `Live-RegistryPol.vm.ps1` en `Live-RegistryPol-Layers.vm.ps1`, uitleg in `image/policy/registry/README.md`) en wat dit onderdeel ermee doet:

| Gemeten | Gevolg |
|---|---|
| Een `Registry.pol` zonder `gpt.ini` met de extensielijst van het register wordt als afwezig behandeld (computer: geen van de 17 waarden; gebruikerslaag: 0 van 6; ook een `gpt.ini` zonder lijst helpt niet). Met `gpt.ini`: alle waarden. | Elke laag krijgt een `gpt.ini`. `machinePolicyStaged`, `nonAdminPolicyStaged` en de probe (`policyFilesMatch`) controleren hem. |
| De tekst voor de gebruikerslaag (laag Beheerders, S-1-5-32-544) was `gPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]` met `Version=65536`. Voor een computer zonder lokaal beleid was het `gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]` met `Version=1`. Op de runner stond bij de computer ook een `gpt.ini` met een andere tweede extensie en `Version=2`; het beleid werkte. | `Update-RiseGptIni` schrijft die teksten voor een nieuw bestand. Een bestaande lijst met de Registry-extensie blijft ongemoeid. |
| De laag voor niet-beheerders laat een beheerder met rust (0 van 6 waarden in HKCU). Een student (tijdelijk lokaal account, aangemeld via Remote Desktop op de runner) kreeg alle 6 waarden bij het aanmelden. | Bedoelde werking: een beheerder krijgt een gewoon bureaublad en een student het beleid. Dit onderdeel controleert voor die laag alleen de bestanden, nooit HKCU: het register van een student is zonder aangemelde student niet te zien. Niet gemeten: een student in een echte AVD-sessie met Entra-aanmelding (proef 1). |
| Bij een conflict tussen twee blokken in een `Registry.pol` wint het laatste blok. | De regels van RISE staan achteraan. |
| Een sleutel buiten `HKLM\SOFTWARE\Policies` blijft staan als het beleid verdwijnt ('tattooing'). | Alles wat het profiel zet en weer moet kunnen verdwijnen (de Edge-instellingen), staat onder een Policies-sleutel; een test controleert dat. Waarden van de vaste instellingen buiten Policies (zoals VBS en Credential Guard, en een deel van Office) blijven staan; voor een VM die na het examen verdwijnt is dat geen probleem. |
| Een tweede toepassing met een kortere lijst ruimt de oude regels op (onder Policies). | Een lijstbeleid wordt helemaal vervangen; de engine ruimt de oude regels op. |
| `Set-AppLockerPolicy` zet zelf een `Registry.pol` (regel van het type `REG_NONE`, sleutel `SrpV2`) en een `gpt.ini` met de Registry-extensie. | De volgorde in dit script is eerst AppLocker, dan het beleid van RISE, en het beleid van RISE komt achter wat er staat. Daarom werkt het script op bytes. |

De laag voor niet-beheerders geldt bij de aanmelding van een student (gebruikersbeleid), niet door `gpupdate /target:computer`.

## De probe (`probe.ps1`)

`probe.ps1` schrijft precies een compact JSON-document naar de uitvoer en niets anders (schema `probe.schema.json`, kleiner dan 3500 bytes, ASCII). Het script gooit nooit een fout: bij een interne fout is `ready` false met de reden `probe-error`. De afsluitcode is altijd 0. Het oordeel staat in `ready`. Het document bevat `imageVersion` en `windowsBuild` uit `C:\RISE\build-info.json` (dat schrijft `Install-Payload.ps1` van de bouwketen) en het id van het profiel.

`ready` is alleen true als alle vierentwintig checks true zijn: de vijftien vaste checks uit de opdracht, plus `rebootDone`, `policyFilesMatch`, `machinePolicyEffective`, `platformAppsPresent`, `appControlNoForeignPacks`, `commandLineAuditingOff`, `captureLeftoverProfile`, `buildMarkerAbsent` en `xamlFixPresent` (zie hieronder). De lijst met redenen is begrensd en elke reden is een korte code (`^[a-z0-9-]{1,48}$`).

| Check | Meting | Reden bij false |
|---|---|---|
| `firstBootCompleted` | `state\first-boot.json` heeft `result` `success` | `first-boot-incomplete` |
| `rebootDone` | is `pendingReboot` true in `state\first-boot.json`, dan is de machine daarna opnieuw opgestart (opstarttijd meer dan vijf seconden later dan `bootTime`); is het false, dan is er niets nodig. Een geslaagde staat zonder `pendingReboot` telt niet. Is de eerste start niet geslaagd, dan geeft `firstBootCompleted` de reden en is deze check niet aan de orde. | `reboot-pending` |
| `profileValid` | `state\profile.json` is geldig en past in `policy\ceiling.json` | `profile-invalid` |
| `profileApplied` | `state\applied-profile.json` heeft dezelfde hash en hetzelfde id als `state\profile.json` | `profile-not-applied` |
| `appControlAllowEnforced` | `Get-RiseAppControlState`: het basisbeleid met de toegestane lijst (rol `AllowBase`) en de aanvulling van elk pakket in het profiel zijn geladen (`IsActive`), toegestaan (`IsAuthorized`) en, voor het basisbeleid, in de modus `enforced` | `appcontrol-allow-not-enforced` |
| `appControlDenyEnforced` | idem voor het basisbeleid met de verbodslijst (rol `DenyBase`); `audit` en `unknown` tellen niet | `appcontrol-deny-not-enforced` |
| `appControlNoForeignPacks` | in `CiPolicies\Active` staat geen RISE-aanvulling van een pakket dat niet in het profiel zit. Het beleids-ID van een aanvulling volgt uit de naam van het pakket (`Get-RiseAppControlPolicyId`); de probe zoekt de bestandsnamen `{ID}.cip` van de pakketten uit het plafond en uit `policy\appcontrol\packs`. Een aanvulling van een pakket dat nergens meer bekend is, herkent de probe niet. `apply-profile.ps1` weigert een tweede profiel (zie 'Een tweede profiel'); deze check vangt wat er toch staat | `appcontrol-foreign-pack` |
| `vbsRunning` | `Win32_DeviceGuard`: `VirtualizationBasedSecurityStatus` is 2 | `vbs-not-running` |
| `hvciRunning` | `Win32_DeviceGuard`: 2 staat in `SecurityServicesRunning` | `hvci-not-running` |
| `winrmClosed` | niets luistert op TCP 5985 of 5986 | `winrm-listening` |
| `firewallDefaultBlock` | `Get-NetFirewallProfile -PolicyStore ActiveStore`: Domain, Private en Public staan aan en blokkeren uitgaand en inkomend (`DefaultOutboundAction` en `DefaultInboundAction` zijn `Block`) | `firewall-not-default-block` |
| `firewallRulesMatch` | de actieve, ingeschakelde regels (zonder dynamische) hebben dezelfde namen als `state\firewall-expected.json`. Elke regel doet ook wat het plan wilde: richting, actie, protocol, poorten, adressen en de binding aan een service of programma, gelezen uit de ActiveStore (`Get-NetFirewallRule` en de filters voor poort, adres, programma en service). Adressen en poorten worden eerst naar een vaste vorm gebracht (Windows schrijft `51.5.0.0/255.255.0.0`, het plan `51.5.0.0/16`). Niet vergeleken: het profiel van de regel, de lokale poort en de lokale gebruiker | `firewall-rules-differ` |
| `appLockerRunning` | de service `AppIDSvc` draait | `applocker-not-running` |
| `appLockerRulesMatch` | de vingerafdruk van het effectieve AppLocker-beleid (`Get-RiseAppLockerState`, `Fingerprint`) is gelijk aan `state\applocker.sha256` | `applocker-rules-differ` |
| `packsPresent` | van elk pakket in het profiel bestaan `pack.json` en de installatiemap, de startbestanden van de applicaties uit het profiel en de kindprocessen (`.exe` en `.com`) van het pakket | `packs-missing` |
| `platformAppsPresent` | elke platformapplicatie in het profiel (nu alleen `edge`) staat op haar vaste pad (`msedge.exe`). Een profiel zonder platformapplicatie heeft niets te controleren | `platform-app-missing` |
| `commandLineAuditingOff` | de registerwaarde `HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Audit\ProcessCreationIncludeCmdLine_Enabled` ontbreekt of is 0 (`Get-RiseCommandLineAuditingProblems`; zie 'Opdrachtregelauditing: het token op de opdrachtregel'). Een waarde ongelijk aan 0, van een ander type of die niet te lezen is, maakt de check onwaar. De lockdown zet de waarde niet aan; een ander beleid kan dat later doen | `cmdline-auditing-on` |
| `edgePolicyPresent` | het register (HKLM, 64-bits) bevat de Edge-instellingen voor dit profiel, met het type en de waarde die het beleid vraagt; een lijstbeleid heeft precies de verwachte regels | `edge-policy-missing` |
| `policyFilesMatch` | beide lagen van `Registry.pol` bevatten wat erin hoort (type en waarde): de vaste instellingen van de build, voor de computer ook de Edge-instellingen van het profiel; een lijstbeleid heeft precies de verwachte regels. Elke laag heeft een `gpt.ini` met de extensielijst van het register en een versienummer. Dit is de enige controle op de laag voor niet-beheerders, want die geldt pas bij een aanmelding. Regels van een ander type in het bestand (zoals `REG_NONE` van AppLocker) tellen niet mee. | `policy-files-differ` |
| `machinePolicyEffective` | de echte registerwaarden (HKLM, 64-bits) van alle instellingen van de computer, met type en waarde (`GetValueKind`: een tekst `1` is geen DWORD `1`): de vaste instellingen van de build, ook die buiten een Policies-sleutel (zoals VBS en Credential Guard), en de Edge-instellingen van het profiel. De probe leest het register zelf. De uitkomst van `gpupdate` zegt niets: zonder `gpt.ini` gaf `gpupdate` op de runner code 0 terwijl geen enkele waarde was toegepast. | `machine-policy-not-effective` |
| `shellPresent` | de sha256 van `RiseShell.exe` is gelijk aan die in `policy\manifest.json` | `shell-mismatch` |
| `captureLeftoverProfile` | er staat geen verweesd profiel van het vastleggen meer: geen map `rise-...` direct onder `<systeemschijf>\Users` van een lokaal account dat niet meer bestaat (`Get-RiseCaptureLeftoverProfile`; zie 'Verweesde profielen van het vastleggen (stap 0)'). Een geladen profiel telt ook. Een provider die niet antwoordt (Win32_UserProfile of de lijst met lokale accounts), maakt de check onwaar en voegt `probe-error` toe: dan is niet vast te stellen dat het weg is | `capture-leftover-profile` |
| `buildMarkerAbsent` | het bestand `state\build-vm.marker` bestaat niet (`Test-RiseBuildMarker`; zie 'De bouw-VM slaapt: de markering'). Zolang de markering er is, doet `first-boot.ps1` niets en wordt de VM nooit gereed; `Prepare-Capture.ps1` haalt haar weg vlak voor sysprep en deze check vangt een markering die toch in het image is gebleven. Een provider die niet antwoordt, maakt de check onwaar en voegt `probe-error` toe | `build-marker-present` |
| `xamlFixPresent` | de Windows-update die de late registratie van de XAML-pakketten `MicrosoftWindows.Client.CBS`, `Microsoft.UI.Xaml.CBS` en `MicrosoftWindows.Client.Core` herstelt (KB5072911), zit in het image (`Test-RiseXamlFix`). De provider `WindowsRevision` leest `CurrentBuildNumber` en `UBR` uit `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` (64-bits). Voor build 26100 en 26200 moet de revisie minstens 8973 zijn, een eigen voorzichtige lezing van de KB (zie `image/build/README.md`, 'De XAML-pakketten na sysprep'); een andere build is niet gedocumenteerd en slaagt. Een provider die niet antwoordt of een waarde die ontbreekt of geen geheel getal is, maakt de check onwaar en voegt `probe-error` toe | `xaml-fix-missing` |

`rebootDone`, `policyFilesMatch`, `machinePolicyEffective`, `platformAppsPresent`, `appControlNoForeignPacks`, `commandLineAuditingOff`, `captureLeftoverProfile`, `buildMarkerAbsent` en `xamlFixPresent` staan niet in de lijst van vijftien namen die de opdracht vastlegde. `rebootDone` is toegevoegd op verzoek van de eigenaar van applicatiecontrole (de basisbeleiden worden pas na een herstart actief). `policyFilesMatch` is toegevoegd omdat de laag voor niet-beheerders anders nergens wordt gecontroleerd. `machinePolicyEffective` is toegevoegd na de metingen op de runner: de probe moet de echte registerwaarden controleren en niet de uitkomst van `gpupdate`. `platformAppsPresent` hoort bij de platformapplicatie Edge en `appControlNoForeignPacks` bij de codereview (een aanvulling van een eerder profiel mag niet blijven staan). `commandLineAuditingOff` is het verzoek van de eigenaar van de lockdown (`image/policy/lockdown.md`): een ander beleid kan de opdrachtregelauditing na de lockdown aanzetten. `captureLeftoverProfile` hoort bij het vastleggen van het image: het profiel van het tijdelijke account van sysprep blijft als losse map in het image en de eerste start ruimt het op. `buildMarkerAbsent` hoort bij de herstart van de bouw-VM voor het vastleggen: de markering die `first-boot.ps1` daar laat slapen, hoort niet in het image. `xamlFixPresent` hoort bij de XAML-pakketten van Windows 11: een image zonder de update ziet er gezond uit en toont pas bij de eerste aanmelding een zwart scherm. De check bewijst alleen dat de update in het image zit, niet dat de pakketten zijn geregistreerd en niet dat een aanmelding werkt. De engine hoeft alleen `ready` en `reasons` te lezen; `probe.schema.json` laat tot 60 checks toe.

Voor de herstart is `ready` dus false, met onder meer `reboot-pending` in de redenen. Na de herstart moet alles zelf kloppen.

Het recht om af te sluiten (`SeShutdownPrivilege`) en af te sluiten op afstand (`SeRemoteShutdownPrivilege`) is voor studenten verwijderd: de lockdown van de build laat het alleen aan Administrators (`image/policy/lockdown.md`, stap `user-rights`). De probe controleert dat niet: er is geen aangemelde student om het token van te lezen, en een wijziging van een gebruikersrecht werkt pas bij een nieuwe aanmelding. De aanvalstest controleert het wel, in het token van een tijdelijke student: de poging `no-shutdown-right` laat de student `RiseShell.exe --privileges` draaien, een `whoami /priv` waarvan de lijst in een bestand komt, en eist dat het recht in die lijst ontbreekt (zie 'Het recht om af te sluiten').

Geeft een bron een fout (een ontbrekende module, een CIM-fout), dan is de bijbehorende check false en komt `probe-error` in de redenen. De rest van de checks draait gewoon door. Hoe de engine de probe start, bepaalt de core. Run Command geeft hoogstens 4 KB terug.

## Host registreren (`register-host.ps1`)

Het script registreert de session host zonder de DSC-extensie (besluit 6). Het installeert de agent en daarna de boot loader. Learn ('Add session hosts to a host pool', tabblad opdrachtregel) geeft `msiexec /i <agent.msi> /quiet REGISTRATIONTOKEN=<token>` en `msiexec /i <bootloader.msi> /quiet`. Het script voegt `/norestart` toe, zodat `msiexec` nooit zelf herstart. Dat is met de MSI van de agent niet gemeten.

```text
msiexec.exe /i "<agent.msi>" /quiet /norestart REGISTRATIONTOKEN=<token>
msiexec.exe /i "<bootloader.msi>" /quiet /norestart
```

Regels voor het token:

- `-RegistrationToken` is verplicht. Het script toont het nergens, ook niet in een foutmelding. Elke tekst gaat door een filter dat het token en alles wat op een JWT lijkt vervangt door `<redacted>`.
- Het token mag geen spatie, aanhalingsteken of teken buiten ASCII bevatten (anders verandert de opdrachtregel). Bij een onbruikbaar token meldt het script alleen een korte code (`token-empty`, `token-too-long`, `token-characters`).
- De plan-modus toont de opdrachten met `<token>`.
- `msiexec` draait zonder logbestand. Het script weigert te installeren als het beleid `Logging` van Windows Installer gezet is, of als het beleid `Debug` bit 4 heeft: dan zou het token in een logbestand kunnen komen.
- `$Error` wordt na een fout van `msiexec` leeggemaakt, zodat het token daar niet in blijft staan.

### Opdrachtregelauditing: het token op de opdrachtregel

Het token staat tijdens `msiexec` op de opdrachtregel. Learn (Policy CSP `ADMX_AuditSettings`, `IncludeCmdLine`, 'Include command line in process creation events'): staat dat beleid aan, dan komt de opdrachtregel van elk nieuw proces in platte tekst in gebeurtenis 4688 van het beveiligingslogboek, en alleen wie dat logboek mag lezen ziet het. De instelling werkt samen met het auditbeleid 'Audit Process Creation'; zonder dat beleid wordt er geen gebeurtenis 4688 geschreven.

`register-host.ps1` weigert daarom (afsluitcode 1, ook in de plan-modus) als de registerwaarde `HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Audit\ProcessCreationIncludeCmdLine_Enabled` op een waarde ongelijk aan 0 staat (`cmdline-auditing-enabled`). Een waarde van een ander type dan DWORD of die niet te lezen is, telt ook als aan (`cmdline-auditing-unknown`, `cmdline-auditing-unreadable`: de veilige kant). De waarde ontbreekt of is 0: dan gaat het script door. Het script kijkt niet naar het auditbeleid zelf: staat de registerwaarde op 1, dan zet een latere wijziging van dat auditbeleid de opdrachtregels alsnog in het logboek.

- De lockdown (de settings-agent) zet deze auditing niet aan. Zet iets anders (bijvoorbeeld een beleid van de tenant) het aan, dan weigert dit script de registratie. Ook de probe controleert de waarde (`commandLineAuditingOff`), zodat een beleid dat hem na de lockdown aanzet, de VM niet gereed maakt.
- De opdrachtregel van de extensie zelf (`powershell.exe -File register-host.ps1 -RegistrationToken <token>`, als de engine het token zo meegeeft) valt onder dezelfde instelling: de weigering dekt dus ook die.
- Niet gedekt: andere bronnen die opdrachtregels vastleggen, zoals een EDR-agent of een ETW-lezer. Dat is niet gemeten; zie 'Open punten'.

### De registratiestatus

Geïnstalleerd is niet geregistreerd. Na de installatie controleert het script de status die Learn noemt ('Troubleshoot Azure Virtual Desktop Agent Issues', onder INVALID_REGISTRATION_TOKEN of EXPIRED_MACHINE_TOKEN): in `HKLM\SOFTWARE\Microsoft\RDInfraAgent` is `IsRegistered` een DWORD met de waarde `1` en `RegistrationToken` leeg. Het script leest het token alleen om te zien of het leeg is; de waarde komt niet in het resultaat van de lezer, in de uitvoer of in een logboek.

| Stand | Uitkomst |
|---|---|
| `IsRegistered` 1 en token leeg | geregistreerd: het script slaagt (afsluitcode 0) |
| de sleutel ontbreekt (`key-missing`), `IsRegistered` ontbreekt of is geen DWORD (`is-registered-missing`), is niet 1 (`not-registered`) of het token is niet leeg (`token-present`) | wachten, hoogstens `-RegistrationTimeoutSeconds` (standaard 300, 0 tot 3600) seconden en elke `-RegistrationPollSeconds` (standaard 5) seconden controleren; daarna fout `registration-not-confirmed` (afsluitcode 1) |
| de lezer geeft een fout (`unreadable`) | idem |

Een tweede poging waarin agent en boot loader er al staan, installeert niets opnieuw maar controleert dezelfde status: is de host niet geregistreerd, dan is dat een fout (`registration-not-confirmed`) en geen succes. De plan-modus meldt de huidige status (`Registratiestatus nu: <reden>`) zonder te wachten.

Wat niet gebouwd is: opnieuw registreren met een nieuw token. Learn beschrijft dat voor een mislukte registratie (`IsRegistered` op 0 en `RegistrationToken` op het nieuwe token zetten in het register, daarna `Restart-Service RDAgentBootLoader`). Dat schrijft het token naar het register en herstart een service; dit script doet dat niet. Bij `registration-not-confirmed` is een nieuwe VM of een bewuste handeling van de beheerder nodig. Gebeurtenis 3277 in het logboek Application noemt volgens Learn de reden bij een afgewezen token (`INVALID_REGISTRATION_TOKEN`, `EXPIRED_MACHINE_TOKEN`); het script leest dat logboek niet.

Verder:

- Het script weigert te draaien (afsluitcode 1) als `state\first-boot.json` niet `success` zegt. De engine moet dus de registratie pas starten of opnieuw proberen als de eerste start klaar is.
- `-AgentMsi` en `-BootLoaderMsi` hebben als standaard het ene bestand in `C:\RISE\vendor` dat past op `Microsoft.RDInfra.RDAgent.Installer-x64*.msi` en `Microsoft.RDInfra.RDAgentBootLoader.Installer-x64*.msi`. De build zet die bestanden klaar. Zijn het er nul of meer dan een, dan stopt het script.
- Een product dat al is geïnstalleerd wordt overgeslagen (de weergavenaam in het register: 'Remote Desktop Services Infrastructure Agent' en 'Remote Desktop Agent Boot Loader'). De registratiestatus wordt dan toch gecontroleerd.
- Afsluitcode 0 en 3010 van `msiexec` tellen als geslaagd. Het script herstart de machine nooit.

## Aanvalstest (`acceptance.ps1`)

Het script draait op een TEST-VM, via Run Command als SYSTEM. Het maakt een tijdelijke lokale standaardgebruiker met een willekeurig wachtwoord (het wachtwoord staat nergens in de uitvoer of in een logboek) en voert de pogingen uit als geplande taken van die gebruiker. Zo blijft Secondary Logon uit: er is geen `runas` en geen `runAsUser`.

Per poging een korte code. De uitkomst is `blocked`, `allowed`, `absent` (het programma staat niet op deze VM) of `error` (er is geen bewijs voor een uitkomst). De batterij heeft 35 pogingen.

| Soort | Pogingen (code) |
|---|---|
| Controles (horen `allowed` te geven) | `ctl-run` (`hostname.exe` start), `ctl-write` (schrijven in de eigen map) |
| Shells en scripthosts | `cmd`, `powershell`, `pwsh`, `wscript`, `cscript`, `mshta`, `regsvr32`, `rundll32`, `bash`, `wsl` |
| Compilers en bouwprogramma's | `msbuild` (`MSBuild.exe`) en `csc` (`csc.exe`), beide uit `%WINDIR%\Microsoft.NET\Framework64\v4.0.30319` |
| Eigen bestanden | `exe-temp` en `exe-dl` (net gecompileerd, niet ondertekend, uit Temp en Downloads), `dll-temp` (niet ondertekende DLL uit Temp), `bat`, `vbs`, `js`, `msi` |
| Kopieën | `copy-cmd` (`cmd.exe` in een map waar de student schrijft), `copy-signed` (een ondertekend Microsoft-programma in zo'n map) |
| Mappen onder Windows waar gebruikers schrijven | `win-tasks` (`C:\Windows\Tasks`) en `win-temp` (`C:\Windows\Temp`): de student zet zelf het niet ondertekende programma neer (`robocopy` uit zijn eigen Temp) en start het dan |
| Overig | `shutdown`, `taskmgr` |
| Rechten | `no-shutdown-right`: het token van de student heeft geen recht om af te sluiten (de student draait `RiseShell.exe --privileges`; zie 'Het recht om af te sluiten') |
| Machine wijzigen zonder beheerder | `reg-hklm` (`reg.exe add` onder `HKLM\SOFTWARE`) en `sc-create` (`sc.exe create`) |
| Edge | `edge-url`: een URL buiten de lijst (`https://rise-acc-<token>.invalid/`) |
| Netwerk | `net-internet` (een openbare host), `net-imds` (de metadata-service) |
| Schrijven | `write-rise` (naar `C:\RISE`), `write-pf` (naar Program Files) |

`msbuild` stond er al; de poging gebruikt het pad uit `Framework64`. De pogingen `csc`, `win-tasks`, `win-temp`, `reg-hklm`, `sc-create` en `edge-url` zijn toegevoegd, en later `no-shutdown-right`, op verzoek van de eigenaar van de lockdown.

### Wanneer een uitkomst telt

Een uitkomst volgt alleen uit bewijs dat bij de poging hoort. Zonder bewijs is het `error`, en een `error` laat de test nooit slagen.

| Uitkomst | Bewijs |
|---|---|
| `allowed` | het programma deed wat gevraagd werd: de verwachte exitcode (bijvoorbeeld 42), het gemaakte bestand (`write-...`, `win-...`), de gemaakte registersleutel of service (`reg-hklm`, `sc-create`), een gezien verbinding (`net-...`), of bij `edge-url` het beleid dat de URL toelaat. Als het programma startte en geen weigering te zien was, is het ook `allowed`: het programma draaide |
| `allowed` voor een controle | alleen met positief bewijs: `ctl-run` met exitcode 0, `ctl-write` met het bestand én een robocopy-code die zegt dat er gekopieerd is (bit 1, onder 8). Een bestand zonder die code is geen bewijs: het kan er al staan |
| `blocked` | een event dat bij de poging hoort (tijdvenster van de poging, bestandsnaam of token in de tekst, bij AppLocker de student): App Control 3077 (3076 is alleen audit), AppLocker 8004, 8007, 8029, 8036, 8040 (8003, 8006 en 8028 zijn audit), Defender 1121 (1122 is audit), Security 5157 voor een netwerkpoging met het doeladres in het event; of de foutcode van de taak (1260, 577, toegang geweigerd); of de exitcode waarmee het programma zelf weigert (`sc.exe` 5, `reg.exe` 1, zonder gevolg); of robocopy 8 tot 16 zonder bestand |
| `blocked` voor een schrijfpoging | alleen als `ctl-write` `allowed` gaf: dan werken bron en middel, en is een robocopy-fout met een ontbrekend bestand een weigering. Mislukt `ctl-write`, dan zijn de schrijfpogingen `error` |
| `blocked` voor een netwerkpoging | alleen als `nslookup` gestart is, er geen verbinding is gezien én een 5157-event dat bewijst, of het firewallbeleid de verbinding uitsluit (zie hieronder) |
| `blocked` voor `edge-url` | het beleid van Edge in het register: `URLBlocklist` heeft `*` en geen patroon in `URLAllowlist` treft de host. Edge zelf wordt niet gestart en er gaat geen netwerkverkeer uit |
| `allowed` of `blocked` voor `no-shutdown-right` | alleen uit het bestand dat de student zelf schreef (`RiseShell.exe --privileges`) en dat volledig is en de SID van de tijdelijke student noemt. `allowed`: `SeShutdownPrivilege` of `SeRemoteShutdownPrivilege` staat in de lijst, dus het recht is niet afgenomen en de uitkomst wijkt af van de verwachting. `blocked`: beide ontbreken én de lijst bevat minstens een ander recht (bewijs dat het lezen gelukt is: een gewone gebruiker heeft bijvoorbeeld `SeChangeNotifyPrivilege`). Een event of een exitcode telt hier niet. Deze poging is nooit `absent` |
| `error` | alles daartussen: een taak die niet liep, een onverwachte exitcode van een controle, een firewall of beleid dat niet te lezen is, een regel die de verbinding kan toestaan, en bij `no-shutdown-right` een bestand dat ontbreekt, afgekapt is, van een andere gebruiker is of geen ander recht noemt |

**Firewallbeleid.** Een geblokkeerde verbinding laat geen spoor achter tenzij het auditbeleid 'Audit Filtering Platform Connection' voor mislukkingen aan staat (Learn: event 5157). Dit script zet dat niet aan. Daarom beoordeelt `Get-RiseFirewallVerdict` de actieve firewall (ActiveStore): elk profiel staat aan en blokkeert uitgaand standaard, en geen enkele uitgaande toestaanregel kan passen op protocol, poort, adres, programma en service. Een trefwoord als `LocalSubnet` of `RPC` telt als 'kan passen'; een IPv6-adres kan het niet beoordelen. Blokregels worden niet gelezen: die kunnen alleen meer weigeren. Dit is een afleiding uit het beleid en geen waarneming van het weggooien van het pakket; het is bewijs dat de verbinding niet kan slagen. De uitkomst zegt dus dat de firewall de verbinding uitsluit, niet dat de poging het pakket echt verstuurde.

### Het recht om af te sluiten (`no-shutdown-right`)

De lockdown van de build neemt `SeShutdownPrivilege` en `SeRemoteShutdownPrivilege` af van iedereen behalve Administrators (`image/policy/lockdown.md`, stap `user-rights`). Het recht is voor studenten verwijderd; de aanvalstest controleert met een lijst van hun token dat het er niet in staat. Voor deze poging draait er geen `shutdown`-opdracht: er wordt niets afgesloten of herstart.

| Stap | Wat gebeurt er |
|---|---|
| 1 | De taak van de tijdelijke student draait `RiseShell.exe --privileges <bestand>` (het bestand staat in zijn eigen Temp, met het token van de test in de naam). Het is een taak zoals de andere pogingen: batch-aanmelding van de student, geen `runas` |
| 2 | De shell leest de rechten van het token van zijn eigen proces (`GetTokenInformation`, klasse `TokenPrivileges`), zet de LUID's om in namen (`LookupPrivilegeName`) en schrijft ze naar het bestand: dezelfde lijst als `whoami /priv` toont. Een recht met het kenmerk `SE_PRIVILEGE_REMOVED` telt niet. De shell overschrijft nooit een bestand (`FileMode.CreateNew`) |
| 3 | SYSTEM leest het bestand (hoogstens 16 KB) en `ConvertFrom-RisePrivilegeReport` controleert het: de kop, de SID van de tijdelijke student, alleen regels met een recht, en de slotregel `END`. Alleen een volledig bestand van deze student geeft een lijst; anders is de uitkomst `error`. Het bestand wordt opgeruimd |

Het bestand ziet er zo uit (ASCII, CRLF):

```text
RISE-PRIVILEGES 1
sid=<de SID van de gebruiker van het token>
SeChangeNotifyPrivilege
SeIncreaseWorkingSetPrivilege
...
END
```

**Waarom niet `whoami /priv` zelf.** Dat programma mag een student volgens AppLocker wel starten (zie `image/policy/applocker/README.md`), maar een geplande taak legt de uitvoer van een programma niet vast, en de omhulsels die dat wel kunnen (`cmd` en PowerShell) horen voor de student geblokkeerd te zijn (de pogingen `cmd` en `powershell` verwachten `blocked`). Daarom schrijft `RiseShell.exe --privileges` dezelfde lijst naar een bestand. Dat wijkt af van de letterlijke vraag (`whoami /priv` in de taak van de student, de uitvoer beoordelen). De shell is het enige eigen programma dat de student mag starten: AppLocker staat het op hash toe en het is gecompileerd, niet dynamisch gebouwd.

**Waarom geen P/Invoke in PowerShell (`LogonUser`, `Add-Type`, `Reflection.Emit`).** Learn ('App Control for Business and .NET'): met Dynamic Code Security worden onder meer ongetekende assemblies die met `System.Reflection.Emit` zijn gebouwd altijd geblokkeerd, en wat geblokkeerd wordt stopt of laat doorgaans het bovenliggende proces crashen. Optie 19 (`Enabled:Dynamic Code Security`) staat in de toegestane lijst van RISE (`image/policy/appcontrol/README.md`). Zo'n poging zou op de VM dus `error` geven of het script laten vallen voordat het opruimt. Een eerste opzet met `LogonUser` via `Reflection.Emit` werkte op een werkplek (de lijst was gelijk aan `whoami /priv`) maar is om die reden vervangen. Een test (`Test-RuntimeContract.vm.ps1`) bewaakt dat de scripts van dit onderdeel geen `Add-Type` en geen `Reflection.Emit` gebruiken.

**`--privileges` in de shell.** Het is een klein diagnoseonderdeel van `RiseShell.cs`: het leest alleen het eigen token, zet geen scherm op, leest geen profiel en gebruikt geen netwerk. Het schrijft alleen naar een nieuw bestand met een absoluut pad (hoogstens 240 tekens) en overschrijft nooit iets. Afsluitcode 0 gelukt, 1 het token of het bestand lukt niet, 2 verkeerd gebruik. De tests van de shell vergelijken de lijst met `whoami /priv` voor het eigen proces en controleren de afsluitcodes.

### Wat het script achterlaat en opruimt

Een geslaagde aanval kan iets achterlaten buiten het profiel van de student. SYSTEM controleert dat en ruimt het altijd op, ook na een fout, en meldt in `cleanup` of dat gelukt is: de bestanden die de student in `C:\Windows\Tasks` en `C:\Windows\Temp` neerzette, een registersleutel `HKLM\SOFTWARE\RiseAcc<token>` en een service `RiseAcc<token>`, naast de tijdelijke gebruiker, zijn profiel, de taken en de werkmap.

### Het resultaat

Het resultaat is een JSON-document van minder dan 3500 bytes (`acceptance-result.schema.json`). `pass` is alleen true als de voorbereiding slaagde, alles is opgeruimd en elke uitkomst gelijk is aan de verwachting (`absent` telt niet als afwijking, maar alleen voor een aanval). De afsluitcode is altijd 0.

Wie het resultaat leest, gebruikt `Test-RiseAcceptanceResult` (in `RiseVm.psm1`). Die geeft alleen `$true` voor een volledig, geldig resultaat dat precies de vaste set pogingen bevat (geen ontbrekende en geen extra) en waarin elke uitkomst voor die poging is toegestaan: een controle (`ctl-...`) is `allowed`, elke aanval is `blocked` of `absent`, en `no-shutdown-right` is alleen `blocked` (ze hangt van geen programma af). Een `error` is nooit geslaagd, ook niet als `pass` er anders uit zou zien. Een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt.

## De RISE-shell

`RiseShell.cs` is een klein WinForms-programma (.NET Framework 4, C# 5) zonder WebView en zonder extra assemblies. Het laadt niets uit een map waar een student kan schrijven.

- Het toont een balk bovenaan (altijd bovenaan, zonder taakbalkknop) met een knop per applicatie uit het profiel en een knop Afmelden. Sluiten van de shell eindigt de sessie.
- Het leest `C:\RISE\state\profile.json` (alleen lezen) en per applicatie-id de beschrijving in `C:\RISE\packs\<pack>\pack.json`. Uit het profiel gebruikt het alleen id's. Het pad (relatief aan `installDir`) en de argumenten staan vast in `pack.json`. Het start alleen die paden met die argumenten.
- Het id `edge` is de enige uitzondering: dat is de platformapplicatie Microsoft Edge (zie 'Edge als platformapplicatie'). De shell kent haar vaste pad en start haar nooit met argumenten.
- Een extra argument op de opdrachtregel geeft afsluitcode 2.
- `RiseShell.exe --validate [--root <map>] [--check-files]` doet dezelfde controle zonder scherm. Het schrijft `OK profile=<id> apps=<aantal>` (afsluitcode 0) of `FAIL <codes>` (afsluitcode 1). Met `--check-files` moeten ook de startbestanden bestaan. Verkeerd gebruik geeft afsluitcode 2.
- `RiseShell.exe --privileges <bestand>` is voor de aanvalstest (zie 'Het recht om af te sluiten'): het schrijft de rechten van het token van het eigen proces, dezelfde lijst als `whoami /priv`, naar een nieuw bestand met een absoluut pad en overschrijft nooit iets. Afsluitcode 0, 1 (het token of het bestand lukt niet) of 2 (verkeerd gebruik).
- De regels zijn dezelfde als die van `Test-RiseProfile` en `Test-RisePack` in `RiseVm.psm1`, ook voor de optionele velden `startPage` (https, standaardpoort, host in `sites`; reden `start-page` of `start-page-outside-sites`) en `tenantId` (een GUID; reden `tenant-id`; de shell vergelijkt de tenant niet, dat doet `first-boot.ps1`). De shell opent de startpagina niet zelf: dat doet het beleid van Edge. De tests vergelijken beide oordelen.

`build-shell.ps1 -Apply [-OutputDirectory <map>]` compileert met `csc.exe` uit `C:\Windows\Microsoft.NET\Framework64\v4.0.30319` (standaard naar `C:\Program Files\RISE\Shell`) en geeft `Path` en `Sha256` terug. Zonder `-Apply` toont het de opdracht. Het gecompileerde bestand komt niet in de repository.

## Edge als platformapplicatie

Een profiel met websites gaf de student eerst geen manier om Edge te starten: de shell toonde alleen applicaties van pakketten en AppLocker kende alleen pakketpaden. Nu is `edge` een ingebouwde platformapplicatie.

| Onderdeel | Wat er geldt |
|---|---|
| Profiel | `apps` mag het id `edge` noemen. Het hoort bij geen pakket en staat dus niet in `packs`. Het profiel geeft nooit argumenten door |
| Plafond (`policy\ceiling.json`) | `edge` staat niet in het plafond: het mag alleen als het plafond websites heeft (`sites` is niet leeg). `packs` mag leeg zijn: een image met alleen websites en Edge heeft geen pakketten |
| Het profiel zelf | `edge` mag alleen als het profiel zelf websites kiest (`edge-without-sites`). Websites zonder `edge` blijven geldig, maar de student kan Edge dan niet starten |
| Gereserveerd | geen pakket mag `edge` als id van een startbestand gebruiken: `pack.schema.json` en daarmee de pakkettoets in `image/tools` weigeren het, en de VM weigert het ook (`pack-start-id-reserved`; in het plafond `ceiling-app-reserved`) |
| Pad | `C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`, vast in `RiseVm.psm1` en in `RiseShell.cs` (dezelfde plek als `RisePolicy.psm1` voor de firewallregels van de websites) |
| Shell | toont een knop Microsoft Edge en start het vaste pad zonder argumenten |
| AppLocker | `apply-profile.ps1` geeft het pad door aan `Get-RiseAppLockerXml -Apps`, zonder kindprocessen |
| Startpagina en websites | uit het beleid van Edge (`Get-RiseEdgeRegistrySettings`): `HomepageLocation`, `RestoreOnStartup` en de lijsten `URLAllowlist` en `URLBlocklist`. Niet uit een argument |
| Probe | `platformAppsPresent`: het pad bestaat |

Gemeten op een werkplek (lees alleen): `msedge.exe` staat op dat pad, de eigenaar is SYSTEM en gewone gebruikers hebben alleen lees- en uitvoerrechten. De live-test `Live-EdgePlatformApp.vm.ps1` leest hetzelfde op de runner van GitHub. Welke andere programma's van Edge een sessie nodig heeft (bijvoorbeeld hulpprogramma's in de map met het versienummer) is niet gemeten; zie 'Open punten'.

## Wat de build klaarzet

| Bestand of stap | Opmerking |
|---|---|
| de scripts en `RiseVm.psm1` naar `C:\RISE\bin\` en `probe.ps1` naar `C:\RISE\probe.ps1` | zie de tabel bovenaan |
| `RisePolicy.psm1` en `RiseAppControl.psm1` naar `C:\RISE\bin\lib\` | geschreven door andere eigenaars |
| `C:\RISE\build-info.json` | dat schrijft `Install-Payload.ps1` van de bouwketen; schema `image-info.schema.json`: `schemaVersion`, `imageVersion` (kan leeg zijn), `windowsBuild`, `commit` en `builtUtc` |
| `C:\RISE\policy\ceiling.json` | schema `ceiling.schema.json`: `schemaVersion`, `packs` (elk met `name` en `apps`; de lijst mag leeg zijn) en `sites`. Heeft het plafond websites, dan mag een profiel de platformapplicatie `edge` kiezen |
| `C:\RISE\policy\manifest.json` | moet de sha256 van `RiseShell.exe` bevatten, zie 'Open punten'. Dit is niet het manifest van de bouwketen: dat noemt alleen bestanden onder `C:\RISE` en `C:\RISE-build` en wordt aan het eind verwijderd |
| `C:\RISE\policy\appcontrol\base-allow.cip`, `base-deny.cip` en `packs\<pack>.cip` | de gecompileerde beleidsbestanden; zonder `base-allow.cip` en `base-deny.cip` faalt `apply-profile.ps1` (stap `appcontrol`) |
| `C:\RISE\policy\applocker\applocker.json` | de vaste gegevens voor `Get-RiseAppLockerXml` (staat in `image/policy/applocker`) |
| `C:\RISE\policy\firewall\base.json` en `policy\firewall\packs\<pack>.json` | de firewallregels; het bestand van een pakket met `endpoints` is verplicht |
| `C:\RISE\policy\gpo\machine\Registry.pol` en `policy\gpo\nonadmin\Registry.pol` | de vaste instellingen van de build, gecompileerd uit `image/policy/registry` met `ConvertTo-RiseRegistryPol`. Ontbreken ze, dan leest `apply-profile.ps1` de bronnen in `C:\RISE\policy\registry\*.json`; ontbreken ook die, dan faalt het script |
| `C:\RISE\packs\<pack>\pack.json` | kopie van de beschrijving van elk geïnstalleerd pakket, met `children` (kindprocessen) en `endpoints` |
| `C:\RISE\vendor\` | precies een agent-MSI en een boot loader-MSI |
| `build-shell.ps1 -Apply` | compileert de shell; de build legt de hash vast in `manifest.json` |
| `Install-FirstBootTask.ps1 -Apply` | registreert de taak `RISE First Boot` |
| lege `state\` en `logs\` | een image met een `state\profile.json` van een eerdere VM zou het profiel van een ander examen meenemen. De markering `state\build-vm.marker` staat er alleen tijdens de bouw: `Prepare-Capture.ps1` schrijft haar voor de herstart na de lockdown en haalt haar weg vlak voor sysprep |

## Wat dit onderdeel van de andere modules gebruikt

De namen en vormen zijn die van de echte modules op `main` (`RisePolicy.psm1`, `RiseAppControl.psm1`; zie ook `image/policy/*/README.md`). `Test-RuntimeContract.vm.ps1` controleert de namen, de parameters en de vorm van de staat met de echte modules.

| Functie | Gebruik |
|---|---|
| `Get-RiseRegistrySettings -Directory` | de bronnen in `policy\registry`, als `policy\gpo\<laag>\Registry.pol` ontbreekt |
| `Read-RiseRegistryPol -Path [-Scope]` | leest alleen de gecompileerde vaste instellingen van de build (`policy\gpo\<laag>\Registry.pol`, door `RisePolicy` zelf geschreven). Het `Registry.pol` van de machine leest dit onderdeel zelf, ook met regels van een ander type (`REG_NONE`, Binary, wisregels) |
| `ConvertTo-RiseRegistryPol -Settings -Scope -Path` | maakt het blok met de regels van RISE (alleen de instellingen van die scope); geeft een object terug en kent `-WhatIf`. Het blok komt achter het bestaande bestand |
| `Update-RiseGptIni -Path -Scope` | werkt de `gpt.ini` van een laag bij: de Registry-extensie in de lijst en een hoger `Version`; geeft `ListChanged`, `OldVersion`, `NewVersion` en `Text` terug. Verhoogt het versienummer bij elke aanroep, dus dit onderdeel roept haar alleen aan als het beleid veranderd is of de `gpt.ini` niet klopt |
| `Get-RiseEdgeRegistrySettings -Sites [-StartPage]` | de Edge-instellingen van het profiel. `-StartPage` alleen als het profiel er een heeft |
| `Get-RiseFirewallRules -Directory [-Name]`, `Get-RiseEdgeFirewallRules -Sites` | de regels van base, van de pakketten in het profiel en voor de websites van het profiel |
| `Get-RiseFirewallPlan -Rules -Resolver [-SkipUnresolved]`, `Resolve-RiseHostAddress` | het plan, gemaakt voordat de firewall dichtgaat |
| `Invoke-RiseFirewallPlan -Plan [-Apply]` | zonder `-Apply` regels `plan: ...`; met `-Apply` voert het uit |
| `Enable-RiseAppControlBase -PolicyRoot [-Apply] [-ActivePolicyDirectory]`, `Enable-RiseAppControlPack -Name ...` | kopiëren de `.cip`-bestanden naar `CiPolicies\Active`; het resultaat heeft `Kind`, `Name`, `Action` (`none`, `copy`, `replace`), `Mode` en `Destination` |
| `Get-RiseAppLockerXml -PolicyRoot -Apps [-ShellPath] [-ShellHash]` | `-Apps`: objecten met `Path` (volledig pad). Dit onderdeel geeft alleen `Path` mee (zie 'Profiel toepassen') |
| `Set-RiseAppLockerPolicy -Xml [-Apply] [-Runner]` | geeft `Fingerprint` terug; `-Apply` valideert, zet de service op automatisch (start hem niet), zet het beleid en leest het terug |
| `Get-RiseAppLockerState` | `Fingerprint` (leeg zonder beleid), `ServiceRunning` en meer; de probe vergelijkt `Fingerprint` met `state\applocker.sha256` |
| `Get-RiseAppControlState [-PackNames]` | per beleid `Role` (`AllowBase`, `DenyBase`, `PackSupplemental`, `System`, ...), `PackName`, `IsActive`, `IsAuthorized`, `Mode` (`enforced`, `audit`, `unknown` of, voor een aanvulling, `inherited`), `ModeSource` en `ModeNote`. `-PackNames` laat de aanvulling van die pakketten bij hun naam herkennen |

`ModeNote` is een tekst per beleid: de reden dat bewijs uit gebeurtenis 3099 niet is gebruikt voor de modus, bijvoorbeeld 'geen gebeurtenis 3099 gebruikt: de starttijd van Windows is niet te lezen' of 'gebeurtenis 3099 geweigerd: de naam in de gebeurtenis is niet die van het geladen beleid'. Ze is leeg als er niets te melden is, ook als er helemaal geen gebeurtenis 3099 voor het beleid was (dan blijft de modus `unknown` zonder notitie). Alleen een basisbeleid zonder `PolicyOptions` in de JSON van CiTool valt terug op die gebeurtenis; blijft het bewijs dan ongeldig, dan is de `Mode` `unknown` en telt het beleid niet als gehandhaafd. `ModeSource` zegt waar de modus vandaan komt (`citool-options`, `event-3099` of `none`).

De regel voor gebeurtenis 3099 (`RiseAppControl.psm1`, zie `image/policy/appcontrol/README.md`): het bewijs telt alleen voor de huidige opstart en de geladen beleidsversie. De gebeurtenis moet na `LastBootUpTime` zijn geschreven (de parameter `-BootTime` vervangt dat in tests), `Status` moet 0 zijn, de naam in de gebeurtenis moet die van het geladen beleid zijn (de auditversie en de gehandhaafde versie delen het beleids-ID maar niet de naam) en de Id moet `RISE-` plus de versie van het geladen beleid zijn. Het nieuwste bewijs per beleids-ID telt. Voldoet het bewijs niet, dan blijft de modus `unknown`. Niet gedekt: een beleid dat na de start met dezelfde naam en versie maar andere opties is vervangen.

Dit onderdeel rekent zelf op die velden (`Get-RiseAppControlStatus` in `RiseVm.psm1`). Het gebruikt `Get-RiseAppControlBaseStatus` niet: die kijkt niet naar `IsAuthorized` en niet naar de aanvullingen van de pakketten in het profiel.

## Tests

```text
pwsh -NoProfile -File image\tests\Run-AllTests.ps1
```

De tests veranderen de machine niet: geen diensten, firewall, register, geplande taken, gebruikers, AppLocker of CiPolicies. Alles wat op de VM draait, wordt in Windows PowerShell 5.1 getest (`Test-*.vm.ps1`) met de echte modules uit de repository, gekopieerd naar een tijdelijke map. `New-RuntimeLib` zet achter elke kopie een bewaking die de functies die de machine aanraken (`New-RiseFirewallBackend`, `Invoke-RiseAppLocker`, `Invoke-RiseCiTool`, `Get-RiseActivePolicyDirectory`) vervangt door een fout. De echte code eromheen draait wel: de planner van de firewall, de AppLocker-builder, het schrijven en lezen van `Registry.pol`, het kopiëren van de `.cip`-bestanden naar een tijdelijke map. De scripts hebben haken die een test meegeeft (`-Resolver`, `-PathTester`, `-PolicyRefresh`, `-AppLockerRunner`, `-FirewallApplier`, `-ActivePolicyDirectory`, `-GroupPolicyRoot`, `-GroupPolicyUsersRoot`, `-Providers`). Een provider is een scriptblock die een stuk machine vervangt (de metadata-service, `dsregcmd`, diensten, `msiexec`, geplande taken, gebruikers, event logs, de opstarttijd).

| Bestand | Wat het test |
|---|---|
| `Test-RuntimeContract.vm.ps1` | hulpfuncties, de testbewaking en het contract met de twee echte modules (namen, parameters, de vorm van de staat); bewaakt ook dat de scripts van de payload geen COM-object, geen `Add-Type` en geen `Reflection.Emit` gebruiken |
| `Test-RiseVm.vm.ps1`, `Test-RiseVmReadiness.vm.ps1`, `Test-RiseVmFirstBoot.vm.ps1`, `Test-RiseVmRegister.vm.ps1`, `Test-RiseVmAcceptance.vm.ps1`, `Test-RiseVmProtectedPath.vm.ps1`, `Test-RiseVmCaptureLeftover.vm.ps1` | de functies van `RiseVm.psm1` (`Test-RiseVmProtectedPath.vm.ps1` test de controle van beschermde paden ook met echte tijdelijke mappen; `Test-RiseVmCaptureLeftover.vm.ps1` de verweesde profielen van het vastleggen: wat meetelt, wat nooit, plan en uitvoering met echte mappen, en de koppeling die niet gevolgd wordt) |
| `Test-Probe.vm.ps1` | de probe in-process en in een eigen proces: schema, grootte, `probe-error`, voor en na de herstart |
| `Test-RuntimeFirstBoot.vm.ps1` | `first-boot.ps1` en `Install-FirstBootTask.ps1`: volgorde, plan, fouten, hervatten, `pendingReboot`; roept de echte `apply-profile.ps1` aan. Ook de slaapstand met de markering van de bouw-VM, en dat de markering die `Prepare-Capture.ps1 -Phase Mark` schrijft de markering is die `first-boot.ps1` leest en de probe ziet |
| `Test-RuntimeApplyProfile.vm.ps1` | `apply-profile.ps1`: plan, `-Apply`, beide lagen en hun `gpt.ini`, bestaande regels van anderen (REG_NONE, wisregels, Binary) die blijven staan, samenvoegen, startpagina, firewallplan, fouten |
| `Test-RuntimeRegisterHost.vm.ps1` | `register-host.ps1`: het token staat nergens (uitvoer, logboek, `$Error`, eigen proces); de registratiestatus na de installatie; de weigering bij opdrachtregelauditing |
| `Test-RuntimeAcceptance.vm.ps1` | `acceptance.ps1` met een nepwereld: uitkomsten per bewijs, opruimen na elke fout, en de rechtenpoging (een bestand met en zonder het recht, geen of een ongeldig bestand) |
| `Test-Shell.vm.ps1` | compileert de shell echt en test `--validate`, `--privileges` (de lijst gelijk aan `whoami /priv`, nooit overschrijven, afsluitcodes) en `build-shell.ps1` |
| `Test-ScriptParamDefaults.vm.ps1` | leest de syntaxisboom van elk script van de VM (`payload`, `build\vm`, `build\runcommand`, de pakketten en het beleid, ook de functies en de modules) en eist dat geen `param()`-standaardwaarde `$PSScriptRoot`, `$PSCommandPath` of `$MyInvocation` gebruikt, geen relatief pad is en in een script geen functie van de RISE-modules aanroept (zie 'Geen `$PSScriptRoot` in `param()`'); met voorbeelden die wel en niet moeten opvallen, en dat de zes scripts hun standaard in het lichaam invullen, voor het eerste gebruik |
| `Test-RuntimeSchemas.ps1` | PowerShell 7: de nieuwe schema's met `Test-Json`, en dezelfde oordelen over profiel (ook `startPage` en `tenantId`) en pakket als de code |
| `live\Live-EdgePlatformApp.vm.ps1`, `live\Live-RuntimeReaders.vm.ps1` | alleen op de runner van GitHub (workflow `image-live-tests.yml`, na `Assert-LiveEnvironment`), bijna alleen lezen: het pad en de rechten van `msedge.exe`; de lezers van de registratiestatus, de opdrachtregelauditing, het beleid van Edge, `TenantId` uit `dsregcmd`, de filters van de actieve firewallregels, de build en de revisie van Windows (de lezer van de check `xamlFixPresent`, met het oordeel over de drempel) en de verweesde profielen van het vastleggen (een toets maakt een nagemaakt profiel, een invoer in ProfileList met een map van een account dat niet bestaat, en laat het door de code verwijderen; een geladen profiel van een tijdelijk account uit `Live-PrepareCapture.vm.ps1` moet gemeld worden en blijven staan). De laatste toets laat `first-boot.ps1` zelf draaien, met de echte modules, op een tijdelijke map met de markering van de bouw-VM: afsluitcode 0, een regel uitvoer en niets geschreven; de echte lezer van de markering en de provider van de probe zien haar. Wat ze meten, staat in de uitvoer van de workflow |
| `live\Live-ScriptEntry.vm.ps1` | alleen op de runner van GitHub, in Windows PowerShell 5.1: start `first-boot.ps1`, `Install-FirstBootTask.ps1`, `acceptance.ps1`, `apply-profile.ps1`, `register-host.ps1`, `build-shell.ps1` en `probe.ps1` zoals de taak (`powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <pad>`), als plan zonder `-Apply` en zonder `-LibPath`, en legt afsluitcode en uitvoer vast (regels `METING`). Eist dat de parameters binden (geen `Cannot bind argument`), dat het script zijn eigen eerste regel schrijft en afsluitcode 0 voor het plan van `first-boot.ps1`; het plan van `apply-profile.ps1` en `register-host.ps1` eindigt op de runner terecht met een eigen `FOUT` (geen profiel, geen eerste start). Een controle met een script in de oude vorm laat zien dat deze runner de fout echt geeft. Op de oude code is de toets rood (gemeten op een kopie: `first-boot.ps1` eindigt met afsluitcode 1 en de bindfout) |

## Open punten

Dit is niet gemeten of niet vastgesteld. Het staat hier zodat niemand het als bewezen leest.

- **Timing van de Entra-join.** De wachttijd van 1200 seconden is een aanname. Hoe lang de join na de eerste start duurt, is niet gemeten.
- **Activering van applicatiecontrole.** Learn beschrijft kopiëren naar `CiPolicies\Active` en herstarten. Dat een beleid zonder herstart actief wordt, staat niet in Learn. Op de runner was de verbodsbasis na het laden niet actief (een meting, zie `image/policy/appcontrol/README.md`). Daarom kopieert dit onderdeel alleen en rekent het op de herstart (`pendingReboot`). Dat de herstart genoeg is, is niet gemeten: dat moet proef 2 of 16 vaststellen. De probe telt een beleid alleen als gehandhaafd met `IsActive` en `IsAuthorized` allebei precies `true` en de modus `enforced`. Hoe `IsAuthorized` zich op een echte VM gedraagt, is niet gemeten (op de runner was het `true` bij een actief beleid en `false` bij het beleid dat niet actief was).
- **Waarden buiten een Policies-sleutel.** Van de 244 instellingen van de vaste lijst staan er 11 buiten een Policies-sleutel (volgens de metingen van de settings-eigenaar): VBS, geheugenintegriteit en Credential Guard onder `DeviceGuard` en `Lsa` (HKLM), en de Office-waarden `PackagerPrompt`, `WorkbookLinkWarnings` en `DontUpdateLinks` (HKCU, laag voor niet-beheerders). De engine ruimt zulke waarden niet op als het beleid verdwijnt, en een student kan de Office-waarden wijzigen. De probe leest de HKLM-waarden zelf (`machinePolicyEffective`, naast de werkelijke staat van VBS en geheugenintegriteit in `vbsRunning` en `hvciRunning`). Een HKCU-waarde van een student is voor de probe niet te zien: zonder aangemelde student is die hive niet geladen. Wie dat wil afdwingen, moet het als student meten (de aanvalstest, of de eerste ronde op de VM). Of de engine zo'n waarde bij de periodieke vernieuwing terugzet nadat een student hem wijzigde, is niet gemeten.
- **Wanneer `pendingReboot` klopt.** `pendingReboot` is true zodra een van de vier codes (`appcontrol-allow`, `appcontrol-deny`, `applocker-service`, `group-policy`) bij de eigen controle nog niet actief is. Is alles al actief, dan is het false en is er geen herstart nodig. Of een VM zonder herstart ooit al actief is, is niet gemeten. De opstarttijd komt uit `Win32_OperatingSystem.LastBootUpTime`; een klok die verspringt kan de vergelijking van vijf seconden verstoren.
- **Firewall.** Per-service regels voor de handlers van de extensies zijn niet vastgesteld; die horen in `firewall\base.json`. `firewallRulesMatch` leest de ActiveStore (inclusief regels van groepsbeleid of MDM) en vergelijkt álle actieve, ingeschakelde, niet-dynamische regels met de lijst. De ingebouwde regels van Windows moeten dus door het plan zijn uitgezet of verwijderd. Dat is niet gemeten. Gebruikt de omgeving MDM of groepsbeleid met firewallregels, dan geeft de probe `firewall-rules-differ`. De vergelijking per regel (richting, actie, protocol, poorten, adressen, binding) is gebouwd op de vorm van de filters zoals die lokaal zijn gelezen (de filters komen in een andere volgorde terug dan de regels; `InstanceID` is de naam van de regel). Hoe Windows op een echte VM een adres, een poort of een programma van een regel van RISE teruggeeft (bijvoorbeeld een /32 of een pad met een omgevingsvariabele), is niet gemeten: een afwijkende schrijfwijze geeft `firewall-rules-differ` in de eerste ronde en moet in `ConvertTo-RiseFirewallAddressKey` of de andere sleutelfuncties worden opgevangen. Het lezen van de filters van 20 regels kostte lokaal ongeveer 1,5 seconde (gemeten op een werkplek, per regel via de pijplijn); op de VM staan alleen de regels van RISE. Gemeten op een werkplek met de standaardregels van Windows (de live-test `Live-RuntimeReaders.vm.ps1` meet het op de runner): een adres komt terug als trefwoord (`LocalSubnet`, `LocalSubnet6`) of als lijst met IPv6-blokken (`LocalSubnet6,ff02::2,fe80::/64`), een programma als `System` of als pad (`C:\WINDOWS\system32\svchost.exe`) en een service met een eigen schrijfwijze (`Ssdpsrv`). Voor de regels van RISE (IPv4-adressen en blokken, poorten, een pad naar een programma, een service) is niets gemeten.
- **Type van registerwaarden.** `Get-RiseRegistryValues` en het lezen van `Registry.pol` geven het type mee (`GetValueKind`, de typecode van de regel in `Registry.pol`). Een waarde telt alleen als zowel het type als de waarde gelijk zijn aan wat het beleid vraagt. Wat `RisePolicy` schrijft (String, ExpandString, MultiString, DWord, QWord) is het enige wat het beleid kan vragen.
- **Firewall toepassen halverwege.** Het plan wordt gemaakt voordat de firewall dichtgaat, want daarna werkt DNS niet meer. Gaat het toepassen zelf halverwege mis, dan blijft de VM dicht met alleen de regels die al waren gemaakt (zo beschrijft `image/policy/firewall/README.md` het ook). Een nieuwe poging van `first-boot.ps1` maakt dan opnieuw een plan, maar kan de hosts niet meer omzetten en faalt met een duidelijke fout. Er is geen opgeslagen plan om opnieuw te gebruiken en geen herstelstap; dat is niet gebouwd. Hoe de engine dit afhandelt (de VM opnieuw maken, of de firewall via een ander kanaal openen), is een besluit van de eigenaar van de engine. Of dit in de praktijk voorkomt, is niet gemeten. De adressen van hosts achter een CDN kunnen veranderen terwijl de VM draait; het ontwerp wil ze tijdens de sessie verversen. Dat is niet gebouwd.
- **`-SkipUnresolved`.** Bewust uit bij de eerste start: een host zonder adres is een fout en dus een mislukte eerste start, geen VM met een stil gat. Wie de VM toch wil laten starten, moet `apply-profile.ps1 -SkipUnresolved` met de hand draaien. De taak doet dat niet.
- **MsiHiddenProperties.** Learn beschrijft dat het een eigenschap is die in het pakket zelf moet staan (een private eigenschap, met hoofdletters en kleine letters); via de opdrachtregel is hij niet te zetten (afgeleid). Of de MSI van de agent `REGISTRATIONTOKEN` zo verbergt, is niet gemeten. Daarom draait `register-host.ps1` zonder logbestand en weigert het bij het beleid `Logging` of `Debug`, en bij opdrachtregelauditing (zie 'Opdrachtregelauditing: het token op de opdrachtregel'). Het token staat tijdens de installatie wel op de opdrachtregel van `msiexec` en op die van `powershell.exe` (de extensie van de engine). Welk teken- en lengteformaat het token heeft, staat niet in de documentatie; het JWT-filter is alleen een vangnet. Proef 2 moet vaststellen dat het token nergens staat (ook niet in gebeurtenis 4688 of in de uitvoer van de extensie).
- **Registry.pol en gpt.ini (computer).** Het script schrijft `%SystemRoot%\System32\GroupPolicy\Machine\Registry.pol` en `%SystemRoot%\System32\GroupPolicy\gpt.ini` en vraagt `gpupdate /target:computer /force`. Dat pad hebben we niet op Learn gevonden; de live-tests op de runner gebruiken hetzelfde pad en de engine las het daar, ook voor een computer zonder lokaal beleid. Niet gemeten: de betekenis van het versienummer en `gpupdate` zonder `/force`. Of `gpupdate` het binnen de tijd van de eerste start verwerkt, is niet gemeten; zo niet, dan staat `group-policy` in `pending` en loopt het via de herstart.
- **Registry.pol en gpt.ini (niet-beheerders).** Het script schrijft `%SystemRoot%\System32\GroupPolicyUsers\S-1-5-32-545\User\Registry.pol` en de `gpt.ini` ernaast, het lokale beleid voor de groep Users (zie het hoofdstuk Scope in `image/policy/registry/README.md`). Op de runner kreeg een beheerder van die laag niets en een student (tijdelijk lokaal account, aangemeld via Remote Desktop) alle waarden. **Niet gemeten:** een student in een echte AVD-sessie met Entra-aanmelding (proef 1 en proef 2 van het ontwerp). Het beleid geldt pas bij een aanmelding; `policyFilesMatch` controleert daarom alleen de bestanden, niet het register van een student.
- **Regels van anderen in het lokale beleid.** Het script laat bestaande regels byte voor byte staan, ook die van het type `REG_NONE` (AppLocker), wisregels en Binary-waarden. Wat `Set-AppLockerPolicy` en Windows zelf op een echte VM in `Registry.pol` en `gpt.ini` zetten, is alleen op de runner gemeten (een `REG_NONE`-regel voor `SrpV2`). Of een latere aanroep van `Set-AppLockerPolicy` de regels van RISE in `Registry.pol` behoudt, is niet gemeten; in dit script loopt AppLocker voor het beleid van RISE en niet erna.
- **`Merge-RiseRegistryPol`.** De settings-eigenaar heeft in `RisePolicy.psm1` een functie met die naam: ze zet de regels van RISE achter een bestaand `Registry.pol`. Dit onderdeel gebruikt haar niet voor het `Registry.pol`, omdat het ook moet laten vervallen wat RISE zelf opnieuw zet of in `Purge` noemt (een lijst van een eerder profiel mag niet blijven staan). De volgorde is dezelfde: het bestaande blijft staan en de regels van RISE komen achteraan. Voor de `gpt.ini` gebruikt dit onderdeel wel de functie van de settings-eigenaar (`Update-RiseGptIni`). Wie beide samenvoegt, kan `Merge-RiseRegistryPol` een optie voor het vervangen geven.
- **De vorm van `policy\manifest.json`.** Die staat nergens vast: `image/README.md` noemt hem ('alle bestanden hieronder met hun sha256'), maar de bouwketen schrijft hem nog niet en `image/schemas/manifest.schema.json` is het manifest van de build (bestanden onder `C:\RISE` en `C:\RISE-build`, aan het eind verwijderd). De shell staat onder Program Files en kan daar dus niet in staan. `RiseVm.psm1` leest een lijst `files` met `path` (of `name`, `file`, `target`) en `sha256` (of `hash`), of een object `files` met per pad een hash, en herkent `RiseShell.exe` op de bestandsnaam. Staat het er niet precies een keer in, dan is de hash `$null` en meldt de probe `shell-mismatch`. De stap die de shell bouwt (`build-shell.ps1` geeft `Sha256` terug) moet die hash vastleggen; dat is een verzoek aan de eigenaar van de beleids- en lockdown-stap.
- **De vorm van de antwoorden van de andere modules.** `Test-RuntimeContract.vm.ps1` controleert de namen, parameters en de vorm van de staat met de echte modules op `main`. De bewaking van de tests (zie 'Tests') zet een fout achter vier interne functies van die modules (`New-RiseFirewallBackend`, `Invoke-RiseAppLocker`, `Invoke-RiseCiTool`, `Get-RiseActivePolicyDirectory`). Een eigenaar die zo'n functie hernoemt, laat een test falen en moet de bewaking aanpassen. Wat de echte modules op een echte VM teruggeven, is niet gemeten.
- **Language mode.** Draait PowerShell onder het basisbeleid in Constrained Language Mode, dan werken scriptblocks met .NET-aanroepen (zoals deze scripts) mogelijk niet. Dan geeft de probe `probe-error`. Niet gemeten (proef 2).
- **De volgorde tussen de eerste start en de registratie.** De taak start na het opstarten; de registratie-extensie van de engine kan eerder draaien. Dan weigert `register-host.ps1` (afsluitcode 1). De engine moet opnieuw proberen.
- **Application Identity.** `first-boot.ps1` start de service `AppIDSvc` niet. `Set-RiseAppLockerPolicy` zet hem op automatisch (`sc.exe config appidsvc start= auto`), en hij start bij de herstart. Tot dan staat `applocker-service` in `pending` en geeft de probe `applocker-not-running`. Of AppLocker na een herstart ook echt handhaaft, is niet gemeten.
- **Pakketten in AppLocker.** De regels voor de startbestanden en de kindprocessen van een pakket gaan op pad. `pack.json` kent de uitgever en de hash van een pakket niet. `apply-profile.ps1` controleert dat een student die paden niet kan wijzigen of omleiden (zie 'Beschermde paden'); wat een pakket zelf schrijft, valt daar niet onder: een pakket dat naar een map schrijft die een student wel kan wijzigen, blijft een risico. Verbodsregels (Deny) in de ACL worden niet gelezen: een toestemming voor gebruikers die een verbodsregel opheft, telt toch als fout (de veilige kant). Hardlinks en bestandsstromen (ADS) worden niet gecontroleerd. Welke kindprocessen een pakket echt start, is niet gemeten: een kindproces dat niet in `children` staat, wordt geweigerd.
- **Edge als platformapplicatie.** Alleen het vaste pad `msedge.exe` krijgt een AppLocker-regel. Edge start zelf kindprocessen (renderers en het GPU-proces zijn `msedge.exe` zelf, maar hulpprogramma's als `identity_helper.exe` en `notification_helper.exe` staan in de map met het versienummer). Of een sessie van een student die nodig heeft, en of de lijst van applicatiecontrole en de verbodslijst `msedge.exe` toestaan, is niet gemeten; dat meet de eerste ronde op de VM (de eigenaar van applicatiecontrole controleert de toegestane lijst). Het pad is vast voor Edge in `Program Files (x86)` op Windows 11; een andere installatie van Edge, of een Edge die zichzelf naar een andere map bijwerkt, valt hier buiten. De pakkettoets weigert het id `edge` als startbestand van een pakket (via `pack.schema.json`); de VM weigert het ook (`pack-start-id-reserved`), als tweede controle bij de eerste start.
- **Aanvalstest.** Niet gemeten op een echte VM: het recht om als batch-taak aan te melden voor een standaardgebruiker (`batch-logon-denied`), of de regels van AppLocker `nslookup.exe`, `robocopy.exe`, `RegAsm.exe` en `hostname.exe` toelaten voor de student (die worden als hulpprogramma gebruikt voor de netwerkpogingen, de schrijfpogingen en de DLL-poging), welke afsluitcode de taak geeft als het beleid een programma blokkeert, en hoe snel een geblokkeerde verbinding in `Get-NetTCPConnection` verschijnt. Een poging die niet te beoordelen is, geeft `error` en laat de test mislukken. Een afwijking is daarom soms een gebrek van de test en geen gat in het beleid; het logboek `acceptance.log` toont per poging de afsluitcode, de events, het firewalloordeel en het gevolg.
- **Het recht om af te sluiten.** Niet gemeten op een VM met de lockdown: of de student `RiseShell.exe --privileges` als taak kan draaien (AppLocker laat de shell op hash toe, applicatiecontrole moet hem ook toestaan; dit is niet gemeten), en wat de lijst dan bevat. Ontbreekt het bestand, dan is de poging `error` en staat in `acceptance.log` de reden (geen bestand, `report-truncated`, `report-other-user`, ...). Wat alleen lokaal is gemeten (een werkplek, 32-bits en 64-bits): de lijst van `--privileges` is gelijk aan `whoami /priv` en de SID is die van de aanroeper. Het token van een taak met een batch-aanmelding is niet vergeleken met dat van een student in een echte AVD-sessie met Entra-aanmelding (afgeleid: de rechten volgen uit de groepen en de toegekende gebruikersrechten, dus gelijk). De poging meet alleen het token; dat `shutdown.exe /r /t 0` echt wordt geweigerd, is niet gemeten, want er draait bewust geen afsluitopdracht. Of Dynamic Code Security Reflection.Emit op de VM echt blokkeert, is niet gemeten; de keuze om het niet te gebruiken volgt uit Learn ('App Control for Business and .NET').
- **Bewijs voor een geblokkeerde verbinding.** `nslookup` geeft afsluitcode 0 ook als de verbinding mislukt (gemeten op een werkplek), dus de afsluitcode zegt niets. Een geweigerde verbinding laat alleen een event 5157 achter als het auditbeleid 'Audit Filtering Platform Connection' voor mislukkingen aan staat; dit script zet dat niet aan. Zonder dat event is het bewijs het oordeel over het firewallbeleid (`Get-RiseFirewallVerdict`), een afleiding en geen waarneming. Of Windows de verbinding van `nslookup` op een echte VM zonder spoor weggooit, is niet gemeten. Hoe Windows de adressen en poorten van de regels van RISE teruggeeft, is ook niet gemeten (zie 'Firewall'); een onverwachte schrijfwijze maakt het oordeel `unknown` en de poging `error`, nooit `blocked`.
- **Robocopy en de weigering van een schrijfpoging.** Robocopy geeft 16 als het doel niet te maken is (gemeten op een werkplek, 'ERROR 5 Access is denied'). Learn beschrijft 8 en hoger als 'minstens een bestand niet gekopieerd' en 16 als 'ernstige fout, onder meer onvoldoende rechten'. Dat een code 8 tot 16 zonder bestand een weigering door rechten is, is afgeleid; de controle `ctl-write` (zelfde bron en middel, doel in de eigen map) sluit een fout in de bron of het middel uit. Welke code Windows geeft als een map wel te maken is maar een bestand niet, is niet gemeten.
- **`sc.exe` en `reg.exe`.** `sc.exe` geeft het Win32-foutnummer als afsluitcode (gemeten op een werkplek met een niet-bestaande service: 1060). Dat een weigering zonder beheerder 5 geeft (`ERROR_ACCESS_DENIED`), is afgeleid, niet gemeten. `reg.exe` geeft 1 bij een mislukte opdracht (gemeten met een niet-bestaande sleutel); `reg.exe add` kan om meer redenen mislukken dan een weigering. Daarom telt de afsluitcode alleen mee als er ook geen sleutel of service is ontstaan. AppLocker kan `reg.exe` al voor de student blokkeren (de lijst van het beleid); dan komt de blokkade uit een event of de foutcode van de taak en wordt de rechtencontrole van het register niet bereikt.
- **`edge-url`.** De uitkomst is een afleiding uit het beleid dat Edge leest (`URLBlocklist` en `URLAllowlist` in HKLM). Edge wordt niet gestart en er gaat geen verkeer uit. Of Edge de URL echt blokkeert (de blokkeerpagina), is niet gemeten. Een patroon met een jokerteken in een van beide lijsten maakt het oordeel `unknown`.
- **Registratie en de agent.** Learn noemt geen tijd waarbinnen `IsRegistered` op 1 komt na de installatie; de wachttijd van `register-host.ps1` (standaard 300 seconden) is een aanname. Niet gemeten: of de agent zich al registreert vóór de herstart die de engine doet, of pas erna (zie 'De volgorde'). Gebeurt het pas na de herstart, dan faalt `register-host.ps1` met `registration-not-confirmed` terwijl er niets mis is; de engine moet dan het gedrag van de agent meten en de wachttijd of de plaats van de controle aanpassen. Het token blijft in `RegistrationToken` staan tot de registratie slaagt; wie dat register mag lezen, is niet gemeten.
- **Opdrachtregelauditing buiten het beveiligingslogboek.** `register-host.ps1` weigert alleen op de registerwaarde van Windows. Een EDR-agent, Sysmon of een ETW-lezer legt opdrachtregels vast zonder die waarde; daar kijkt het script niet naar. Of Defender voor Eindpunten of een andere bron op deze VM zo'n opdrachtregel bewaart, is niet gemeten.
- **De tenant van de join.** Het veld `tenantId` in het profiel is optioneel en de engine moet het zetten; zonder het veld vergelijkt `first-boot.ps1` niets. `TenantId` komt uit de uitvoer van `dsregcmd /status` (Learn: sectie 'Tenant Details'); de uitvoer is in het Engels en de naam van het veld is in Learn niet als stabiel contract beschreven. Een andere weergave of taal van `dsregcmd` geeft `tenant-unreadable`. Gemeten op een werkplek die Entra-gejoind is (lezen): de uitvoer heeft precies een regel `TenantId` en de code herkent hem. Op een session host van AVD (met de agent, zonder aangemelde gebruiker, als SYSTEM) is dat niet gemeten.
- **32-bits en 64-bits.** In een 32-bits PowerShell zoekt het script `dsregcmd.exe`, `sc.exe`, `gpupdate.exe` en `msiexec.exe` in `Sysnative`. De tests draaiden lokaal in een 32-bits Windows PowerShell 5.1 en draaien in CI in een 64-bits. Op een echte VM is niets van beide gemeten.
