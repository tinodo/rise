# register-host.ps1 - registreert de session host bij Azure Virtual Desktop zonder de DSC-extensie
# (op de VM: C:\RISE\bin\register-host.ps1). De extensie van de engine roept dit script aan en geeft het
# registratietoken mee als beschermde instelling.
# Volgorde (Learn: 'Add session hosts to a host pool', tabblad Command line):
#   msiexec /i <agent.msi> /quiet /norestart REGISTRATIONTOKEN=<token>
#   msiexec /i <bootloader.msi> /quiet /norestart
# Het script herstart de machine nooit: de engine herstart de VM nadat de extensie is geslaagd.
# Het token wordt nergens getoond of weggeschreven: niet in de uitvoer, niet in het logboek en niet in
# een foutmelding. Zonder -Apply is dit een plan: de commando's staan er met <token> in plaats van het token.
# Het script weigert te draaien als de eerste start niet is geslaagd.
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $RegistrationToken,
    [string] $AgentMsi,
    [string] $BootLoaderMsi,
    [string] $Root = 'C:\RISE',
    [string] $LibPath = (Join-Path $PSScriptRoot 'lib'),
    [switch] $Apply,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
Set-RiseRoot -Path $Root
Add-RiseRedaction -Secret $RegistrationToken

$script:Lines = New-Object System.Collections.Generic.List[string]

function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-RiseAscii -Text (Protect-RiseText -Text $Text -Redact @($RegistrationToken)) -MaxLength 400))
}

function Get-Provider {
    param([string] $Name, [scriptblock] $Default)
    if ($null -ne $Providers -and $Providers.ContainsKey($Name) -and $null -ne $Providers[$Name]) { return $Providers[$Name] }
    return $Default
}

function Invoke-Register {
    if ($Apply) { Start-RiseLog -Name 'register-host' }
    try {
        $mode = 'plan'
        if ($Apply) { $mode = 'apply' }
        Add-Line ('register-host.ps1 (' + $mode + ')' + $(if (-not $Apply) { ': er wordt niets gewijzigd; met -Apply installeert het script de agent.' } else { '' }))

        $tokenCheck = Test-RiseRegistrationToken -Token $RegistrationToken
        if (-not $tokenCheck.Valid) {
            Add-Line ('FOUT: het registratietoken is niet bruikbaar (' + $tokenCheck.Reason + ').')
            Write-RiseLog -Message ('token niet bruikbaar: ' + $tokenCheck.Reason) -Level ERROR
            return 1
        }

        $firstBoot = Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile)
        if (-not (Test-RiseObject $firstBoot) -or ((Get-RisePropertyValue $firstBoot 'result') -cne 'success')) {
            Add-Line 'FOUT: de eerste start is niet geslaagd (state\first-boot.json); de host wordt niet geregistreerd.'
            Write-RiseLog -Message 'eerste start niet geslaagd; registratie geweigerd' -Level ERROR
            return 1
        }

        $problems = Get-RiseMsiLoggingProblems -Reader (Get-Provider 'PolicyReader' $null)
        if (@($problems).Count -gt 0) {
            Add-Line ('FOUT: Windows Installer logt (' + (@($problems) -join ',') + '); het token zou in een logbestand kunnen komen.')
            Write-RiseLog -Message ('installatie geweigerd: ' + (@($problems) -join ',')) -Level ERROR
            return 1
        }

        $vendor = Get-RisePath -Name Vendor
        $agent = $AgentMsi
        $bootLoader = $BootLoaderMsi
        try {
            if (-not $agent) { $agent = Find-RiseVendorMsi -Directory $vendor -Pattern 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi' }
            if (-not $bootLoader) { $bootLoader = Find-RiseVendorMsi -Directory $vendor -Pattern 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64*.msi' }
        }
        catch {
            Add-Line ('FOUT: installatiebestand van de agent: ' + $_.Exception.Message)
            return 1
        }
        foreach ($path in $agent, $bootLoader) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                Add-Line ('FOUT: installatiebestand ontbreekt: ' + $path)
                return 1
            }
        }

        $installedList = & (Get-Provider 'InstalledProducts' { Get-RiseInstalledProductNames })
        $installed = @($installedList)
        $agentInstalled = @($installed | Where-Object { $_ -eq 'Remote Desktop Services Infrastructure Agent' }).Count -gt 0
        $bootLoaderInstalled = @($installed | Where-Object { $_ -eq 'Remote Desktop Agent Boot Loader' }).Count -gt 0

        $agentProperties = @('REGISTRATIONTOKEN=' + $RegistrationToken)
        Add-Line ('1. ' + (Get-RiseMsiCommandText -MsiPath $agent -Properties @('REGISTRATIONTOKEN=<token>')) + $(if ($agentInstalled) { ' (staat er al: wordt overgeslagen)' } else { '' }))
        Add-Line ('2. ' + (Get-RiseMsiCommandText -MsiPath $bootLoader) + $(if ($bootLoaderInstalled) { ' (staat er al: wordt overgeslagen)' } else { '' }))
        Add-Line '3. Geen herstart: de engine herstart de VM na het succes van de extensie.'
        if (-not $Apply) { return 0 }

        $runner = Get-Provider 'Runner' $null
        $timeout = 900
        if (-not $agentInstalled) {
            $arguments = @{ MsiPath = $agent; Properties = $agentProperties; Redact = @($RegistrationToken); TimeoutSeconds = $timeout }
            if ($null -ne $runner) { $arguments['Runner'] = $runner }
            $code = Invoke-RiseMsiInstall @arguments
            Write-RiseLog -Message ('agent: msiexec gaf code ' + $code)
            if (-not (Test-RiseMsiExitCode -ExitCode $code)) {
                Add-Line ('FOUT: de installatie van de agent gaf code ' + $code + '.')
                return 1
            }
        }
        else {
            Write-RiseLog -Message 'agent staat er al; overgeslagen'
        }
        if (-not $bootLoaderInstalled) {
            $arguments = @{ MsiPath = $bootLoader; Redact = @($RegistrationToken); TimeoutSeconds = $timeout }
            if ($null -ne $runner) { $arguments['Runner'] = $runner }
            $code = Invoke-RiseMsiInstall @arguments
            Write-RiseLog -Message ('boot loader: msiexec gaf code ' + $code)
            if (-not (Test-RiseMsiExitCode -ExitCode $code)) {
                Add-Line ('FOUT: de installatie van de boot loader gaf code ' + $code + '.')
                return 1
            }
        }
        else {
            Write-RiseLog -Message 'boot loader staat er al; overgeslagen'
        }
        Add-Line 'Agent en boot loader zijn geinstalleerd. De host meldt zich bij AVD; de engine herstart de VM.'
        return 0
    }
    catch {
        $message = Protect-RiseText -Text ('' + $_.Exception.Message) -Redact @($RegistrationToken)
        $Error.Clear()
        Write-RiseLog -Message ('registratie mislukt: ' + $message) -Level ERROR
        Add-Line ('FOUT: ' + (ConvertTo-RiseAscii -Text $message -MaxLength 200))
        return 1
    }
    finally {
        Stop-RiseLog
    }
}

$exitCode = Invoke-Register
foreach ($line in $script:Lines) { Write-Output $line }
exit $exitCode
