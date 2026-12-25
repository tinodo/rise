Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

# Een nep-token in de vorm van een JWT, pas tijdens de test samengesteld.
function New-FakeToken {
    $header = 'ey' + 'JhbGciOiJSUzI1NiJ9'
    $payload = 'ey' + 'JmYWtlIjoidG9rZW4ifQ'
    $signature = 'c2lnbmF0dXJlLXZhbi1kZS10ZXN0'
    return ($header + '.' + $payload + '.' + $signature)
}

Invoke-ImageTest -Name 'Token: Test-RiseRegistrationToken geeft alleen een reden, nooit het token' -Action {
    $fake = New-FakeToken
    $valid = Test-RiseRegistrationToken -Token $fake
    Assert-True $valid.Valid 'een gewoon token'
    Assert-Equal 'ok' $valid.Reason 'reden'
    foreach ($case in @(
            @{ Token = ''; Reason = 'token-empty' },
            @{ Token = $null; Reason = 'token-empty' },
            @{ Token = ($fake + ' extra'); Reason = 'token-characters' },
            @{ Token = ($fake + '"'); Reason = 'token-characters' },
            @{ Token = ($fake + [char] 233); Reason = 'token-characters' },
            @{ Token = ($fake + "`n"); Reason = 'token-characters' },
            @{ Token = ('a' * 8193); Reason = 'token-too-long' })) {
        $result = Test-RiseRegistrationToken -Token $case.Token
        Assert-True (-not $result.Valid) ('ongeldig: ' + $case.Reason)
        Assert-Equal $case.Reason $result.Reason 'reden'
        Assert-True ($result.Reason -cmatch '\A[a-z-]+\z') 'de reden is een korte code'
    }
    Assert-True (Test-RiseRegistrationToken -Token ('a' * 8192)).Valid 'precies 8192 tekens mag'
}

Invoke-ImageTest -Name 'MSI: het logbeleid van Windows Installer kan het token in een bestand brengen' -Action {
    $none = Get-RiseMsiLoggingProblems -Reader { param($Name) $null }
    Assert-Equal 0 @($none).Count 'geen beleid: geen probleem'
    $logging = Get-RiseMsiLoggingProblems -Reader { param($Name) if ($Name -eq 'Logging') { 'voicewarmup' } else { $null } }
    Assert-Equal 'msi-logging-policy' ($logging -join ',') 'beleid Logging'
    $debug = Get-RiseMsiLoggingProblems -Reader { param($Name) if ($Name -eq 'Debug') { 7 } else { $null } }
    Assert-Equal 'msi-debug-policy' ($debug -join ',') 'beleid Debug met bit 4'
    $debugOk = Get-RiseMsiLoggingProblems -Reader { param($Name) if ($Name -eq 'Debug') { 3 } else { $null } }
    Assert-Equal 0 @($debugOk).Count 'Debug zonder bit 4 is geen probleem'
    $weird = Get-RiseMsiLoggingProblems -Reader { param($Name) if ($Name -eq 'Debug') { 'abc' } else { $null } }
    Assert-Equal 'msi-debug-policy' ($weird -join ',') 'een onleesbare waarde telt als probleem'
    $both = Get-RiseMsiLoggingProblems -Reader { param($Name) if ($Name -eq 'Debug') { 4 } else { 'iwearucmpvo' } }
    Assert-Equal 'msi-logging-policy,msi-debug-policy' ($both -join ',') 'beide'
    $empty = Get-RiseMsiLoggingProblems -Reader { param($Name) if ($Name -eq 'Logging') { '' } else { $null } }
    Assert-Equal 0 @($empty).Count 'een lege tekenreeks is geen beleid'
}

