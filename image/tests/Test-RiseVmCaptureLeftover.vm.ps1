Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

# De verweesde profielen van het vastleggen (RiseVm.psm1, region Resten van het vastleggen): het profiel van het tijdelijke account
# waarmee Prepare-Capture.ps1 het image vastlegt, blijft als losse map in het image staan. De eerste start ruimt het op en de probe
# controleert dat. De providers zijn nagemaakt (Win32_UserProfile, de lokale accounts, het register); de mappen zijn echte mappen in een
# tijdelijke map. Er wordt niets aan deze machine veranderd.
$workspace = New-TestWorkspace
$sidA = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
$sidB = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
$sidC = 'S-1-5-21-1111111111-2222222222-3333333333-1003'
$sidD = 'S-1-5-21-1111111111-2222222222-3333333333-1004'
$sidE = 'S-1-5-21-1111111111-2222222222-3333333333-1005'
$sidF = 'S-1-5-21-1111111111-2222222222-3333333333-1006'
$entraSid = 'S-1-12-1-1111111111-2222222222-3333333333-4444444444'

# Een wereld: de mappen onder een nagemaakte gebruikersmap en wat de providers teruggeven. Calls bevat wat de opruiming verandert.
function New-CaptureWorld {
    $users = Join-Path $workspace ('gebruikers-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void] [System.IO.Directory]::CreateDirectory($users)
    return @{
        Users = $users
        Entries = (New-Object System.Collections.ArrayList)
        Folders = (New-Object System.Collections.ArrayList)
        Accounts = (New-Object System.Collections.ArrayList)
        Calls = (New-Object System.Collections.ArrayList)
        DeleteFails = $false
        DeleteIgnored = $false
        KeyIgnored = $false
        KeyFails = $false
    }
}

function New-CaptureFolder {
    param($World, [string] $Name, [string] $File = 'ntuser.dat')
    $path = Join-Path $World.Users $Name
    [void] [System.IO.Directory]::CreateDirectory($path)
    [System.IO.File]::WriteAllText((Join-Path $path $File), 'x')
    return $path
}

function Add-CaptureEntry {
    param($World, [string] $Path, [string] $Sid, [bool] $Loaded = $false)
    [void] $World.Entries.Add([pscustomobject]@{ Sid = $Sid; Path = $Path; Loaded = $Loaded })
}

function Add-CaptureFolderEntry {
    param($World, [string] $Path, [string] $Owner, [bool] $Reparse = $false)
    [void] $World.Folders.Add([pscustomobject]@{ Path = $Path; OwnerSid = $Owner; ReparsePoint = $Reparse })
}

function New-CaptureProvider {
    param($World)
    $w = $World
    $p = @{}
    $p['ProfileEntries'] = { , @($w.Entries.ToArray()) }.GetNewClosure()
    $p['ProfileFolders'] = { param($UsersRoot) , @($w.Folders.ToArray() | Where-Object { Test-Path -LiteralPath $_.Path }) }.GetNewClosure()
    $p['LocalAccounts'] = { , @($w.Accounts.ToArray()) }.GetNewClosure()
    $p['RemoveProfile'] = {
        param($Sid)
        [void] $w.Calls.Add('RemoveProfile ' + $Sid)
        if ($w.DeleteFails) { throw 'Delete weigert: het proces heeft geen toegang tot het bestand' }
        if ($w.DeleteIgnored) { return }
        foreach ($entry in @($w.Entries.ToArray() | Where-Object { $_.Sid -eq $Sid })) {
            if (Test-Path -LiteralPath $entry.Path) { Remove-Item -LiteralPath $entry.Path -Recurse -Force }
            $w.Entries.Remove($entry)
        }
    }.GetNewClosure()
    $p['RemoveProfileKey'] = {
        param($Sid, $Path)
        [void] $w.Calls.Add('RemoveProfileKey ' + $Sid + ' ' + [IO.Path]::GetFileName($Path))
        if ($w.KeyFails) { throw 'profile-key-path-differs' }
        if ($w.KeyIgnored) { return }
        foreach ($entry in @($w.Entries.ToArray() | Where-Object { $_.Sid -eq $Sid })) { $w.Entries.Remove($entry) }
    }.GetNewClosure()
    return $p
}

function Get-CaptureNames {
    param($Items)
    return (@($Items | ForEach-Object { [string] $_.Name } | Sort-Object) -join ',')
}

try {
    Invoke-ImageTest -Name 'Verweesde profielen: alleen rise-mappen van een lokaal account dat niet meer bestaat tellen mee' -Action {
        $w = New-CaptureWorld
        $users = $w.Users
        $orphan = New-CaptureFolder $w 'rise-sysprep'
        Add-CaptureEntry $w $orphan $sidA
        $loaded = New-CaptureFolder $w 'rise-lt-p1'
        Add-CaptureEntry $w $loaded $sidB $true
        $alive = New-CaptureFolder $w 'rise-student'
        Add-CaptureEntry $w $alive $sidC
        [void] $w.Accounts.Add([pscustomobject]@{ Name = 'rise-student'; Sid = $sidC })
        $sameName = New-CaptureFolder $w 'rise-exam'
        Add-CaptureEntry $w $sameName $sidD
        [void] $w.Accounts.Add([pscustomobject]@{ Name = 'Rise-Exam'; Sid = $sidF })
        $suffix = New-CaptureFolder $w 'rise-old.PCNAAM'
        Add-CaptureEntry $w $suffix $sidE
        $cloud = New-CaptureFolder $w 'rise-cloud'
        Add-CaptureEntry $w $cloud $entraSid
        $other = New-CaptureFolder $w 'student1'
        Add-CaptureEntry $w $other $sidA
        $elsewhere = Join-Path $workspace 'elders\rise-x'
        Add-CaptureEntry $w $elsewhere $sidA
        Add-CaptureEntry $w (Join-Path $orphan 'sub') $sidA
        Add-CaptureEntry $w (Join-Path $users 'rise-') $sidA
        Add-CaptureEntry $w (Join-Path $users 'rise-met spatie') $sidA
        Add-CaptureEntry $w (Join-Path $users 'rise-sysprep') 'S-1-5-18'
        Add-CaptureEntry $w (Join-Path $users 'rise-service') 'S-1-5-19'

        $found = Get-RiseCaptureLeftoverProfile -Provider (New-CaptureProvider $w) -UsersRoot $users
        Assert-Equal 'rise-lt-p1,rise-old.PCNAAM,rise-sysprep' (Get-CaptureNames $found) 'de profielen van accounts die niet meer bestaan'
        $byName = @{}
        foreach ($item in $found) { $byName[[string] $item.Name] = $item }
        Assert-Equal 'profile' $byName['rise-sysprep'].Source 'bron: een profielinvoer'
        Assert-Equal $sidA $byName['rise-sysprep'].Sid 'de SID van de invoer'
        Assert-Equal $orphan $byName['rise-sysprep'].Path 'het pad'
        Assert-True (-not $byName['rise-sysprep'].Loaded) 'niet geladen'
        Assert-True ($byName['rise-lt-p1'].Loaded) 'een geladen profiel telt mee en is als geladen herkenbaar'
        Assert-Equal $sidE $byName['rise-old.PCNAAM'].Sid 'een achtervoegsel van de computernaam bij de map telt mee'

        $none = Get-RiseCaptureLeftoverProfile -Provider (New-CaptureProvider (New-CaptureWorld)) -UsersRoot $users
        Assert-Equal 0 @($none).Count 'zonder profielen en mappen is de lijst leeg'
        Assert-True ($none -is [array]) 'een lege lijst blijft een lijst'
    }

    Invoke-ImageTest -Name 'Verweesde profielen: een map zonder profielinvoer telt alleen mee met een lokale SID als eigenaar die niet meer bestaat' -Action {
        $w = New-CaptureWorld
        $loose = New-CaptureFolder $w 'rise-loose'
        Add-CaptureFolderEntry $w $loose $sidA
        $tools = New-CaptureFolder $w 'rise-tools'
        Add-CaptureFolderEntry $w $tools 'S-1-5-32-544'
        $unknown = New-CaptureFolder $w 'rise-onbekend'
        Add-CaptureFolderEntry $w $unknown $null
        $link = New-CaptureFolder $w 'rise-link'
        Add-CaptureFolderEntry $w $link $sidA $true
        $alive = New-CaptureFolder $w 'rise-alive'
        Add-CaptureFolderEntry $w $alive $sidB
        [void] $w.Accounts.Add([pscustomobject]@{ Name = 'iemand'; Sid = $sidB })
        $named = New-CaptureFolder $w 'rise-named'
        Add-CaptureFolderEntry $w $named $sidC
        [void] $w.Accounts.Add([pscustomobject]@{ Name = 'rise-named'; Sid = $sidD })
        $covered = New-CaptureFolder $w 'rise-sysprep'
        Add-CaptureEntry $w $covered $sidE
        Add-CaptureFolderEntry $w $covered $sidE
        $found = Get-RiseCaptureLeftoverProfile -Provider (New-CaptureProvider $w) -UsersRoot $w.Users
        Assert-Equal 'rise-loose,rise-sysprep' (Get-CaptureNames $found) 'alleen de losse map met een lokale eigenaar die niet bestaat, en het profiel'
        $byName = @{}
        foreach ($item in $found) { $byName[[string] $item.Name] = $item }
        Assert-Equal 'folder' $byName['rise-loose'].Source 'bron: een map'
        Assert-Equal $sidA $byName['rise-loose'].Sid 'de eigenaar'
        Assert-Equal 'profile' $byName['rise-sysprep'].Source 'een map met een profielinvoer is een keer genoemd, als profiel'
    }

    Invoke-ImageTest -Name 'Verweesde profielen: opruimen zonder -Apply is een plan en verandert niets; met -Apply gaat elk profiel weg en een geladen profiel niet' -Action {
        $w = New-CaptureWorld
        $orphan = New-CaptureFolder $w 'rise-sysprep'
        Add-CaptureEntry $w $orphan $sidA
        $loaded = New-CaptureFolder $w 'rise-lt-p1'
        Add-CaptureEntry $w $loaded $sidB $true
        $loose = New-CaptureFolder $w 'rise-loose'
        Add-CaptureFolderEntry $w $loose $sidC
        $alive = New-CaptureFolder $w 'rise-student'
        Add-CaptureEntry $w $alive $sidD
        [void] $w.Accounts.Add([pscustomobject]@{ Name = 'rise-student'; Sid = $sidD })
        $cloud = New-CaptureFolder $w 'rise-cloud'
        Add-CaptureEntry $w $cloud $entraSid
        $provider = New-CaptureProvider $w

        $plan = Remove-RiseCaptureLeftoverProfile -Provider $provider -UsersRoot $w.Users
        Assert-Equal 3 @($plan).Count 'het plan noemt drie profielen'
        Assert-Equal 'loaded,planned,planned' (@($plan | ForEach-Object { $_.Result } | Sort-Object) -join ',') 'planned, en loaded voor het geladen profiel'
        Assert-Equal 0 $w.Calls.Count 'een plan roept niets aan dat verandert'
        foreach ($path in $orphan, $loaded, $loose, $alive, $cloud) { Assert-True (Test-Path -LiteralPath $path) ('een plan laat de map staan: ' + (Split-Path -Leaf $path)) }

        $results = Remove-RiseCaptureLeftoverProfile -Apply -Provider $provider -UsersRoot $w.Users
        $outcome = @{}
        foreach ($item in $results) { $outcome[[string] $item.Name] = $item }
        Assert-Equal 'removed' $outcome['rise-sysprep'].Result 'het verweesde profiel is verwijderd'
        Assert-Equal 'loaded' $outcome['rise-lt-p1'].Result 'een geladen profiel wordt gemeld'
        Assert-Equal 'het profiel is geladen' $outcome['rise-lt-p1'].Detail 'met de reden'
        Assert-Equal 'removed' $outcome['rise-loose'].Result 'de losse map is verwijderd'
        Assert-True (-not (Test-Path -LiteralPath $orphan)) 'de map van het profiel is weg'
        Assert-True (-not (Test-Path -LiteralPath $loose)) 'de losse map is weg'
        Assert-True (Test-Path -LiteralPath $loaded) 'de map van het geladen profiel blijft'
        Assert-True (Test-Path -LiteralPath $alive) 'de map van een bestaand account blijft'
        Assert-True (Test-Path -LiteralPath $cloud) 'de map van een Entra-profiel blijft'
        Assert-Equal ('RemoveProfile ' + $sidA + ',RemoveProfileKey ' + $sidA + ' rise-sysprep') ($w.Calls -join ',') 'een profiel: eerst Delete, dan de invoer in ProfileList (die er al niet meer is); een losse map zonder aanroep'
        $left = Get-RiseCaptureLeftoverProfile -Provider $provider -UsersRoot $w.Users
        Assert-Equal 'rise-lt-p1' (Get-CaptureNames $left) 'er blijft alleen het geladen profiel over'

        $again = Remove-RiseCaptureLeftoverProfile -Apply -Provider $provider -UsersRoot $w.Users
        Assert-Equal 'loaded' (@($again | ForEach-Object { $_.Result }) -join ',') 'een tweede keer: alleen het geladen profiel, nog steeds niet verwijderd'
    }

    Invoke-ImageTest -Name 'Verweesde profielen: weigert Delete, dan gaan de map en de invoer in ProfileList zelf weg; lukt niets, dan failed met de reden' -Action {
        $w = New-CaptureWorld
        $w.DeleteFails = $true
        $orphan = New-CaptureFolder $w 'rise-sysprep'
        Add-CaptureEntry $w $orphan $sidA
        $results = Remove-RiseCaptureLeftoverProfile -Apply -Provider (New-CaptureProvider $w) -UsersRoot $w.Users
        Assert-Equal 'removed' $results[0].Result 'Delete weigerde maar het profiel is toch weg'
        Assert-True (-not (Test-Path -LiteralPath $orphan)) 'de map is zelf verwijderd'
        Assert-Equal ('RemoveProfile ' + $sidA + ',RemoveProfileKey ' + $sidA + ' rise-sysprep') ($w.Calls -join ',') 'Delete, dan de invoer'

        # De invoer in ProfileList past niet bij de map: dan wordt hij niet verwijderd en is het een mislukking.
        $w = New-CaptureWorld
        $w.DeleteFails = $true
        $w.KeyFails = $true
        $orphan = New-CaptureFolder $w 'rise-sysprep'
        Add-CaptureEntry $w $orphan $sidA
        $results = Remove-RiseCaptureLeftoverProfile -Apply -Provider (New-CaptureProvider $w) -UsersRoot $w.Users
        Assert-Equal 'failed' $results[0].Result 'de invoer is niet te verwijderen'
        Assert-Equal 'profile-key-path-differs' $results[0].Detail 'de reden staat erbij'

        # Niets helpt: Delete doet niets en de invoer blijft staan, ook al is de map weg.
        $w = New-CaptureWorld
        $w.DeleteIgnored = $true
        $w.KeyIgnored = $true
        $orphan = New-CaptureFolder $w 'rise-sysprep'
        Add-CaptureEntry $w $orphan $sidA
        $results = Remove-RiseCaptureLeftoverProfile -Apply -Provider (New-CaptureProvider $w) -UsersRoot $w.Users
        Assert-Equal 'failed' $results[0].Result 'de invoer blijft staan: niet weg'
        Assert-Equal 'staat er nog' $results[0].Detail 'zonder foutmelding zegt het resultaat dat het er nog staat'

        # Een bestand in gebruik: de map blijft staan, de rest gaat door.
        $w = New-CaptureWorld
        $w.DeleteIgnored = $true
        $w.KeyIgnored = $true
        $locked = New-CaptureFolder $w 'rise-locked'
        Add-CaptureEntry $w $locked $sidA
        $free = New-CaptureFolder $w 'rise-free'
        Add-CaptureFolderEntry $w $free $sidB
        $stream = [System.IO.File]::Open((Join-Path $locked 'ntuser.dat'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try { $results = Remove-RiseCaptureLeftoverProfile -Apply -Provider (New-CaptureProvider $w) -UsersRoot $w.Users } finally { $stream.Dispose() }
        $outcome = @{}
        foreach ($item in $results) { $outcome[[string] $item.Name] = $item }
        Assert-Equal 'failed' $outcome['rise-locked'].Result 'een bestand in gebruik is een mislukking'
        Assert-Equal 'removed' $outcome['rise-free'].Result 'de andere map is wel verwijderd'
        Assert-True (Test-Path -LiteralPath $locked) 'de map met het bestand in gebruik blijft'
        Assert-True (-not (Test-Path -LiteralPath $free)) 'de andere map is weg'
    }

    Invoke-ImageTest -Name 'Verweesde profielen: een onbekende provider is een fout en een provider die faalt, geeft een fout (niet vast te stellen)' -Action {
        $threw = $false
        try { [void] (Get-RiseCaptureLeftoverProfile -Provider @{ Onbekend = { } } -UsersRoot $workspace) } catch { $threw = ($_.Exception.Message -eq 'provider-unknown') }
        Assert-True $threw 'een onbekende providernaam geeft provider-unknown'

        $w = New-CaptureWorld
        $provider = New-CaptureProvider $w
        $provider['ProfileEntries'] = { throw 'WMI geweigerd' }
        $threw = $false
        try { [void] (Get-RiseCaptureLeftoverProfile -Provider $provider -UsersRoot $w.Users) } catch { $threw = $true }
        Assert-True $threw 'een provider die faalt, geeft een fout: dan is niet vast te stellen of er iets staat'
        $provider = New-CaptureProvider $w
        $provider['LocalAccounts'] = { throw 'Get-LocalUser kapot' }
        $threw = $false
        try { [void] (Get-RiseCaptureLeftoverProfile -Provider $provider -UsersRoot $w.Users) } catch { $threw = $true }
        Assert-True $threw 'zonder de lijst met accounts wordt er niets verwijderd of gemeld als leeg'
    }

    Invoke-ImageTest -Name 'Verweesde profielen: Remove-RiseTree verwijdert een map met een alleen-lezen bestand en volgt een koppeling niet' -Action {
        $root = Join-Path $workspace 'boom'
        [void] [System.IO.Directory]::CreateDirectory((Join-Path $root 'a\b'))
        [System.IO.File]::WriteAllText((Join-Path $root 'a\b\leeg.txt'), 'x')
        [System.IO.File]::WriteAllText((Join-Path $root 'a\alleen-lezen.txt'), 'x')
        [System.IO.File]::SetAttributes((Join-Path $root 'a\alleen-lezen.txt'), [System.IO.FileAttributes]::ReadOnly)
        $outside = Join-Path $workspace 'buiten'
        [void] [System.IO.Directory]::CreateDirectory($outside)
        [System.IO.File]::WriteAllText((Join-Path $outside 'blijft.txt'), 'blijft')
        $madeJunction = $true
        try { New-Item -ItemType Junction -Path (Join-Path $root 'a\koppeling') -Target $outside | Out-Null } catch { $madeJunction = $false }
        Remove-RiseTree -Path $root
        Assert-True (-not (Test-Path -LiteralPath $root)) 'de hele boom is weg'
        Assert-True (Test-Path -LiteralPath (Join-Path $outside 'blijft.txt')) 'wat achter een koppeling staat, blijft'
        if (-not $madeJunction) { 'SKIP: een koppeling maken lukte niet op deze machine' | Out-Host }
        Remove-RiseTree -Path (Join-Path $workspace 'bestaat-niet')
    }

    Invoke-ImageTest -Name 'Verweesde profielen: de echte lezers van de mappen en de profielen geven de verwachte vorm' -Action {
        $users = Join-Path $workspace 'echte-gebruikers'
        [void] [System.IO.Directory]::CreateDirectory((Join-Path $users 'rise-echt'))
        [void] [System.IO.Directory]::CreateDirectory((Join-Path $users 'student'))
        $real = New-RiseCaptureProviders
        $folders = & $real['ProfileFolders'] $users
        Assert-Equal 1 @($folders).Count 'alleen de map rise-... onder de gebruikersmap'
        Assert-Equal (Join-Path $users 'rise-echt') $folders[0].Path 'het pad'
        Assert-True ($folders[0].ReparsePoint -eq $false) 'geen koppeling'
        Assert-True ($null -eq $folders[0].OwnerSid -or ([string] $folders[0].OwnerSid) -match '^S-1-') 'de eigenaar is een SID'
        $missing = & $real['ProfileFolders'] (Join-Path $workspace 'bestaat-niet')
        Assert-Equal 0 @($missing).Count 'een gebruikersmap die niet bestaat geeft een lege lijst'
        $accounts = & $real['LocalAccounts']
        Assert-True ($accounts -is [array]) 'de lokale accounts zijn een lijst'
        $entries = & $real['ProfileEntries']
        Assert-True ($entries -is [array]) 'de profielen zijn een lijst'
        foreach ($entry in @($entries | Select-Object -First 3)) { Assert-True ($entry.Loaded -is [bool]) 'Loaded is waar of onwaar' }
        $found = Get-RiseCaptureLeftoverProfile -UsersRoot $users
        Assert-True (-not (@($found | ForEach-Object { $_.Name }) -contains 'student')) 'een map zonder rise- telt nooit mee'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
