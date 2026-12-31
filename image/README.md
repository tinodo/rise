# Het veilige examenimage

Deze map bevat de code voor het Windows 11-image waarin een student een examen maakt, op Azure Virtual Desktop (AVD). De pipeline bouwt het image, standaard (`buildMethod` `vm`) op een eigen bouw-VM die met Run Command wordt aangestuurd, en als keuze (`buildMethod` `aib`) met Azure VM Image Builder. Een Compute Gallery bewaart het. Een instelling voegt zelf applicaties toe, zoals MATLAB, met een applicatiepakket.

Status: in aanbouw, maar in Azure gebouwd en gemeten (31 december 2026). De versies 2026.12.10 tot en met 2026.12.18 zijn gebouwd in de gallery `rise_exam_primary` (definitie `rise-win11-exam`, westeurope, 3 replica's), alle negen gehandhaafd: de toegestane lijst, de verbodsbasis en AppLocker. Op 31 december 2026 zijn .10 tot en met .16 op besluit van de eigenaar verwijderd; er staan nu nog .17 en .18. De aanbevolen versie is 2026.12.18, door de maandelijkse workflow zonder goedkeuring gebouwd uit de referentieconfiguratie (`image/config/rise-exam-reference.json`): Office, Windows Update, NVMe en twee doelregio's (westeurope met 3 replica's en swedencentral met 1, in beide Completed) samen, met hosts die zelf niet bijwerken en firewallregels op naam, alles groen, de bouw duurde 68,2 minuten (met de test ongeveer 110), geschat EUR 0,74 [GEMETEN run 52903238650]. Op een verse VM uit de gallery (Entra-join, eerste start, herstart) meldt de probe `ready` true zonder redenen (alle checks slaagden; in 2026.12.17 zijn het er 29), blokkeert de kanarie van het image een student 63 s (2026.12.12), 71 s (2026.12.13), 61 s (2026.12.14), 68 s (2026.12.15, op NVMe), 66 s (2026.12.16, op NVMe), 66 s (2026.12.17, op NVMe) en 65 s (2026.12.18, op NVMe) na het opstarten en geeft de aanvalstest als student 37 geblokkeerd, 6 toegestaan (controles), 3 afwezig en 0 afwijkend, met 0 gebeurtenissen 3077 voor het platform. De firewall staat na de eerste start dicht en 27 van 27 Run Commands slaagden daarna [GEMETEN run 52459684480, 52470506762, 52503587792, 52568383488, 52612572441, 52798503683 en 52903238650]. Versie 2026.12.13 bevat het Office-pakket. Versie 2026.12.14 is gebouwd met Windows Update: drie passes met 3, 2 en 0 geinstalleerde updates en 0 mislukt, de stap duurde 4,8 minuten en de run 59,3 minuten; de Windows-build bleef 26200.10251, dus er was geen cumulatieve update [GEMETEN run 52503587792; AFGELEID uit de revisie]. In de referentiebouw gaf Windows Update 3, 2 en 0 geinstalleerde updates in versie 2026.12.16 en 3, 1 en 0 in 2026.12.17; versie 2026.12.18 kreeg vier passes met 0, 3, 1 en 0 (geen cumulatieve update; de titels staan in `image/build/README.md` en in de samenvatting van de bouw) en kwam Office erna. Versie 2026.12.15 is de eerste met NVMe: de definitie heeft `DiskControllerTypes` `SCSI, NVMe` vanaf 2026.12.15 en een test-VM `Standard_D4s_v6` startte op NVMe (BusType `NVMe`, `stornvme` draait, `IoTimeoutValue` 240) met `ready` true, de kanarie op +68 s, 0 gebeurtenissen 3077 voor het platform en een aanvalstest met 37 geblokkeerd, 6 toegestaan, 3 afwezig en 0 afwijkend [GEMETEN run 52568383488]; de versies .10 tot en met .14 waren alleen SCSI [AFGELEID uit `startsAtVersion`]. De AVD-agent registreerde de host (proef van de RISE-kern, run 52437452079; en op een `Standard_D4as_v6` met NVMe uit 2026.12.15, run 52605258491: Available, ook na een herstart); de monitoringagent (Geneva) installeert niet onder de gehandhaafde lijst. Niet gemeten: een echte studentaanmelding in AVD (ook op een v6-VM), een Edge-sessie (in AVD en op NVMe), MATLAB, de herstelknop onder een gehandhaafde lijst, de weg van een cumulatieve update in Windows Update (met een herstart door Windows zelf), een apart tweede gallery als standby (niet gebouwd; twee doelregio's in een gallery zijn wel gemeten), een AVD-host op een v7-VM, latere zelfupdates van de AVD-agent met andere ondertekenaars en of de adressen van toegestane sites tijdens een lange sessie meeveranderen (zie `image/build/README.md` en `docs/image/`). Het ontwerp (versie 1.1 van 21 december 2026) staat bij de eigenaar. Waar iets niet gemeten is, staat het als open punt in de beschrijving van de map waar het hoort.

Lees eerst `image/AGENTS.md`: daar staan het eigendom van de paden en de samenwerking met de RISE-sessie.

## Indeling

| Map | Inhoud | Wie draait het |
|---|---|---|
| `image/schemas/` | JSON-schema's: het contract tussen de onderdelen | tests |
| `image/examples/` | Voorbeeld van een configuratie en van een profiel | tests |
| `image/policy/` | Bronnen en generatoren voor applicatiecontrole, AppLocker, firewall en het beleid van Windows, Office en Edge | repository, build |
| `image/payload/` | Wat in het image komt: scripts voor de VM, de RISE-shell | VM |
| `image/packs/` | Applicatiepakketten | build |
| `image/bicep/` | Gallery, image-definitie, bouwnetwerk en Image Builder-sjabloon | pipeline |
| `image/build/` | Scripts voor de build en voor de pipeline | build, pipeline |
| `image/tools/` | Hulpmiddelen: toets van pakketten, generatoren | repository |
| `image/tests/` | Tests zonder Azure | CI |

## Wat waar op de VM staat

Dit is het contract tussen wat de build klaarzet en wat de VM bij de eerste start doet. De bouwstappen schrijven alleen bestanden. Wat live moet gaan, activeert `first-boot.ps1` bij de eerste start van een nieuwe VM.

```text
C:\RISE\                         SYSTEM en beheerders schrijven; gebruikers lezen en voeren uit
  probe.ps1                      koppelpunt met de core, vast pad; schrijft één JSON-document
  bin\first-boot.ps1             draait bij het opstarten tot de eerste start klaar is
  bin\register-host.ps1          registreert de host bij AVD; de extensie van de engine roept het aan
  bin\apply-profile.ps1          past het profiel toe; first-boot.ps1 roept het aan
  bin\lib\RiseVm.psm1            gemeenschappelijke functies van de VM: staat, logboek, controles
  bin\lib\RisePolicy.psm1        schrijvers en planners: Registry.pol, AppLocker, firewall, Edge
  policy\                        beleid dat de build klaarzet
    manifest.json                alle bestanden hieronder met hun sha256
    ceiling.json                 het plafond: packs, apps en sites van dit image
    appcontrol\base-allow.cip    eerste basisbeleid: de toegestane lijst
    appcontrol\base-deny.cip     tweede basisbeleid: de verbodslijst
    appcontrol\packs\<pack>.cip  aanvulling per pakket, pas actief als het profiel het kiest
    applocker\base.xml           AppLocker-regels voor de groep studenten, zonder apps
    applocker\apps\<pack>.xml    toestemmingsregels voor de startbestanden van een pakket
    firewall\base.json           firewallregels voor het systeem (schema: firewall.schema.json)
    firewall\packs\<pack>.json   eindpunten van een pakket
    gpo\machine\Registry.pol     beleid voor de computer
    gpo\nonadmin\Registry.pol    beleid voor de laag niet-beheerders (S-1-5-32-545)
  packs\<pack>\pack.json         kopie van de beschrijving van een geïnstalleerd pakket
  vendor\                        de MSI's van de AVD-agent en de boot loader (build-stap vendor); register-host.ps1 controleert ze
  state\                         alleen SYSTEM schrijft
    profile.json                 het toegepaste profiel
    first-boot.json              stappen en uitkomst van de eerste start
    enforcement.json             de kanarie bij het opstarten: heeft AppLocker in deze opstart een student geweigerd (schema: enforcement-state.schema.json)
    build-vm.marker              alleen op de bouw-VM, tussen de fase Mark en sysprep; nooit in het image
  logs\                          alleen beheerders; nooit het registratietoken
C:\Program Files\RISE\Shell\RiseShell.exe    de RISE-shell
```

De bronnen voor beide `Registry.pol`-bestanden zijn lijsten die volgen op `registry.schema.json`. De RISE-shell en alles onder `C:\RISE` zijn alleen door SYSTEM en beheerders te wijzigen. De shell staat onder Program Files en AppLocker laat hem toe op hash.

In de repository heten de mappen anders dan op de VM. De publicatiescan slaat mappen met de naam `bin` over, dus die naam komt in de repository niet voor.

| In de repository | Op de VM |
|---|---|
| `image/payload/probe.ps1` | `C:\RISE\probe.ps1` |
| `image/payload/scripts/*.ps1` | `C:\RISE\bin\` |
| `image/payload/scripts/lib/*.psm1` | `C:\RISE\bin\lib\` |
| `image/payload/src/*.cs` | `C:\RISE\bin\src\` (de bron van de hulp-exe van de launcher; `Build-LaunchHelper.ps1` compileert hem naar `C:\RISE\bin\RiseLaunchHelper.exe`, dat op hash op de toegestane lijst staat) |
| `image/payload/shell/` | de bron van de RISE-shell; de build compileert hem naar `C:\Program Files\RISE\Shell\` |
| uitvoer van de generatoren in `image/policy/` | `C:\RISE\policy\` |
| `image/packs/<pack>/` | de build installeert het pakket; `pack.json` komt als kopie in `C:\RISE\packs\<pack>\` |

## Wat de VM bij de eerste start doet

Volgorde, zoals het ontwerp die vastlegt:

1. Wachten op de Entra-join (de extensie `AADLoginForWindows`).
2. Het profiel één keer lezen uit de userData van de VM (de metadata-service), voordat de firewall dichtgaat, en wegschrijven naar `state\profile.json`.
3. Het profiel toepassen: alleen de aanvullingen van de pakketten in het profiel activeren, de AppLocker-regels opnieuw maken met alleen die applicaties, de websitelijst van Edge schrijven, de firewall op standaard-dicht zetten met alleen de regels van die applicaties, WinRM uit en de regels van Image Builder weg.
   Daarna bewijst de eerste start dat AppLocker dat beleid heeft omgezet (de omgezette bestanden `Appx`, `Exe`, `Msi` en `Script` in `System32\AppLocker`, nieuwer dan het begin van stap 4; een melding 8001 telt niet): draait `AppIDSvc` niet, dan start het haar, en blijft de omzetting uit, dan loopt een herstelladder (de taak `PolicyConverter`, `gpupdate`, de service echt herstarten). Blijft ze na de hele ladder uit, dan slaagt de eerste start toch, met `appLockerProof` `pending-after-restart` en `applocker-proof` in `pending` (alleen een service die niet start, mislukt de eerste start); het fail-closed gezag zijn de taak `RISE Boot Canary` en de registratiepoort van `register-host.ps1`: zonder bewijs na de herstart wordt de host niet geregistreerd. Dat AppLocker daarna ook een student weigert, bewijst de taak `RISE Boot Canary` bij elke opstart (`state\enforcement.json`, probe-check `enforcementProven`); zie `image/payload/README.md`, 'AppLocker handhaaft'.
4. Zelf controleren wat meteen actief is. Pas als dat klopt, mag de registratie van de host verder (`register-host.ps1`), en dan nog alleen als de kanarie bij het opstarten voor de huidige opstart heeft bewezen dat AppLocker een student weigert (de registratiepoort; afsluitcode 3).
5. De engine herstart de VM zodra de eerste start is geslaagd. Het script herstart nooit zelf, want Microsoft raadt dat af binnen een Custom Script Extension.
6. Na de herstart bewijst de taak `RISE Boot Canary` dat AppLocker handhaaft; daarna registreert de engine de host en controleert `probe.ps1` het eindresultaat. De engine zet de host pas open voor studenten als `ready` true is. De taak `RISE Update Guard` houdt de updates van de host uit: de host doet nooit zelf updates, die komen met een nieuw image.

## Het vastleggen van de bouw-VM: de markering

De bouwmethode `vm` (zie `image/build/README.md`) legt de bouw-VM vast met sysprep, na een herstart: `Prepare-Capture.ps1` weigert te beginnen als er een herstart openstaat, en de pakketten en de lockdown laten er een achter. De taak `RISE First Boot` staat ook op de bouw-VM en start bij het opstarten; zonder maatregel zou ze bij die herstart een eerste start proberen. `Prepare-Capture.ps1` (`image/build/vm/`) heeft daarom twee fasen, in een vaste volgorde: de lockdown, `-Phase Mark`, de herstart, het opruimen van extensies en het bouwaccount, en `-Phase Capture` (sysprep).

| Fase | Wat |
|---|---|
| `-Phase Mark -Apply` | Eist vooraf dat `state` alleen `lockdown.json` bevat, dat `logs` leeg is en dat de taak `RISE First Boot` bestaat en aan staat. Toont wat er aan herstart openstaat en schrijft `C:\RISE\state\build-vm.marker`. Laatste regel `RISE-MARK {"ok":true,"marked":true}` met afsluitcode 0, of `RISE-MARK {"ok":false,"reason":"<code>"}` met afsluitcode 1. |
| `-Phase Capture -Apply` (standaard) | Eist de markering (`build-marker-missing`: een Capture zonder Mark faalt), wacht tot de VM 120 seconden draait en tot `TiWorker.exe` stilstaat (hoogstens 300 seconden), haalt de markering **als laatste** weg en start sysprep. Controleert daarna dat ze weg is (`build-marker-left`). Laatste regel `RISE-CAPTURE {...}`. |

Zolang `state\build-vm.marker` bestaat, doet `first-boot.ps1` niets en schrijft het niets. Een markering die in het image blijft, laat de examen-VM nooit een eerste start doen en dus nooit gereed worden. Er zijn drie vangnetten: `Prepare-Capture.ps1` controleert zelf dat ze weg is, de probe meldt haar met de check `buildMarkerAbsent` (reden `build-marker-present`), en de test-VM van de pipeline eist dat het bestand ontbreekt (punt 6 van de image-controle in `image/build/README.md`). Alleen de bouwmethode `vm` schrijft de markering; Image Builder herstart niet en roept `Prepare-Capture.ps1` niet aan.

## Het profiel

Het image bevat alle applicaties en websites die de instelling toestaat: het plafond (`policy\ceiling.json`). Een profiel kiest daaruit en kan alleen versmallen. De engine geeft het profiel mee in de userData van de VM. Het schema is `profile.schema.json`. Een profiel is klein, bevat niets geheims en geeft nooit argumenten door aan een applicatie. Het veld `startPage` is optioneel: een https-URL waarvan de host in `sites` staat; Edge opent die pagina bij het starten. De code van de VM controleert dat de host in `sites` staat (`Get-RiseEdgeRegistrySettings -StartPage`). In `apps` staan de id's van de startbestanden die de shell toont. Het id `edge` is de ingebouwde platformapplicatie Microsoft Edge: vast pad, geen argumenten en geen pakket; het mag alleen als het profiel websites kiest en het plafond websites heeft. Het veld `tenantId` is optioneel: de Entra-tenant waarin de VM moet zijn gejoind. De eerste start vergelijkt het met `dsregcmd /status` en stopt bij een afwijking. De engine hoort het te zetten als de tenant gecontroleerd moet worden. Het veld `accessibility` is optioneel en zet hulpmiddelen voor toegankelijkheid aan: een object met `osk` (schermtoetsenbord), `narrator` (schermlezer) en `magnifier` (vergrootglas), elk `true` of `false`. Standaard staan ze allemaal uit: AppLocker weigert ze. `true` mag alleen als het plafond (`policy\ceiling.json`, eigenschap `accessibility`, uit `accessibility.allowed` van de configuratie van de build) het hulpmiddel noemt; `false` mag altijd. Voor elk hulpmiddel dat aan staat, toont de balk een knop. `utilman.exe` (Hulpprogramma's voor toegankelijkheid) en `sethc.exe` (Plaktoetsen) staan buiten het plafond en bestaan niet in het profiel: ze blijven altijd geweigerd. De risico's per hulpmiddel (Narrator en het schermtoetsenbord kunnen andere programma's of koppelingen openen) staan in `image/policy/applocker/README.md`; de probe-check `accessibilityMatches` bewijst dat het effectieve AppLocker-beleid doet wat het profiel vraagt.

## Het pakket

Een instelling voegt een applicatie toe met een map in `image/packs/<naam>/`:

```text
pack.json        de beschrijving (schema: pack.schema.json)
install.ps1      installeert de applicatie stil, als beheerder, in de build
files/           installatiebestanden, of een URL met controlesom in pack.json
smoketest.ps1    start de applicatie en controleert dat ze werkt
```

De scripts van een pakket zijn Windows PowerShell 5.1 en alleen ASCII (de hygiënetest dwingt dat af). `install.ps1` draait als beheerder op de build-VM, zonder verplichte parameters; een optionele parameter zoals `-InstallDir` is alleen voor tests. `smoketest.ps1` geeft exitcode 0 als de applicatie werkt en 1 als ze niet werkt, en schrijft een korte regel naar de uitvoer. Het voorbeeldpakket `rise-testapp` is een kleine WinForms-applicatie die met csc op de build-VM wordt gebouwd; het dient om de hele keten te meten zonder licentie of netwerk.

De pipeline weigert een pakket dat de beveiliging verzwakt: een shell of scripthost als startbestand of kindproces, een installatie buiten Program Files, een jokerteken in een eindpunt, een installatiebestand zonder controlesom, een updater die aanstaat, een regel op een hele uitgever, en wijzigingen die het pakket niet noemt. Een applicatie die code kan uitvoeren, mag alleen de licentieserver bereiken. Een pakket draait als beheerder: de toets en de inventaris zijn een vangnet tegen vergissingen, geen bescherming tegen een kwaadwillend pakket. Daarom hoort een pakket bij een pull request met een tweede lezer.

Een pakket is ook de grens van de toestemming. Staat een pakket in het profiel, dan vertrouwt applicatiecontrole alle bestanden van dat pakket, ook de applicaties die het profiel niet kiest. AppLocker en de shell beperken wat een student start tot de gekozen applicaties, maar dat is een extra laag en geen grens. Wie twee applicaties echt van elkaar wil scheiden, maakt twee pakketten.

## De probe

`C:\RISE\probe.ps1` geeft één JSON-document van minder dan 3500 bytes (schema: `probe.schema.json`). `ready` is alleen true als alle checks true zijn. Een afgekapt, ontbrekend of ongeldig resultaat telt als niet-gereed.

De probe heeft zevenentwintig checks: de vijftien vaste checks uit de opdracht, plus `rebootDone`, `policyFilesMatch`, `machinePolicyEffective`, `platformAppsPresent`, `appControlNoForeignPacks`, `commandLineAuditingOff`, `captureLeftoverProfile`, `buildMarkerAbsent`, `xamlFixPresent`, `accessibilityMatches`, `shellValidates` en `enforcementProven`. `shellValidates` (reden `shell-rejects-profile`) zegt dat `RiseShell.exe --validate --check-files` het profiel aanneemt; `enforcementProven` (redenen `applocker-proof-pending`, `applocker-not-enforcing` of `applocker-proof-error`) dat de kanarie bij het opstarten in DEZE opstart een student door AppLocker heeft laten weigeren: zolang dat bewijs er niet is, is de VM niet gereed. Drie andere checks horen bij het vastleggen van het image: `captureLeftoverProfile` (reden `capture-leftover-profile`) zegt dat het verweesde profiel van het tijdelijke account van sysprep na de eerste start is opgeruimd, `buildMarkerAbsent` (reden `build-marker-present`) dat de markering van de bouw-VM niet in het image staat en `xamlFixPresent` (reden `xaml-fix-missing`) dat de Windows-update die de late registratie van de XAML-pakketten van Windows 11 herstelt (KB5072911) in het image zit; dat laatste bewijst niet dat een aanmelding werkt (zie `image/build/README.md`, 'De XAML-pakketten na sysprep'). `accessibilityMatches` (reden `accessibility-differs`) zegt dat de hulpmiddelen voor toegankelijkheid die studenten volgens het effectieve AppLocker-beleid kunnen starten precies die zijn waar het profiel `true` bij zet. Elke reden is een korte code (`^[a-z0-9-]{1,48}$`) en de engine hoeft alleen `ready` en `reasons` te lezen. Wat elke check meet, staat in `image/payload/README.md`; `probe.schema.json` laat tot 60 checks toe.

## Wat de engine moet doen

Het image beschermt de VM, maar het bepaalt niet wie er wanneer op komt. Dat doet de engine. Zonder deze stappen kan een student op een VM komen die nog niet dicht is.

1. **VM maken.** Beveiligingstype Trusted Launch (Secure Boot en vTPM), licentietype `Windows_Client`, een systeemtoegewezen identiteit zonder enige rol en een VM-maat die Trusted Launch en VBS ondersteunt. Het profiel gaat als base64 van de JSON in de userData. Zet `tenantId` in het profiel als de tenant van de join gecontroleerd moet worden.
2. **Extensie en herstart, dan registreren.** Eerst `AADLoginForWindows`; de eerste start (`first-boot.ps1`, een taak) draait daarna vanzelf. Is `firstBootCompleted` waar en meldt de probe `reboot-pending`, dan herstart de engine de VM. **Na die herstart** wacht de kanarie bij het opstarten (`RISE Boot Canary`, 45 seconden na het opstarten) op het bewijs dat AppLocker een student weigert (`state\enforcement.json`, probe-check `enforcementProven`). Pas dan registreert de engine de host met `C:\RISE\bin\register-host.ps1 -RegistrationToken <token> -Apply -EnforcementWaitSeconds 600` (een opdrachtregel met de call-operator, niet `-File`; zie `image/payload/README.md`, 'Een script van de VM starten'). Het token gaat als beschermde instelling mee, is kort geldig en wordt na de registratie ingetrokken. **De registratiepoort**: het script weigert met afsluitcode 3 en een regel `FOUT: <reden>` zolang de eerste start niet is geslaagd (afsluitcode 1) of de kanarie voor de huidige opstart niet `blocked` zegt. De reden `applocker-proof-pending` is tijdelijk (opnieuw proberen); `applocker-not-enforcing` en `applocker-proof-error` zijn definitief voor deze opstart (de VM eenmaal herstarten of vervangen, nooit registreren). Dit geldt voor elk image met een profiel, ook een auditversie.
3. **Herstarten na de registratie.** Niet nodig voor de poort; doet de engine het toch, dan bewijst de kanarie opnieuw voor de nieuwe opstart en wacht de probe daarop (`applocker-proof-pending`). Het script herstart nooit zelf.
4. **Drain mode.** Zet de host direct na de registratie in drain mode en laat hem daarin tot `C:\RISE\probe.ps1` (via Run Command, na de herstart) `ready` true meldt. Een host met `pendingReboot` of met `ready` false krijgt geen studenten.
5. **Toewijzen.** Wijs de studentgroep pas aan de bureaublad-applicatiegroep toe als alle hosts van het examen gereed zijn. Hergebruik je een host pool, maak dan eerst de toewijzingen van studenten aan hosts vrij.
6. **Eén profiel per VM.** Een tweede profiel op dezelfde VM wordt geweigerd (`profile-change-refused`). Maak een nieuwe VM.
7. **Logboeken en opdrachtregel.** Logboeken van de VM gaan nooit naar een openbaar artifact. Zet command-line-auditing niet aan: het registratietoken staat tijdens de installatie op de opdrachtregel, en `register-host.ps1` weigert als die auditing aanstaat.

## De plan-modus

Elk script dat op de VM iets verandert, kent een plan-modus die opschrijft wat het zou doen, zonder het te doen. De tests draaien daarin. Ze veranderen nooit de firewall, de applicatiecontrole of het register van de machine waarop ze draaien.

## Tests

```text
pwsh -File image\tests\Run-AllTests.ps1
```

Het script draait elk `Test-*.ps1` in PowerShell 7 en elk `Test-*.vm.ps1` in Windows PowerShell 5.1, zoals op de VM. Een test voeg je toe door een bestand met die naam in `image/tests/` te zetten. Tests in `image/tests/live/` (`Live-*.ps1`) horen niet bij deze suite en draaien alleen op de wegwerp-runner van GitHub (zie `image/AGENTS.md`).

Gemeten op 21 december 2026: de runner `windows-latest` is Windows Server 2025 Datacenter (build 26100) met PowerShell 7.6, ConfigCI, de AppLocker-module, de firewallcmdlets, `CiTool.exe`, `csc.exe` van .NET Framework 4 en Bicep 0.48.1. Lokaal ontbreken ConfigCI en Bicep soms: tests die ze nodig hebben, slaan dan zichtbaar over en draaien wel in CI.
