Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De tekst van een Run Command draait in Constrained Language Mode zodra een gehandhaafde toegestane lijst actief is (gemeten in run 52303837102: 'Taalmodus van de Run Command op de VM: ConstrainedLanguage'; scripts van het
# image zelf, zoals acceptance.ps1, de probe en de kanarie bij het opstarten, draaien FullLanguage). Een script dat daar een .NET-methode, Add-Type of een type buiten de kern gebruikt, geeft geen uitvoer: zo mislukte de
# tweede lezing van het bewijs (Export-CodeIntegrityEvents.ps1) in die run. Deze toets zet elk script voor de VM in een tabel (wanneer het draait en of het CLM-veilig is) en laat de CI falen op:
#   - een script in image/build/runcommand dat niet in de tabel staat (een nieuw script moet worden ingedeeld) of een regel in de tabel zonder script;
#   - een CLM-veilig script met een constructie die in Constrained Language Mode niet werkt (een statische controle op Add-Type, New-Object, .NET-typen buiten de kern, Math, een parameterblok vooraan in de scripttekst);
#   - een CLM-veilig script zonder bewijs: de toets die het in een sessie in Constrained Language Mode draait ($ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage', met nepbronnen) moet er zijn en het script noemen;
#   - een script dat FullLanguage nodig heeft maar daar niets over zegt (het moet zichzelf weigeren of zeggen dat het voor de activering draait).
# WAT DIT NIET BEWIJST: de runner van GitHub kan App Control niet handhaven, dus de taalmodus is hier nagebootst met $ExecutionContext.SessionState.LanguageMode. Een script dat het beleid vertrouwt, draait op een echte VM in
# FullLanguage, en de cmdlets van de modules van Windows (bijvoorbeeld Get-FileHash in Windows PowerShell 5.1) kunnen in de nagebootste modus strenger zijn dan in de echte. Wat de Run Command-extensie van Azure zelf met haar scripttekst
# doet, is alleen gemeten in run 52303837102 (de lagen, de eindstand en de probe werkten; de kanarie en het tweede bewijs niet). Een echte gehandhaafde bouw vanaf de eerste start is NIET gemeten.

$runCommandFolder = Join-Path (Get-ImageRoot) 'build\runcommand'

# Klasse clm: CLM-veilig (alleen cmdlets, native programma's, tekstmethoden, reguliere expressies en gewone operators); Proof is de toets die het script in Constrained Language Mode draait. Klasse full: heeft FullLanguage nodig;
# Reason is de uitleg die het script zelf moet bevatten (zich weigeren, of draaien voor de activering). When zegt wanneer het draait ten opzichte van de gehandhaafde lijst.
$inventory = @(
    @{ Script = 'Apply-PayloadOverlay.ps1'; Class = 'full'; When = 'experiment (postBuild.payloadOverlay), alleen op een image in audit, voor de activering'; Reason = 'SHA256' }
    @{ Script = 'Build-AppControlVariant.ps1'; Class = 'full'; When = 'de variant (postBuild.appControlVariant): bouwt de gehandhaafde beleidsbestanden VOOR de activering, als de VM nog FullLanguage draait'; Reason = 'FullLanguage' }
    @{ Script = 'Control-AppControlVariant.ps1'; Class = 'clm'; When = 'voor en na de activering van de variant'; Proof = 'Test-BuildVariantScript.vm.ps1' }
    @{ Script = 'Diagnose-FirstBoot.ps1'; Class = 'clm'; When = 'na een mislukte eerste start (het beleid kan dan al actief zijn)'; Proof = 'Test-BuildDiagnoseFirstBoot.vm.ps1' }
    @{ Script = 'Disarm-SafetyNet.ps1'; Class = 'clm'; When = 'einde van de test, voor of na de activering'; Proof = 'Test-BuildSafetyNetScripts.vm.ps1' }
    @{ Script = 'Export-CodeIntegrityEvents.ps1'; Class = 'full'; When = 'de auditronde (gzip en base64 van de volledige gebeurtenissen voor image/tools/Get-AppControlAuditSigners.ps1); onder een gehandhaafde lijst vervangen door Read-CodeIntegrityBlocks.ps1'; Reason = 'GZipStream' }
    @{ Script = 'Install-SafetyNet.ps1'; Class = 'clm'; When = 'direct na het maken van de VM, voor de eerste start'; Proof = 'Test-BuildSafetyNetScripts.vm.ps1' }
    @{ Script = 'Read-AcceptanceChunk.ps1'; Class = 'clm'; When = 'na de aanvalstest en de metingen, onder de gehandhaafde lijst (gemeten in run 52303837102)'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-AppControlLayers.ps1'; Class = 'clm'; When = 'na de aanvalstest, onder de gehandhaafde lijst (gemeten in run 52303837102: de tien delen)'; Proof = 'Test-BuildLayersScript.vm.ps1' }
    @{ Script = 'Read-BootTimeline.ps1'; Class = 'clm'; When = 'na de aanvalstest, onder de gehandhaafde lijst'; Proof = 'Test-BuildBootTimeline.vm.ps1' }
    @{ Script = 'Read-CodeIntegrityBlocks.ps1'; Class = 'clm'; When = 'het bewijs van Code Integrity onder de gehandhaafde lijst (de eerste en de tweede lezing)'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-EndState.ps1'; Class = 'clm'; When = 'einde van de test, onder de gehandhaafde lijst (gemeten in run 52303837102)'; Proof = 'Test-BuildEndStateScript.vm.ps1' }
    @{ Script = 'Read-EnforcementEvidence.ps1'; Class = 'clm'; When = 'na de probe: de staat van de kanarie van het image (state\enforcement.json)'; Proof = 'Test-BuildEnforcementScript.vm.ps1' }
    @{ Script = 'Read-EntraJoin.ps1'; Class = 'clm'; When = 'voor de eerste start (de Entra-join), voor de activering'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-EntraJoinLog.ps1'; Class = 'clm'; When = 'voor de eerste start, voor de activering'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-EvidenceChunk.ps1'; Class = 'clm'; When = 'de stukken van het bewijs, voor en na de activering'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-FirstBootFirewall.ps1'; Class = 'clm'; When = 'na de eerste start'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-FirstBootState.ps1'; Class = 'clm'; When = 'tijdens en na de eerste start'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Read-LogPage.ps1'; Class = 'clm'; When = 'na de probe: de logboeken van de kanarie en van de eerste start'; Proof = 'Test-BuildLogPageScript.vm.ps1' }
    @{ Script = 'Read-SafetyNet.ps1'; Class = 'clm'; When = 'einde van de test of na een mislukte eerste start'; Proof = 'Test-BuildSafetyNetScripts.vm.ps1' }
    @{ Script = 'Read-StartEvidence.ps1'; Class = 'clm'; When = 'de auditronde, na de probe (een gehandhaafde bouw leest alleen Read-EnforcementEvidence.ps1)'; Proof = 'Test-BuildStartEvidenceScript.vm.ps1' }
    @{ Script = 'Run-Acceptance.ps1'; Class = 'clm'; When = 'de aanvalstest: een dun script dat acceptance.ps1 van het image start (FullLanguage); gemeten in run 52303837102'; Proof = 'Test-BuildRunCommand.ps1' }
    @{ Script = 'Run-AppIdExperiment.ps1'; Class = 'clm'; When = 'foutinjectie (experiment), mode test'; Proof = 'Test-BuildExperimentScript.vm.ps1' }
    @{ Script = 'Run-AppIdMeasurement.ps1'; Class = 'full'; When = 'foutinjectie (experiment appid-meting): zegt language-mode en doet niets in Constrained Language Mode'; Reason = 'language-mode' }
    @{ Script = 'Run-CanaryLadder.ps1'; Class = 'clm'; When = 'de herstelladder van de kanarie, aan het einde van een test van een image in audit'; Proof = 'Test-BuildLadderScript.vm.ps1' }
    @{ Script = 'Run-EnforcementCanary.ps1'; Class = 'full'; When = 'de kanarie van de pipeline, alleen in de auditronde: zegt language-mode en doet niets in Constrained Language Mode (een gehandhaafde bouw leest de kanarie van het image)'; Reason = 'language-mode' }
    @{ Script = 'Run-PlatformAclMeasurement.ps1'; Class = 'full'; When = 'de ACL-meting van de platformpaden, alleen in de auditronde: laadt RiseVm.psm1, zegt language-mode en doet niets in Constrained Language Mode'; Reason = 'language-mode' }
    @{ Script = 'SafetyNet.ps1'; Class = 'clm'; When = 'het script van de taak van het veiligheidsnet op de VM (een bestand dat een geplande taak start, dus geen tekst van een Run Command: het parameterblok is hier toegestaan); de taak draait na de eerste start'; Proof = 'Test-BuildSafetyNetScripts.vm.ps1'; ParameterBlock = $true }
    @{ Script = 'Start-FirstBootTask.ps1'; Class = 'clm'; When = 'de diagnose van een mislukte eerste start (experiment, mode test)'; Proof = 'Test-BuildDiagnoseFirstBoot.vm.ps1' }
    @{ Script = 'Write-OverlayChunk.ps1'; Class = 'full'; When = 'experiment (postBuild.payloadOverlay), alleen op een image in audit, voor de activering'; Reason = 'WriteAllText' }
)

# Constructies die in Constrained Language Mode niet werken: een type buiten de kern ([IO.File], [Convert], [Math], [Text.Encoding], ...), Add-Type en New-Object, Invoke-Expression en een parameterblok vooraan in de
# scripttekst (de scripttekst begint met regels van de pipeline, en de handler van Run Command start een script met parameters met -File: core mat 0 van 15 starts met [Parameter(Mandatory)]).
$forbidden = @(
    @{ Name = 'Add-Type'; Pattern = '(?i)\bAdd-Type\b' }
    @{ Name = 'New-Object'; Pattern = '(?i)\bNew-Object\b' }
    @{ Name = 'een .NET-type buiten de kern'; Pattern = '(?i)\[(System\.)?(IO|Text|Security|Net|Diagnostics|Collections|Runtime|Reflection|Management|Linq|Math|Convert|Environment|BitConverter|Console|GC|Activator|AppDomain|Enum|Type|Buffer|Marshal|ServiceProcess|Threading|ServiceModel|Win32|StringComparison|StringComparer)[A-Za-z.]*\]' }
    @{ Name = 'Invoke-Expression'; Pattern = '(?i)\b(Invoke-Expression|iex)\b' }
    @{ Name = 'een parameterblok of [CmdletBinding()] vooraan'; Pattern = '^(param\s*\(|\[CmdletBinding|\[Parameter\()' }
)

function Get-ClmViolation {
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        # Een bestand dat een taak start (geen tekst van een Run Command) mag een parameterblok hebben.
        [switch] $AllowParameterBlock
    )

    $violations = [System.Collections.Generic.List[string]]::new()
    $number = 0
    foreach ($line in @(Get-Content -LiteralPath $Path)) {
        $number++
        if ($line.TrimStart().StartsWith('#', [StringComparison]::Ordinal)) { continue }
        foreach ($rule in $forbidden) {
            if ($AllowParameterBlock -and $rule.Name.StartsWith('een parameterblok', [StringComparison]::Ordinal)) { continue }
            if ($line -match $rule.Pattern) { $violations.Add("regel ${number}: $($rule.Name): $($line.Trim())") }
        }
    }
    return @($violations)
}

Invoke-ImageTest -Name 'Elk script voor de VM staat in de tabel van Constrained Language Mode (een nieuw script moet worden ingedeeld) en elke regel van de tabel heeft een script' -Action {
    $files = @(Get-ChildItem -LiteralPath $runCommandFolder -Filter '*.ps1' -File | ForEach-Object { $_.Name })
    $listed = @($inventory | ForEach-Object { $_.Script })
    Assert-Equal 0 @($files | Where-Object { $listed -notcontains $_ }).Count "scripts zonder regel in de tabel: $((@($files | Where-Object { $listed -notcontains $_ }) -join ', ') )"
    Assert-Equal 0 @($listed | Where-Object { $files -notcontains $_ }).Count "regels in de tabel zonder script: $((@($listed | Where-Object { $files -notcontains $_ }) -join ', '))"
    Assert-Equal $listed.Count @($listed | Select-Object -Unique).Count 'elk script staat een keer in de tabel'
    foreach ($row in $inventory) {
        Assert-True (($row.Class -in 'clm', 'full') -and -not [string]::IsNullOrEmpty($row.When)) "$($row.Script): een klasse en wanneer het draait"
        if ($row.Class -eq 'clm') { Assert-True (-not [string]::IsNullOrEmpty($row.Proof)) "$($row.Script): een CLM-veilig script noemt de toets die het in Constrained Language Mode draait" }
        else { Assert-True (-not [string]::IsNullOrEmpty($row.Reason)) "$($row.Script): een script voor FullLanguage noemt waarom" }
    }
}

Invoke-ImageTest -Name 'Een CLM-veilig script heeft geen constructie die in Constrained Language Mode niet werkt: geen Add-Type, New-Object, type buiten de kern, Invoke-Expression of parameterblok vooraan' -Action {
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($row in @($inventory | Where-Object { $_.Class -eq 'clm' })) {
        foreach ($violation in @(Get-ClmViolation -Path (Join-Path $runCommandFolder $row.Script) -AllowParameterBlock:($row.ContainsKey('ParameterBlock') -and $row.ParameterBlock -eq $true))) { $problems.Add("$($row.Script) $violation") }
    }
    Assert-Equal 0 $problems.Count "CLM-onveilige constructies in CLM-veilige scripts:`n$($problems -join "`n")"
}

Invoke-ImageTest -Name 'De statische controle vindt wat in Constrained Language Mode niet werkt (de scripts die dat nodig hebben, de klasse full, tonen dat ze er geslaagd zijn) en laat een gewoon script met cmdlets, tekstmethoden en reguliere expressies door' -Action {
    foreach ($row in @($inventory | Where-Object { $_.Class -eq 'full' })) {
        $text = Get-Content -LiteralPath (Join-Path $runCommandFolder $row.Script) -Raw
        Assert-True ($text.Contains($row.Reason)) "$($row.Script): het script bevat '$($row.Reason)' (de reden dat het FullLanguage nodig heeft of zich in Constrained Language Mode weigert)"
    }
    $work = New-TestWorkspace
    $bad = Join-Path $work 'slecht.ps1'
    try {
        $lines = @(
            '# commentaar met Add-Type mag'
            'param([string] $X)'
            '$text = [System.IO.File]::ReadAllText($file)'
            '$length = [Math]::Min(3, 4)'
            '$b = New-Object System.Text.StringBuilder'
            'Add-Type -TypeDefinition $x'
            '$ok = [regex]::Match($text, ''x'').Success'
            '$when = [datetime] ''2026-12-28''')
        [IO.File]::WriteAllLines($bad, $lines)
        $found = @(Get-ClmViolation -Path $bad)
        Assert-Equal 5 $found.Count "vijf constructies: param, File, Math, New-Object en Add-Type (niet het commentaar, niet [regex] en [datetime])`n$($found -join "`n")"
        Assert-True ($found[0].Contains('parameterblok') -and ($found -join ' ').Contains('Add-Type')) 'de meldingen noemen de regel en de constructie'
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Een CLM-veilig script heeft bewijs: de toets die het draait in een sessie in Constrained Language Mode bestaat, noemt het script en zet de taalmodus' -Action {
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($row in @($inventory | Where-Object { $_.Class -eq 'clm' })) {
        $proofPath = Join-Path $PSScriptRoot $row.Proof
        if (-not (Test-Path -LiteralPath $proofPath -PathType Leaf)) { $missing.Add("$($row.Script): de toets $($row.Proof) bestaat niet"); continue }
        $proofText = Get-Content -LiteralPath $proofPath -Raw
        if (-not $proofText.Contains($row.Script)) { $missing.Add("$($row.Script): $($row.Proof) noemt het script niet") }
        if ($proofText -notmatch "LanguageMode\s*=\s*['""]*ConstrainedLanguage|RISE_TEST_CLM|\`$Clm|\`$Constrained") { $missing.Add("$($row.Script): $($row.Proof) zet de taalmodus niet op Constrained Language Mode") }
    }
    Assert-Equal 0 $missing.Count "CLM-veilige scripts zonder bewijs:`n$($missing -join "`n")"
}

Write-TestSummary
