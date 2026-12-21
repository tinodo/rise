# Het veilige examenimage

Deze map bevat de code voor het Windows 11-image waarin een student een examen maakt, op Azure Virtual Desktop (AVD). Image Builder bouwt het image en een Compute Gallery bewaart het. Een instelling voegt zelf applicaties toe, zoals MATLAB, met een applicatiepakket.

Status: in aanbouw. Er is nog niets van dit image in Azure gebouwd. Het ontwerp (versie 1.1 van 21 december 2026) staat bij de eigenaar. Waar iets niet gemeten is, staat het als open punt in de beschrijving van de map waar het hoort.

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
  state\                         alleen SYSTEM schrijft
    profile.json                 het toegepaste profiel
    first-boot.json              stappen en uitkomst van de eerste start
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
| `image/payload/shell/` | de bron van de RISE-shell; de build compileert hem naar `C:\Program Files\RISE\Shell\` |
| uitvoer van de generatoren in `image/policy/` | `C:\RISE\policy\` |
| `image/packs/<pack>/` | de build installeert het pakket; `pack.json` komt als kopie in `C:\RISE\packs\<pack>\` |

## Wat de VM bij de eerste start doet

Volgorde, zoals het ontwerp die vastlegt:

1. Wachten op de Entra-join (de extensie `AADLoginForWindows`).
2. Het profiel één keer lezen uit de userData van de VM (de metadata-service), voordat de firewall dichtgaat, en wegschrijven naar `state\profile.json`.
3. Het profiel toepassen: alleen de aanvullingen van de pakketten in het profiel activeren, de AppLocker-regels opnieuw maken met alleen die applicaties, de websitelijst van Edge schrijven, de firewall op standaard-dicht zetten met alleen de regels van die applicaties, WinRM uit en de regels van Image Builder weg.
4. Zelf controleren wat meteen actief is. Pas als dat klopt, mag de registratie van de host verder (`register-host.ps1`).
5. De engine herstart de VM na het succes van de extensie. Het script herstart nooit zelf, want Microsoft raadt dat af binnen een Custom Script Extension.
6. Na de herstart controleert `probe.ps1` het eindresultaat. De engine zet de host pas open voor studenten als `ready` true is.

## Het profiel

Het image bevat alle applicaties en websites die de instelling toestaat: het plafond (`policy\ceiling.json`). Een profiel kiest daaruit en kan alleen versmallen. De engine geeft het profiel mee in de userData van de VM. Het schema is `profile.schema.json`. Een profiel is klein, bevat niets geheims en geeft nooit argumenten door aan een applicatie. Het veld `startPage` is optioneel: een https-URL waarvan de host in `sites` staat; Edge opent die pagina bij het starten. De code van de VM controleert dat de host in `sites` staat (`Get-RiseEdgeRegistrySettings -StartPage`).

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

## De probe

`C:\RISE\probe.ps1` geeft één JSON-document van minder dan 3500 bytes (schema: `probe.schema.json`). `ready` is alleen true als alle checks true zijn. Een afgekapt, ontbrekend of ongeldig resultaat telt als niet-gereed.

## De plan-modus

Elk script dat op de VM iets verandert, kent een plan-modus die opschrijft wat het zou doen, zonder het te doen. De tests draaien daarin. Ze veranderen nooit de firewall, de applicatiecontrole of het register van de machine waarop ze draaien.

## Tests

```text
pwsh -File image\tests\Run-AllTests.ps1
```

Het script draait elk `Test-*.ps1` in PowerShell 7 en elk `Test-*.vm.ps1` in Windows PowerShell 5.1, zoals op de VM. Een test voeg je toe door een bestand met die naam in `image/tests/` te zetten. Tests in `image/tests/live/` (`Live-*.ps1`) horen niet bij deze suite en draaien alleen op de wegwerp-runner van GitHub (zie `image/AGENTS.md`).

Gemeten op 21 december 2026: de runner `windows-latest` is Windows Server 2025 Datacenter (build 26100) met PowerShell 7.6, ConfigCI, de AppLocker-module, de firewallcmdlets, `CiTool.exe`, `csc.exe` van .NET Framework 4 en Bicep 0.48.1. Lokaal ontbreken ConfigCI en Bicep soms: tests die ze nodig hebben, slaan dan zichtbaar over en draaien wel in CI.
