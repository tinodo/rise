Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Tests voor Update-RiseGptIni, de gpt.ini van het lokale beleid. Alles gebeurt in een testmap onder
# Temp. Dit bestand draait in Windows PowerShell 5.1 en in PowerShell 7.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

$cse = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'
$machineTool = '{D02B1F72-3407-48AE-BA88-E8213C6761F1}'
$userTool = '{D02B1F73-3407-48AE-BA88-E8213C6761F1}'
$zero = '{00000000-0000-0000-0000-000000000000}'

function Write-Ini {
    param([string] $Path, [string] $Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.Encoding]::ASCII)
}

function Read-Ini {
    param([string] $Path)
    return [System.IO.File]::ReadAllText($Path)
}

Invoke-ImageTest -Name 'gpt.ini: een nieuw bestand krijgt de Registry-extensie en versie 1 (computer) of 65536 (laag voor gebruikers)' -Action {
    $workspace = New-TestWorkspace
    try {
        $machinePath = Join-Path $workspace 'nieuw\machine\gpt.ini'
        $result = Update-RiseGptIni -Path $machinePath -Scope machine
        $expected = "[General]`r`ngPCMachineExtensionNames=[$cse$machineTool]`r`nVersion=1`r`n"
        Assert-Equal $expected (Read-Ini $machinePath) 'de gpt.ini voor de computer'
        Assert-Equal $expected $result.Text 'de tekst in het resultaat'
        Assert-True $result.ListChanged 'de lijst is gewijzigd'
        Assert-Equal 0 ([int] $result.OldVersion) 'oude versie'
        Assert-Equal 1 ([int] $result.NewVersion) 'nieuwe versie'

        $bytes = [System.IO.File]::ReadAllBytes($machinePath)
        Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) 'geen BOM'
        Assert-True (@($bytes | Where-Object { $_ -gt 127 }).Count -eq 0) 'alleen ASCII'

        $userPath = Join-Path $workspace 'nieuw\user\gpt.ini'
        $user = Update-RiseGptIni -Path $userPath -Scope nonadmin
        Assert-Equal "[General]`r`ngPCUserExtensionNames=[$cse$userTool]`r`nVersion=65536`r`n" (Read-Ini $userPath) 'de gpt.ini voor een laag voor gebruikers'
        Assert-Equal 65536 ([int] $user.NewVersion) 'versie van de laag'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'gpt.ini: een bestaande lijst met de Registry-extensie blijft zoals ze is en de versie gaat omhoog' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'gpt.ini'
        # Zo schrijft Set-AppLockerPolicy het bestand: de Registry-extensie met een andere beheerextensie.
        Write-Ini -Path $path -Text "[General]`r`ngPCMachineExtensionNames=[$cse$zero]`r`nVersion=2`r`n"
        $result = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal "[General]`r`ngPCMachineExtensionNames=[$cse$zero]`r`nVersion=3`r`n" (Read-Ini $path) 'lijst ongewijzigd, versie 3'
        Assert-True (-not $result.ListChanged) 'de lijst is niet gewijzigd'
        Assert-Equal 2 ([int] $result.OldVersion) 'oude versie'

        # Andere letterkast en regeleinden met alleen LF.
        Write-Ini -Path $path -Text "[general]`ngpcmachineextensionnames=[{35378eac-683f-11d2-a89a-00c04fbbcfa2}]`nversion=7`n"
        $lower = Update-RiseGptIni -Path $path -Scope machine
        Assert-True (-not $lower.ListChanged) 'letterkast maakt geen tweede groep'
        Assert-Equal "[general]`r`ngpcmachineextensionnames=[{35378eac-683f-11d2-a89a-00c04fbbcfa2}]`r`nversion=8`r`n" (Read-Ini $path) 'bestaande namen blijven, de uitvoer heeft CRLF'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'gpt.ini: ontbreekt de Registry-extensie, dan komt er een groep op volgorde van GUID bij en blijft de rest staan' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'gpt.ini'

        Write-Ini -Path $path -Text "[General]`r`ngPCMachineExtensionNames=[$zero$zero][$userTool$zero]`r`nVersion=4`r`n"
        $null = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal "[General]`r`ngPCMachineExtensionNames=[$zero$zero][$cse$machineTool][$userTool$zero]`r`nVersion=5`r`n" (Read-Ini $path) 'tussen twee groepen'

        Write-Ini -Path $path -Text "[General]`r`ngPCMachineExtensionNames=[$zero$zero]`r`nVersion=4`r`n"
        $null = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal "[General]`r`ngPCMachineExtensionNames=[$zero$zero][$cse$machineTool]`r`nVersion=5`r`n" (Read-Ini $path) 'achter een kleinere groep'

        Write-Ini -Path $path -Text "[General]`r`ngPCMachineExtensionNames=`r`nVersion=0`r`n"
        $null = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal "[General]`r`ngPCMachineExtensionNames=[$cse$machineTool]`r`nVersion=1`r`n" (Read-Ini $path) 'een lege lijst'

        Write-Ini -Path $path -Text "[General]`r`nVersion=9`r`nAndereSleutel=blijft`r`n[Ander]`r`nVersion=100`r`n"
        $null = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal "[General]`r`ngPCMachineExtensionNames=[$cse$machineTool]`r`nVersion=10`r`nAndereSleutel=blijft`r`n[Ander]`r`nVersion=100`r`n" (Read-Ini $path) 'zonder lijst, met een andere sleutel en een andere sectie'

        Write-Ini -Path $path -Text "[Ander]`r`nx=1`r`n"
        $null = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal "[General]`r`ngPCMachineExtensionNames=[$cse$machineTool]`r`nVersion=1`r`n[Ander]`r`nx=1`r`n" (Read-Ini $path) 'zonder sectie General'

        Write-Ini -Path $path -Text ''
        $null = Update-RiseGptIni -Path $path -Scope nonadmin
        Assert-Equal "[General]`r`ngPCUserExtensionNames=[$cse$userTool]`r`nVersion=65536`r`n" (Read-Ini $path) 'een leeg bestand'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'gpt.ini: de scopes verhogen elk hun eigen helft van de versie en laten elkaars lijst staan' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'gpt.ini'
        Write-Ini -Path $path -Text "[General]`r`ngPCMachineExtensionNames=[$cse$zero]`r`nVersion=2`r`n"
        $user = Update-RiseGptIni -Path $path -Scope nonadmin
        Assert-Equal 65538 ([int] $user.NewVersion) 'de gebruikershelft gaat omhoog, de computerhelft blijft'
        $machine = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal 65539 ([int] $machine.NewVersion) 'de computerhelft gaat omhoog, de gebruikershelft blijft'
        $text = Read-Ini $path
        Assert-True ($text -match "(?m)^gPCMachineExtensionNames=\[$([regex]::Escape($cse))$([regex]::Escape($zero))\]\r$") 'de lijst voor de computer is ongewijzigd'
        Assert-True ($text -match "(?m)^gPCUserExtensionNames=\[$([regex]::Escape($cse))$([regex]::Escape($userTool))\]\r$") 'de lijst voor de gebruiker is gemaakt'
        Assert-True ($text -match '(?m)^Version=65539\r$') 'een regel Version'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'gpt.ini: een ongeldige lijst of versie wordt geweigerd en het bestand blijft ongewijzigd' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'gpt.ini'
        $cases = @(
            @{ Text = "[General]`r`ngPCMachineExtensionNames=onzin`r`nVersion=1`r`n"; Scope = 'machine'; Pattern = 'vorm' },
            @{ Text = "[General]`r`ngPCMachineExtensionNames=[$cse`r`nVersion=1`r`n"; Scope = 'machine'; Pattern = 'vorm' },
            @{ Text = "[General]`r`nVersion=abc`r`n"; Scope = 'machine'; Pattern = 'geen getal' },
            @{ Text = "[General]`r`nVersion=-1`r`n"; Scope = 'machine'; Pattern = 'geen getal' },
            @{ Text = "[General]`r`nVersion=4294967295`r`n"; Scope = 'machine'; Pattern = 'vol' },
            @{ Text = "[General]`r`nVersion=4294901760`r`n"; Scope = 'nonadmin'; Pattern = 'vol' }
        )
        foreach ($case in $cases) {
            Write-Ini -Path $path -Text $case.Text
            Assert-Throws -Action { Update-RiseGptIni -Path $path -Scope $case.Scope } -Pattern $case.Pattern -Message ('weigert ' + $case.Text.Replace("`r`n", ' | '))
            Assert-Equal $case.Text (Read-Ini $path) 'het bestand is ongewijzigd'
        }
        Assert-Throws -Action { Update-RiseGptIni -Path $path -Scope 'beheerder' } -Pattern 'machine|nonadmin' -Message 'weigert een onbekende scope'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'gpt.ini: -WhatIf schrijft niets, de kenmerken blijven en een tweede aanroep voegt de groep niet nog een keer toe' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'gpt.ini'
        $preview = Update-RiseGptIni -Path $path -Scope machine -WhatIf
        Assert-True (-not (Test-Path -LiteralPath $path)) 'met -WhatIf komt er geen bestand'
        Assert-True ($preview.Text -match 'Version=1') 'het resultaat toont wat er zou komen'

        Write-Ini -Path $path -Text "[General]`r`nVersion=1`r`n"
        $before = Read-Ini $path
        $null = Update-RiseGptIni -Path $path -Scope machine -WhatIf
        Assert-Equal $before (Read-Ini $path) 'met -WhatIf blijft een bestaand bestand ongewijzigd'

        # Zo staat gpt.ini in System32\GroupPolicy: verborgen en een systeembestand.
        [System.IO.File]::SetAttributes($path, [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System -bor [System.IO.FileAttributes]::ReadOnly)
        $first = Update-RiseGptIni -Path $path -Scope machine
        $second = Update-RiseGptIni -Path $path -Scope machine
        $attributes = [System.IO.File]::GetAttributes($path)
        [System.IO.File]::SetAttributes($path, [System.IO.FileAttributes]::Normal)
        Assert-True ($first.ListChanged) 'de eerste aanroep voegt de groep toe'
        Assert-True (-not $second.ListChanged) 'de tweede aanroep voegt niets toe'
        Assert-Equal 1 (@([regex]::Matches((Read-Ini $path), [regex]::Escape($cse))).Count) 'de groep staat er een keer in'
        Assert-Equal 3 ([int] $second.NewVersion) 'elke aanroep verhoogt de versie'
        Assert-True (($attributes -band [System.IO.FileAttributes]::Hidden) -ne 0) 'verborgen blijft'
        Assert-True (($attributes -band [System.IO.FileAttributes]::System) -ne 0) 'systeembestand blijft'
        Assert-True (($attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) 'alleen lezen blijft'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Write-TestSummary
