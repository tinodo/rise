Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Hulp voor de live-toetsen die een meetscript als SYSTEM laten draaien, zoals Run Command op de VM. Geen toets: de bestandsnaam heeft geen streepje, dus Run-LiveTests.ps1 slaat het over.
# Een live-toets laadt dit bestand pas na LiveGuard.ps1 en Assert-LiveEnvironment (zie Test-Hygiene.ps1).

# Leest een bestand waar een ander proces nog in schrijft, zonder die schrijver te blokkeren: de lezer deelt schrijftoegang (de gewone ReadAllText niet, en dan faalt AppendAllText
# van het meetscript op een deelschending als de toets precies dan leest).
function Read-SharedText {
    param([string] $Path)
    $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        $reader = New-Object System.IO.StreamReader($stream)
        return $reader.ReadToEnd()
    }
    finally {
        $stream.Dispose()
    }
}

# Draait een script als SYSTEM met een eenmalige taak en geeft de regels terug die het script naar het uitvoerbestand (out.txt in Directory) schreef; de laatste hoort KLAAR te zijn.
# Het script parseert eerst, zodat een fout in het meetscript meteen een duidelijke melding geeft. Een taak die niet klaar komt, wordt gestopt en daarna weggehaald.
function Invoke-AsSystem {
    param([string] $ScriptText, [string] $Directory, [int] $TimeoutSeconds, [string] $TaskName = 'RISE LiveSystem', [int] $LimitMinutes = 10)
    [void] [System.IO.Directory]::CreateDirectory($Directory)
    $scriptPath = Join-Path $Directory 'measure.ps1'
    $outPath = Join-Path $Directory 'out.txt'
    [System.IO.File]::WriteAllText($scriptPath, $ScriptText)
    $tokens = $null
    $errors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { throw ('het meetscript parseert niet: ' + $errors[0].Message + ' (regel ' + $errors[0].Extent.StartLineNumber + ')') }
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $powershell -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $LimitMinutes) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    [void] (Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force)
    $finished = $false
    try {
        Start-ScheduledTask -TaskName $TaskName
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
            Start-Sleep -Seconds 3
            $text = ''
            try { if ([System.IO.File]::Exists($outPath)) { $text = Read-SharedText -Path $outPath } } catch { $text = '' }
            if ($text.Contains('KLAAR')) { $finished = $true; break }
            $task = Get-ScheduledTask -TaskName $TaskName
            $info = Get-ScheduledTaskInfo -TaskName $TaskName
            if ([string] $task.State -eq 'Ready' -and [int64] $info.LastTaskResult -ne 267011L -and $watch.Elapsed.TotalSeconds -gt 20) { break }
        }
        for ($i = 0; $i -lt 10; $i++) {
            if ([string] (Get-ScheduledTask -TaskName $TaskName).State -ne 'Running') { break }
            Start-Sleep -Seconds 3
        }
        if ([string] (Get-ScheduledTask -TaskName $TaskName).State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
    }
    finally {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    $lines = @()
    if ([System.IO.File]::Exists($outPath)) {
        $lines = @((Read-SharedText -Path $outPath) -split "`r?`n")
        if ($lines.Count -ge 1 -and $lines[$lines.Count - 1] -eq '') { $lines = @($lines | Select-Object -First ($lines.Count - 1)) }
    }
    return [pscustomobject]@{ Lines = $lines; Finished = $finished }
}
