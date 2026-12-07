$ErrorActionPreference = 'Stop'

# ---- Settings ----
# Report only. Set to $false once the dry-run output looks right.
$DryRun = $true
# Where the profile containers live. Leave blank to read VHDLocations from this host's FSLogix settings.
$ShareRoot = ''
# Profiles to leave alone. SID exclusions are exact; name exclusions apply across tenants.
$ExcludeSids = @()
$ExcludeUsers = @()
# Reset a profile when CREDHIST holds at least this many entries (24-byte header + 144 bytes per entry)
$MaxCredHistEntries = 40
# Safety cap on resets per run
$MaxResetsPerRun = 25
# Use a location restricted to trusted administrators. Each reset gets a unique
# directory under <BackupRoot>\<user>, containing Protect and manifest.json.
$BackupRoot = 'C:\Temp\DpapiBackups'
$LogRoot = 'C:\Temp\DpapiMaintenance'
# ----------------------------------------

$headerBytes = 24
$entryBytes = 144
$thresholdBytes = $headerBytes + ($entryBytes * $MaxCredHistEntries)

New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null
$logPath = Join-Path $LogRoot ('{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))

function Say([string]$message) {
    $line = '{0:HH:mm:ss} {1}' -f (Get-Date), $message
    Add-Content -LiteralPath $logPath -Value $line
    if (Get-Command OutputWriter -ErrorAction SilentlyContinue) { OutputWriter($line) } else { Write-Host $line }
}

function Get-ProtectInventory([string]$path) {
    $root = Get-Item -LiteralPath $path -Force
    if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular directory at '$path'."
    }

    $entries = @{}
    $fileCount = 0
    $bytes = [int64]0
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($root.FullName)
    while ($pending.Count -gt 0) {
        foreach ($item in Get-ChildItem -LiteralPath ($pending.Pop()) -Force -ErrorAction Stop) {
            $relative = $item.FullName.Substring($root.FullName.Length + 1)
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing to back up a link or other reparse point: '$($item.FullName)'."
            }
            if ($item.PSIsContainer) {
                $entries.Add($relative, 'Directory')
                $pending.Push($item.FullName)
            }
            else {
                $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
                $entries.Add($relative, ('File:{0}:{1}' -f $item.Length, $hash))
                $fileCount++
                $bytes += $item.Length
            }
        }
    }

    [pscustomobject]@{
        Entries = $entries
        Files   = $fileCount
        Bytes   = $bytes
    }
}

function Assert-BackupMatches($source, $backup) {
    if ($source.Entries.Count -ne $backup.Entries.Count) {
        throw 'Backup verification failed: the number of paths differs; nothing changed.'
    }
    foreach ($relative in $source.Entries.Keys) {
        if (-not $backup.Entries.ContainsKey($relative) -or $source.Entries[$relative] -ne $backup.Entries[$relative]) {
            throw "Backup verification failed for '$relative'; nothing changed."
        }
    }
}

function Copy-Tree([string]$source, [string]$destination) {
    New-Item -ItemType Directory -Path $destination | Out-Null
    & robocopy.exe $source $destination /E /B /COPY:DATSO /DCOPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy failed copying '$source' to '$destination' (exit code $LASTEXITCODE)."
    }
}

function Mount-ProfileDisk([string]$vhdPath, [bool]$readOnly, [ref]$mounted) {
    if ((Get-DiskImage -ImagePath $vhdPath).Attached) {
        throw 'The profile disk is already attached on this host.'
    }
    if ($readOnly) {
        Mount-DiskImage -ImagePath $vhdPath -Access ReadOnly | Out-Null
    }
    else {
        Mount-DiskImage -ImagePath $vhdPath -Access ReadWrite | Out-Null
    }
    # Record ownership before any partition lookup or drive-letter assignment can fail.
    $mounted.Value = $true

    $partition = Get-DiskImage -ImagePath $vhdPath | Get-Disk | Get-Partition |
        Where-Object { $_.Type -eq 'Basic' } | Select-Object -First 1
    if (-not $partition) { throw 'No data partition found in the VHDX.' }

    if (-not $partition.DriveLetter) {
        $partition | Add-PartitionAccessPath -AssignDriveLetter | Out-Null
        $partition = Get-Partition -DiskNumber $partition.DiskNumber -PartitionNumber $partition.PartitionNumber
    }

    return ('{0}:\Profile\AppData\Roaming\Microsoft\Protect' -f $partition.DriveLetter)
}