Invoke-ImageTest -Name 'MSI: het installatiebestand wordt gecontroleerd voor msiexec: hash uit het manifest voor een bestand in de vendor-map, handtekening Valid en uitgever Microsoft Corporation voor elk bestand' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $vendor = Join-Path $workspace 'vendor'
        New-Item -ItemType Directory -Path $vendor | Out-Null
        $name = 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.9999.0.msi'
        $path = Join-Path $vendor $name
        [IO.File]::WriteAllText($path, 'nep-agent')
        $sha = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifest = Join-Path $workspace 'manifest.json'
        $microsoft = { param($File) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'; Message = 'Signature verified.' } }
        $write = { param($Hash, $FileName) [IO.File]::WriteAllText($manifest, ('{"schemaVersion":1,"files":[{"path":"C:\\RISE\\vendor\\' + $FileName + '","sha256":"' + $Hash + '","version":"1.0.9999.0"}]}')) }
        & $write $sha $name

        $ok = Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft
        Assert-True ($ok.Ok -and $ok.Code -eq 'ok' -and $ok.InVendor -and $ok.Sha256 -eq $sha) ('een bestand dat klopt: ' + $ok.Detail)

        # Een andere hash in het manifest, geen vermelding, een manifest dat ontbreekt, twee vermeldingen die elkaar tegenspreken.
        & $write ('0' * 64) $name
        $mismatch = Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft
        Assert-True (-not $mismatch.Ok -and $mismatch.Code -eq 'msi-hash-mismatch' -and $mismatch.InVendor) ('de hash van de build is een andere: ' + $mismatch.Detail)
        & $write $sha 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.1.0.msi'
        Assert-Equal 'msi-not-in-manifest' (Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft).Code 'het bestand staat niet in het manifest'
        Assert-Equal 'msi-not-in-manifest' (Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath (Join-Path $workspace 'weg.json') -SignatureReader $microsoft).Code 'zonder manifest'
        [IO.File]::WriteAllText($manifest, ('{"schemaVersion":1,"files":[{"path":"C:\\RISE\\vendor\\' + $name + '","sha256":"' + $sha + '"},{"path":"C:\\RISE\\old\\' + $name + '","sha256":"' + ('1' * 64) + '"}]}'))
        Assert-Equal 'msi-not-in-manifest' (Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft).Code 'tegenstrijdige vermeldingen zijn geen vermelding'
        & $write $sha $name

        # De handtekening: Status, uitgever, een lezer die faalt, geen handtekeninggegevens.
        foreach ($status in 'NotSigned', 'HashMismatch', 'NotTrusted', 'UnknownError', 'NotSupportedFileFormat', 'valid') {
            $statusReader = { param($File) [pscustomobject]@{ Status = $status; Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation'; Message = 'Een melding.' } }.GetNewClosure()
            $bad = Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $statusReader
            Assert-True (-not $bad.Ok -and $bad.Code -eq 'msi-signature-invalid' -and $bad.Detail.Contains($status)) ('Status ' + $status + ' is geen Valid: ' + $bad.Code)
        }
        foreach ($subject in 'CN=Contoso, O=Contoso', 'CN=Microsoft Corporation Ltd, O=Microsoft Corporation', 'O=Microsoft Corporation', 'CN=Microsoft Corporation, CN=Contoso', 'CN=Contoso, CN=Microsoft Corporation', 'OU=CN=Microsoft Corporation, O=Contoso', '') {
            $subjectReader = { param($File) [pscustomobject]@{ Status = 'Valid'; Subject = $subject; Message = '' } }.GetNewClosure()
            $other = Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $subjectReader
            Assert-True (-not $other.Ok -and $other.Code -eq 'msi-publisher-mismatch') ('de uitgever "' + $subject + '" is niet Microsoft Corporation: ' + $other.Code)
        }
        $throws = Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader { param($File) throw 'Er is een fout' }
        Assert-True (-not $throws.Ok -and $throws.Code -eq 'msi-unreadable') 'een lezer die faalt: msi-unreadable'
        Assert-Equal 'msi-signature-invalid' (Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader { param($File) $null }).Code 'geen gegevens: geen geldige handtekening'
        Assert-Equal 'msi-unreadable' (Test-RiseVendorMsi -Path (Join-Path $vendor 'weg.msi') -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft).Code 'een bestand dat ontbreekt'
        Assert-Equal 'msi-unreadable' (Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft -HashReader { param($File) throw 'x' }).Code 'een hash die niet te berekenen is'
        $real = Test-RiseVendorMsi -Path $path -VendorDirectory $vendor -ManifestPath $manifest
        Assert-True (-not $real.Ok -and $real.Code -eq 'msi-signature-invalid' -and $real.Detail -match 'Status (NotSigned|UnknownError)') ('de echte Get-AuthenticodeSignature op een tekstbestand met de naam van een MSI (NotSigned of UnknownError, nooit Valid): ' + $real.Code + ' ' + $real.Detail)

        # Een expliciet pad buiten de vendor-map: geen manifest nodig, de handtekening blijft verplicht.
        $outside = Join-Path $workspace 'elders.msi'
        [IO.File]::WriteAllText($outside, 'iets anders')
        $explicit = Test-RiseVendorMsi -Path $outside -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft
        Assert-True ($explicit.Ok -and -not $explicit.InVendor) 'buiten de vendor-map telt alleen de handtekening'
        $explicitBad = Test-RiseVendorMsi -Path $outside -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader { param($File) [pscustomobject]@{ Status = 'NotSigned'; Subject = ''; Message = '' } }
        Assert-Equal 'msi-signature-invalid' $explicitBad.Code 'ook een expliciet pad moet ondertekend zijn'
        # Een pad dat met de vendor-map begint maar er niet in staat, en een pad met .. : buiten de map.
        $sibling = $vendor + '-oud'
        New-Item -ItemType Directory -Path $sibling | Out-Null
        [IO.File]::WriteAllText((Join-Path $sibling $name), 'nep-agent')
        Assert-True (-not (Test-RiseVendorMsi -Path (Join-Path $sibling $name) -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft).InVendor) 'vendor-oud is niet vendor'
        Assert-True (-not (Test-RiseVendorMsi -Path (Join-Path $vendor ('..\elders.msi')) -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft).InVendor) 'een pad met .. wordt eerst genormaliseerd'
        Assert-True ((Test-RiseVendorMsi -Path (Join-Path $vendor ('..\vendor\' + $name)) -VendorDirectory $vendor -ManifestPath $manifest -SignatureReader $microsoft).InVendor) 'en een pad dat in de map uitkomt is gewoon het bestand in de map'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'MSI: de CN uit de Subject van een certificaat' -Action {
    Assert-Equal 'Microsoft Corporation' ((Get-RiseCertificateCommonName -Subject 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US') -join '|') 'de gewone Subject van het blad'
    Assert-Equal 'Microsoft Corporation' ((Get-RiseCertificateCommonName -Subject 'O=Microsoft Corporation, CN=Microsoft Corporation') -join '|') 'de CN staat niet vooraan'
    Assert-Equal 'Contoso, Inc.' ((Get-RiseCertificateCommonName -Subject 'CN="Contoso, Inc.", O=Contoso') -join '|') 'een waarde met een komma tussen aanhalingstekens'
    Assert-Equal 'A|B' ((Get-RiseCertificateCommonName -Subject 'CN=A, CN=B') -join '|') 'twee CN''s komen allebei terug'
    Assert-Equal 'B' ((Get-RiseCertificateCommonName -Subject 'OU=CN=A, CN=B') -join '|') 'een CN= in de waarde van een andere component telt niet'
    Assert-Equal 0 @(Get-RiseCertificateCommonName -Subject 'O=Contoso').Count 'zonder CN'
    Assert-Equal 0 @(Get-RiseCertificateCommonName -Subject '').Count 'een lege Subject'
    Assert-Equal 0 @(Get-RiseCertificateCommonName -Subject $null).Count 'geen Subject'
}

Invoke-ImageTest -Name 'MSI: bestanden zoeken, opdrachtregel voor het plan, exitcodes' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        Assert-Throws { Find-RiseVendorMsi -Directory $workspace -Pattern 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi' } 'msi-not-found' 'geen bestand'
        [IO.File]::WriteAllText((Join-Path $workspace 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.9999.0.msi'), 'nep')
        $found = Find-RiseVendorMsi -Directory $workspace -Pattern 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi'
        Assert-True ($found -like '*RDAgent.Installer-x64-1.0.9999.0.msi') 'een bestand gevonden'
        [IO.File]::WriteAllText((Join-Path $workspace 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.8888.0.msi'), 'nep')
        Assert-Throws { Find-RiseVendorMsi -Directory $workspace -Pattern 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi' } 'msi-ambiguous' 'twee bestanden'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
    $text = Get-RiseMsiCommandText -MsiPath 'C:\RISE\vendor\agent.msi' -Properties @('REGISTRATIONTOKEN=<token>')
    Assert-Equal 'msiexec.exe /i "C:\RISE\vendor\agent.msi" /quiet /norestart REGISTRATIONTOKEN=<token>' $text 'agent met token'
    Assert-Equal 'msiexec.exe /i "C:\RISE\vendor\boot.msi" /quiet /norestart' (Get-RiseMsiCommandText -MsiPath 'C:\RISE\vendor\boot.msi') 'boot loader zonder eigenschappen'
    Assert-True (Test-RiseMsiExitCode -ExitCode 0) '0'
    Assert-True (Test-RiseMsiExitCode -ExitCode 3010) '3010: herstart nodig (doet de engine)'
    foreach ($code in 1, 1603, 1618, 1638, -1) { Assert-True (-not (Test-RiseMsiExitCode -ExitCode $code)) "exitcode $code is een fout" }
    $names = Get-RiseInstalledProductNames
    Assert-True ($names -is [array] -or $names -is [string[]]) 'lijst van geinstalleerde producten'
}

Invoke-ImageTest -Name 'MSI: de echte runner start msiexec met een pakket dat niet bestaat (er wordt niets geinstalleerd)' -Action {
    $fake = New-FakeToken
    $missing = Join-Path ([IO.Path]::GetTempPath()) ('rise-image-test-bestaat-niet-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.msi')
    $code = Invoke-RiseMsiInstall -MsiPath $missing -Properties @('REGISTRATIONTOKEN=' + $fake) -Redact @($fake)
    Assert-True ($code -is [int]) 'msiexec geeft een afsluitcode'
    Assert-True ($code -ne 0) 'een pakket dat er niet is, kan niet slagen'
    Assert-True (-not (Test-RiseMsiExitCode -ExitCode $code)) 'de afsluitcode telt als fout'
    Assert-True (-not (Test-Path -LiteralPath $missing)) 'het testbestand is niet aangemaakt'
    $leak = @($Error | Where-Object { ([string] $_).Contains($fake) })
    Assert-Equal 0 $leak.Count 'het token staat niet in $Error'
}

Invoke-ImageTest -Name 'MSI: Invoke-RiseMsiInstall geeft het token alleen aan msiexec en lekt het nergens' -Action {
    $fake = New-FakeToken
    $calls = New-Object System.Collections.Generic.List[string]
    $runner = { param($File, $Arguments, $Seconds) [void] $calls.Add($File + '|' + $Arguments + '|' + $Seconds); return 0 }.GetNewClosure()
    $exit = Invoke-RiseMsiInstall -MsiPath 'C:\RISE\vendor\agent.msi' -Properties @('REGISTRATIONTOKEN=' + $fake) -Redact @($fake) -Runner $runner
    Assert-Equal 0 $exit 'exitcode'
    Assert-Equal 1 $calls.Count 'een aanroep'
    Assert-True ($calls[0] -like '*\msiexec.exe|/i "C:\RISE\vendor\agent.msi" /quiet /norestart REGISTRATIONTOKEN=*') 'opdrachtregel'
    Assert-True ($calls[0].Contains($fake)) 'msiexec krijgt het token'
    Assert-True ($calls[0] -notmatch '/l[ *]|/log|/L\*') 'geen logbestand van msiexec'
    Assert-True ($calls[0] -notmatch '(?i)MSIHIDDENPROPERTIES') 'geen MsiHiddenProperties (niet te zetten vanaf de opdrachtregel)'

    $runnerWith3010 = { param($File, $Arguments, $Seconds) return 3010 }
    Assert-Equal 3010 (Invoke-RiseMsiInstall -MsiPath 'C:\RISE\vendor\boot.msi' -Runner $runnerWith3010) 'exitcode 3010 komt terug'

    $leaking = { param($File, $Arguments, $Seconds) throw ('mislukt met argumenten ' + $Arguments) }
    $message = $null
    try {
        [void] (Invoke-RiseMsiInstall -MsiPath 'C:\RISE\vendor\agent.msi' -Properties @('REGISTRATIONTOKEN=' + $fake) -Redact @($fake) -Runner $leaking)
    }
    catch {
        $message = $_.Exception.Message
    }
    Assert-True ($null -ne $message) 'de fout komt door'
    Assert-True (-not $message.Contains($fake)) 'het token staat niet in de foutmelding'
    Assert-True ($message -match 'msiexec-error') 'foutcode'
    Assert-True ($message -cmatch '\A[\x20-\x7e]+\z') 'ASCII'
    $leak = @($Error | Where-Object { ([string] $_).Contains($fake) -or (([string] $_.Exception.Message).Contains($fake)) })
    Assert-Equal 0 $leak.Count 'het token staat niet in $Error'
}

Write-TestSummary