function Dismount-ProfileDisk([string]$vhdPath) {
    try {
        Dismount-DiskImage -ImagePath $vhdPath | Out-Null
    }
    catch {
        Say "ERROR: could not dismount ${vhdPath}; stopping this run: $($_.Exception.Message)"
        throw
    }
}

function Get-ProfileIdentity([string]$name) {
    $sidPattern = 'S-1-\d+(?:-\d+)+'
    $bySid = [regex]::Match($name, "^(?<sid>$sidPattern)_(?<user>.+)$", 'IgnoreCase')
    $byUser = [regex]::Match($name, "^(?<user>.+)_(?<sid>$sidPattern)$", 'IgnoreCase')
    if ($bySid.Success -eq $byUser.Success) { return }
    $identity = if ($bySid.Success) { $bySid } else { $byUser }
    [pscustomobject]@{
        User = $identity.Groups['user'].Value
        Sid  = $identity.Groups['sid'].Value
    }
}

$shareRoots = @()
if ($ShareRoot) {
    $shareRoots = @($ShareRoot)
}
else {
    foreach ($regPath in 'HKLM:\SOFTWARE\Policies\FSLogix\Profiles', 'HKLM:\SOFTWARE\FSLogix\Profiles') {
        if ($shareRoots.Count -gt 0) { break }
        $locations = (Get-ItemProperty -Path $regPath -Name VHDLocations -ErrorAction SilentlyContinue).VHDLocations
        $shareRoots = @($locations | ForEach-Object { $_ -split ';' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
}
if ($shareRoots.Count -eq 0) {
    throw 'No profile location found. Set $ShareRoot, or check VHDLocations in the FSLogix settings on this host.'
}

Say ('DPAPI maintenance on {0}. DryRun={1}. Threshold={2} entries ({3} bytes).' -f $env:COMPUTERNAME, $DryRun, $MaxCredHistEntries, $thresholdBytes)
Say ('Profile location(s): {0}' -f ($shareRoots -join '; '))
Say ('Excluding SIDs: {0}  Names: {1}' -f ($ExcludeSids -join ', '), ($ExcludeUsers -join ', '))

foreach ($root in $shareRoots) {
    if (-not (Test-Path -LiteralPath $root)) {
        throw "Cannot reach $root. Check the storage credential is saved for SYSTEM on this host."
    }
}

$sessionLines = @()
try { $sessionLines = @(quser 2>$null) } catch { }

$allFolders = @(foreach ($root in $shareRoots) { Get-ChildItem -LiteralPath $root -Directory })
$folders = @(foreach ($folder in $allFolders | Sort-Object Name) {
    $identity = Get-ProfileIdentity $folder.Name
    if ($identity) {
        [pscustomobject]@{ Folder = $folder; User = $identity.User; Sid = $identity.Sid }
    }
})
Say ('Found {0} recognized profile folders; ignored {1} unrecognized folders.' -f $folders.Count, ($allFolders.Count - $folders.Count))
if ($folders.Count -eq 0) {
    throw 'No recognized profile folders. Expected SID_username or username_SID under the configured shares.'
}

$results = New-Object System.Collections.Generic.List[object]
$script:resets = 0

function Invoke-DiskCheck([string]$user, [string]$label, [string]$vhdPath, [string]$backupSuffix) {
    # Phase 1: read-only check of CREDHIST
    $credBytes = $null
    $mounted = $false
    try {
        $protect = Mount-ProfileDisk $vhdPath $true ([ref]$mounted)
        $credFile = Join-Path $protect 'CREDHIST'
        if (Test-Path -LiteralPath $credFile) {
            $credBytes = (Get-Item -LiteralPath $credFile -Force).Length
        }
    }
    catch {
        $results.Add([pscustomobject]@{ User = $label; Result = 'SKIPPED'; Detail = "could not mount (in use elsewhere?): $($_.Exception.Message)" })
        return
    }
    finally {
        if ($mounted) { Dismount-ProfileDisk $vhdPath }
    }

    if ($null -eq $credBytes) {
        $results.Add([pscustomobject]@{ User = $label; Result = 'OK'; Detail = 'no CREDHIST' })
        return
    }

    $entries = [math]::Floor(($credBytes - $headerBytes) / $entryBytes)

    if ($credBytes -lt $thresholdBytes) {
        $results.Add([pscustomobject]@{ User = $label; Result = 'OK'; Detail = "CREDHIST $credBytes bytes (~$entries entries)" })
        return
    }

    if ($DryRun) {
        $results.Add([pscustomobject]@{ User = $label; Result = 'WOULD RESET'; Detail = "CREDHIST $credBytes bytes (~$entries entries)" })
        return
    }

    if ($script:resets -ge $MaxResetsPerRun) {
        $results.Add([pscustomobject]@{ User = $label; Result = 'DEFERRED'; Detail = "run limit of $MaxResetsPerRun reached; CREDHIST $credBytes bytes" })
        return
    }

    # Phase 2: back up, verify, then empty the Protect folder
    $mounted = $false
    try {
        $protect = Mount-ProfileDisk $vhdPath $false ([ref]$mounted)
        $credFile = Join-Path $protect 'CREDHIST'
        if (-not (Test-Path -LiteralPath $credFile -PathType Leaf) -or
            (Get-Item -LiteralPath $credFile -Force).Length -ne $credBytes) {
            $results.Add([pscustomobject]@{ User = $label; Result = 'SKIPPED'; Detail = 'CREDHIST changed since the read-only check' })
            return
        }

        $before = Get-ProtectInventory $protect
        $userBackupRoot = Join-Path $BackupRoot $user
        New-Item -ItemType Directory -Path $userBackupRoot -Force | Out-Null
        $backupDir = Join-Path $userBackupRoot ('{0:yyyyMMdd-HHmmss}-reset{1}-{2}' -f (Get-Date), $backupSuffix, [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $backupDir | Out-Null
        $backupProtect = Join-Path $backupDir 'Protect'

        Copy-Tree $protect $backupProtect
        $copied = Get-ProtectInventory $backupProtect
        Assert-BackupMatches $before $copied
        Assert-BackupMatches (Get-ProtectInventory $protect) $copied

        [pscustomobject]@{
            User    = $user
            Action  = 'Reset'
            VhdPath = $vhdPath
            Created = (Get-Date).ToString('o')
            Files   = $before.Files
            Bytes   = $before.Bytes
            Host    = $env:COMPUTERNAME
            Reason  = "CREDHIST $credBytes bytes (~$entries entries)"
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $backupDir 'manifest.json')

        # Count attempts too: an interrupted deletion can leave a partially reset profile.
        $script:resets++
        Get-ChildItem -LiteralPath $protect -Force | Remove-Item -Recurse -Force

        $results.Add([pscustomobject]@{ User = $label; Result = 'RESET'; Detail = "was ~$entries entries; backup $backupDir" })
    }
    catch {
        $results.Add([pscustomobject]@{ User = $label; Result = 'ERROR'; Detail = $_.Exception.Message })
    }
    finally {
        if ($mounted) { Dismount-ProfileDisk $vhdPath }
    }
}

foreach ($profile in $folders) {
    $folder = $profile.Folder
    $user = $profile.User
    $sid = $profile.Sid

    if (($ExcludeUsers -contains $user) -or ($ExcludeSids -contains $sid)) {
        $results.Add([pscustomobject]@{ User = $user; Result = 'EXCLUDED'; Detail = $sid })
        continue
    }

    $userPattern = '(?i)\b' + [regex]::Escape($user) + '\b'
    if (@($sessionLines | Where-Object { $_ -match $userPattern }).Count -gt 0) {
        $results.Add([pscustomobject]@{ User = $user; Result = 'SKIPPED'; Detail = 'has a session on this host' })
        continue
    }

    $vhds = @(Get-ChildItem -LiteralPath $folder.FullName -File -Filter 'Profile*.vhd*' |
        Where-Object { $_.Extension -in '.vhd', '.vhdx' } | Sort-Object Name)
    if ($vhds.Count -eq 0) {
        $results.Add([pscustomobject]@{ User = $user; Result = 'SKIPPED'; Detail = 'no Profile VHD(X) found' })
        continue
    }

    # A user can have more than one profile disk (for example one per host pool). Each is checked and reset on its own.
    foreach ($vhdFile in $vhds) {
        if ($vhds.Count -eq 1) {
            Invoke-DiskCheck $user $user $vhdFile.FullName ''
        }
        else {
            $label = '{0} [{1}]' -f $user, $vhdFile.Name
            Invoke-DiskCheck $user $label $vhdFile.FullName ('-' + [IO.Path]::GetFileNameWithoutExtension($vhdFile.Name))
        }
    }
}

foreach ($r in $results) {
    Say ('{0,-12} {1,-52} {2}' -f $r.Result, $r.User, $r.Detail)
}

$summary = $results | Group-Object Result | ForEach-Object { '{0}={1}' -f $_.Name, $_.Count }
Say ('Summary: ' + ($summary -join '  '))
Say "Log: $logPath"

$errors = @($results | Where-Object { $_.Result -eq 'ERROR' }).Count
if ($errors -gt 0) {
    throw "$errors profile(s) failed. See $logPath"
}
