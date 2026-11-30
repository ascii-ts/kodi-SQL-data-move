<#
.SYNOPSIS
    Reconcile a Kodi MySQL library with an SSD share and its archive.
.DESCRIPTION
    Scans the configured folders, reports proposed changes, and presents an interactive menu.
    The SSD is preferred for duplicates; watched state is preserved. Missing files are
    searched by filename across the archive. Database-only entries require confirmation.
    Run with Kodi stopped and do not modify either share during the scan or changes.
    MySQL TLS is required by default; -SslMode Preferred allows unencrypted connections.
    VerifyFull provides server identity verification when certificates are configured.
    A database backup is created before the first change unless -NoBackup is specified.
    Backups contain table data, not triggers, routines, events or views: keep a full
    independent MySQL backup as well. Backups are retained unless -KeepBackups is
    set to a positive number. Each selected operation uses a transaction.
    Configure all four roots to refer to the same SSD and archive shares as Kodi.
    Reports and transcripts contain media names and paths; protect or remove them
    before sharing. Passwords are requested securely and are not saved.
    Edit the parameter defaults for your environment. Set a string default to ''
    or Folders to @() to request it interactively.
.PARAMETER Server
    MySQL server hostname or IP address.
.PARAMETER Port
    MySQL port; defaults to 3306.
.PARAMETER User
    MySQL account with access to the Kodi video database and backup privileges.
.PARAMETER Password
    MySQL password as a SecureString. If omitted it is requested securely.
.PARAMETER SslMode
    MySQL TLS mode. Required encrypts without verifying server identity.
    VerifyFull also verifies the server certificate and hostname.
    Preferred may fall back to an unencrypted connection.
.PARAMETER Database
    Kodi video database; if omitted the latest available video database is selected.
.PARAMETER SmbSsdRoot
    SSD SMB share root as stored in Kodi, for example smb://nas/ssd/.
.PARAMETER SmbHddRoot
    Archive SMB share root as stored in Kodi, for example smb://nas/archive/.
.PARAMETER LocalSsdRoot
    Absolute Windows drive or UNC path to the same SSD share.
.PARAMETER LocalHddRoot
    Absolute Windows drive or UNC path to the same archive share.
.PARAMETER Folders
    Media folder names relative to each share root, for example Movies and TV Shows.
    The names must match on both shares.
.PARAMETER NoBackup
    Skip the table-data backup. Maintain a separate complete MySQL backup regardless.
.PARAMETER KeepBackups
    Maximum number of table-data backups to retain; zero retains all backups.
.PARAMETER LogDir
    Directory for transcripts and per-scan CSV reports.
.EXAMPLE
    .\Sync-KodiSsdToArchive.ps1
.EXAMPLE
    $password = Read-Host 'MySQL password' -AsSecureString
    .\Sync-KodiSsdToArchive.ps1 -Server nas -User kodi -Password $password
#>
[CmdletBinding()]
param(
    [string]   $Server        = '192.168.2.5',
    [int]      $Port          = 3306,
    [string]   $User          = 'kodi',
    [securestring] $Password,
    [ValidateSet('Required', 'VerifyCA', 'VerifyFull', 'Preferred')]
    [string] $SslMode = 'Required',
    # Empty selects the latest Kodi video database.
    [string]   $Database      = '',

    [string]   $SmbSsdRoot    = 'smb://192.168.2.5/downloads/',
    [string]   $SmbHddRoot    = 'smb://192.168.2.5/archive/',
    [string]   $LocalSsdRoot  = 'X:\',
    [string]   $LocalHddRoot  = 'U:\',
    [string[]] $Folders       = @('filme', 'serien'),

    [switch]   $NoBackup,
    [int]      $KeepBackups   = 0,
    [string]   $LogDir        = (Join-Path $PSScriptRoot 'logs')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Helpers -------------------------------------------------------------------------------------
$cn = 'kodisync'

function Q  ([string]$Sql, [hashtable]$P = @{}) { Write-Output -NoEnumerate @(Invoke-SqlQuery -ConnectionName $cn -Query $Sql -Parameters $P -WarningAction SilentlyContinue) }
function S  ([string]$Sql, [hashtable]$P = @{}) { Invoke-SqlScalar -ConnectionName $cn -Query $Sql -Parameters $P }
function U  ([string]$Sql, [hashtable]$P = @{}) { [int](Invoke-SqlUpdate -ConnectionName $cn -Query $Sql -Parameters $P) }

function Add-Slash([string]$s, [string]$sep) { if ($s.EndsWith($sep)) { $s } else { $s + $sep } }

# Matches Kodi CURL::Encode() for image URLs.
function ConvertTo-KodiUrlEncoded([string]$s) {
    $sb = [Text.StringBuilder]::new()
    foreach ($b in [Text.Encoding]::UTF8.GetBytes($s)) {
        if (($b -ge 0x30 -and $b -le 0x39) -or ($b -ge 0x41 -and $b -le 0x5A) -or ($b -ge 0x61 -and $b -le 0x7A) -or
            ('-._!()'.IndexOf([char]$b) -ge 0)) { [void]$sb.Append([char]$b) }
        else { [void]$sb.AppendFormat('%{0:x2}', $b) }
    }
    $sb.ToString()
}

function Get-ParentSmb([string]$p) {
    $t = $p.TrimEnd('/')
    $i = $t.LastIndexOf('/')
    if ($i -lt 0) { return $null }
    $t.Substring(0, $i + 1)
}

# smb://nas/downloads/filme/X/  ->  filme\X
function ConvertTo-Rel([string]$smb, [string]$root) { $smb.Substring($root.Length).TrimEnd('/').Replace('/', '\') }

function Test-Archive([string]$rel, [ValidateSet('Container', 'Leaf')]$Type) {
    Test-Path -LiteralPath (Join-Path $LocalHddRoot $rel) -PathType $Type
}

function Get-PathId([string]$p) {
    $r = S 'SELECT MIN(idPath) FROM path WHERE strPath = @p' @{ p = $p }
    if ($r -is [DBNull] -or $null -eq $r) { $null } else { [int]$r }
}

function Test-FileReferenced([int]$idFile) {
    [int](S 'SELECT (SELECT COUNT(*) FROM movie WHERE idFile=@f) + (SELECT COUNT(*) FROM episode WHERE idFile=@f) + (SELECT COUNT(*) FROM musicvideo WHERE idFile=@f)' @{ f = $idFile }) -gt 0
}

# Merge watched state and resume point into the SSD entry, then remove the archive entry.
$script:TouchedShows = [Collections.Generic.HashSet[int]]::new()
function Merge-HddDuplicate([int]$Ssd, [int]$Hdd) {
    $pp = @{ s = $Ssd; h = $Hdd }
    $r = (Q 'SELECT s.lastPlayed AS sl, h.lastPlayed AS hl FROM files s, files h WHERE s.idFile=@s AND h.idFile=@h' $pp)[0]
    if ([string]::CompareOrdinal("$($r.hl)", "$($r.sl)") -gt 0) {
        # Use the resume point of the most recently played copy.
        U 'DELETE FROM bookmark WHERE idFile=@s AND type=1' $pp | Out-Null
        U 'UPDATE bookmark SET idFile=@s WHERE idFile=@h AND type=1' $pp | Out-Null
    }
    U 'UPDATE files s JOIN files h ON h.idFile=@h
          SET s.playCount  = NULLIF(GREATEST(IFNULL(s.playCount,0), IFNULL(h.playCount,0)), 0),
              s.lastPlayed = IF(IFNULL(h.lastPlayed,'''') > IFNULL(s.lastPlayed,''''), h.lastPlayed, s.lastPlayed)
        WHERE s.idFile=@s' $pp | Out-Null
    Remove-FileEntry $Hdd
}

# Kodi triggers remove dependent metadata when a media entry is deleted.
function Remove-FileEntry([int]$IdFile) {
    $pp = @{ f = $IdFile }
    foreach ($e in (Q 'SELECT DISTINCT idShow FROM episode WHERE idFile=@f' $pp)) { [void]$script:TouchedShows.Add([int]$e.idShow) }
    U 'DELETE FROM movie WHERE idFile=@f' $pp | Out-Null
    U 'DELETE FROM episode WHERE idFile=@f' $pp | Out-Null
    U 'DELETE FROM musicvideo WHERE idFile=@f' $pp | Out-Null
    U 'DELETE FROM bookmark WHERE idFile=@f' $pp | Out-Null
    U 'DELETE FROM files WHERE idFile=@f' $pp | Out-Null
}

# Describe a file's library entries.
function Get-MediaLabel([int]$IdFile) {
    $r = Q "SELECT CONCAT('Series ''', IFNULL(t.c00,'?'), ''' S', LPAD(IFNULL(e.c12,0),2,'0'), 'E', LPAD(IFNULL(e.c13,0),2,'0'), ' ''', IFNULL(e.c00,''), '''') AS l
              FROM episode e LEFT JOIN tvshow t ON t.idShow = e.idShow WHERE e.idFile=@f
            UNION ALL SELECT CONCAT('Movie ''', IFNULL(c00,'?'), '''') FROM movie WHERE idFile=@f
            UNION ALL SELECT CONCAT('Music video ''', IFNULL(c00,'?'), '''') FROM musicvideo WHERE idFile=@f" @{ f = $IdFile }
    if ($r.Count) { ($r | ForEach-Object l) -join ', ' } else { 'not in the library' }
}

# Identify existing archive entries for a file move.
function Set-FileMoveTarget($Item, [int]$IdFile, [string]$NewDir, [string]$Name) {
    $targetId = Get-PathId $NewDir
    if (-not $targetId) { return }
    foreach ($d in (Q 'SELECT idFile FROM files WHERE idPath=@t AND strFilename=@n' @{ t = $targetId; n = $Name })) {
        if (-not (Test-FileReferenced $d.idFile)) { $Item.Orphans += [int]$d.idFile }
        elseif (Test-FileReferenced $IdFile) { $Item.HddDups += , @($IdFile, [int]$d.idFile); $Item.Info = ($Item.Info, "Archive duplicate (idFile $($d.idFile)) will be removed; watched state will be merged" | Where-Object { $_ }) -join '; ' }
        else { $Item.SsdOrphans = @($IdFile); $Item.Info = 'Archive entry is already in the library; redundant SSD entry will be removed' }
    }
}

# Create missing archive paths, including their parents.
function Initialize-ArchivePath([string]$p) {
    $id = Get-PathId $p
    if ($id) { return $id }
    if (-not $p.StartsWith($SmbHddRoot, [StringComparison]::OrdinalIgnoreCase) -or $p.Length -le $SmbHddRoot.Length) { return $null }

    $ssdEquivalent = $SmbSsdRoot + $p.Substring($SmbHddRoot.Length)
    $ssdId = Get-PathId $ssdEquivalent
    $isFolderRoot = $Folders | Where-Object { $p -ieq "$SmbHddRoot$_/" }

    if ($isFolderRoot -and $ssdId) {
        # Copy source scraper settings to the archive root.
        U 'INSERT INTO path (strPath, strContent, strScraper, strHash, scanRecursive, useFolderNames, strSettings, noUpdate, exclude, allAudio, dateAdded, idParentPath)
           SELECT @p, strContent, strScraper, '''', scanRecursive, useFolderNames, strSettings, noUpdate, exclude, allAudio, dateAdded, NULL FROM path WHERE idPath=@s' @{ p = $p; s = $ssdId } | Out-Null
    }
    else {
        $parentId = if ($isFolderRoot) { $null } else { Initialize-ArchivePath (Get-ParentSmb $p) }
        U 'INSERT INTO path (strPath, strHash, idParentPath) VALUES (@p, '''', @par)' @{ p = $p; par = $parentId } | Out-Null
    }
    $newId = [int](S 'SELECT LAST_INSERT_ID()')
    if ($ssdId) {
        # Preserve series links on the archive path.
        U 'INSERT IGNORE INTO tvshowlinkpath (idShow, idPath) SELECT idShow, @n FROM tvshowlinkpath WHERE idPath=@s' @{ n = $newId; s = $ssdId } | Out-Null
    }
    Write-Verbose "Created path: [$newId] $p"
    $newId
}

# Replace raw and URL-encoded path prefixes in text columns.
function Invoke-TextReplace([string]$old, [string]$new) {
    $eo = ConvertTo-KodiUrlEncoded $old; $en = ConvertTo-KodiUrlEncoded $new
    $pairs = @(
        , @($old, $new)
        , @($eo, $en)
        , @([regex]::Replace($eo, '%[0-9a-f]{2}', { $args[0].Value.ToUpperInvariant() }), $en)
    )
    $n = 0
    foreach ($pr in $pairs) {
        foreach ($c in $script:TextColumns) {
            # REPLACE is case-sensitive; WHERE is a prefilter.
            $n += U "UPDATE ``$($c.T)`` SET ``$($c.C)`` = REPLACE(``$($c.C)``, @o, @n) WHERE INSTR(``$($c.C)``, @o) > 0" @{ o = $pr[0]; n = $pr[1] }
        }
    }
    $n
}
#endregion

#region Configuration -------------------------------------------------------------------------------
foreach ($name in 'Server', 'User', 'SmbSsdRoot', 'SmbHddRoot', 'LocalSsdRoot', 'LocalHddRoot') {
    if ([string]::IsNullOrWhiteSpace((Get-Variable -Name $name -ValueOnly))) {
        Set-Variable -Name $name -Value (Read-Host "Enter $name")
    }
    if ([string]::IsNullOrWhiteSpace((Get-Variable -Name $name -ValueOnly))) { throw "$name is required." }
}
if (-not $Password) { $Password = Read-Host 'Enter MySQL password' -AsSecureString }
if (-not $Folders -or $Folders.Count -eq 0) {
    $Folders = @((Read-Host 'Enter media folders (comma-separated, same names on both shares)').Split(',') | ForEach-Object { $_.Trim() })
}
if ($Port -lt 1 -or $Port -gt 65535) { throw 'Port must be between 1 and 65535.' }
foreach ($f in $Folders) {
    if ([string]::IsNullOrWhiteSpace($f) -or $f -in '.', '..' -or $f -match '[\\/:*?"<>|\x00-\x1f]' -or $f -match '[. ]$') {
        throw "Invalid media folder name: '$f'. Use a single folder name, not a path."
    }
    if (@($Folders | Select-Object -Unique).Count -ne $Folders.Count) { throw 'Media folder names must be unique.' }
}
foreach ($root in $SmbSsdRoot, $SmbHddRoot) {
    $uri = $null
    if (-not [uri]::TryCreate($root, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'smb' -or
        -not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -eq '/') {
        throw "Invalid SMB share root: '$root'. Use smb://host/share/ without credentials."
    }
}
$SmbSsdRoot   = Add-Slash $SmbSsdRoot '/'
$SmbHddRoot   = Add-Slash $SmbHddRoot '/'
$LocalSsdRoot = Add-Slash $LocalSsdRoot '\'
$LocalHddRoot = Add-Slash $LocalHddRoot '\'
if ($SmbSsdRoot.StartsWith($SmbHddRoot, [StringComparison]::OrdinalIgnoreCase) -or
    $SmbHddRoot.StartsWith($SmbSsdRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'SSD and archive SMB roots must be different and must not overlap.'
}
if (-not [IO.Path]::IsPathFullyQualified($LocalSsdRoot) -or -not [IO.Path]::IsPathFullyQualified($LocalHddRoot)) {
    throw 'Local roots must be absolute drive or UNC paths.'
}
$localSsdFull = Add-Slash ([IO.Path]::GetFullPath($LocalSsdRoot)) '\'
$localHddFull = Add-Slash ([IO.Path]::GetFullPath($LocalHddRoot)) '\'
if ($localSsdFull.StartsWith($localHddFull, [StringComparison]::OrdinalIgnoreCase) -or
    $localHddFull.StartsWith($localSsdFull, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'SSD and archive local roots must be different and must not overlap.'
}
if ($Database -and $Database -notmatch '^[A-Za-z0-9_$]+$') { throw 'Database name contains unsupported characters.' }
if ($KeepBackups -lt 0) { throw 'KeepBackups cannot be negative.' }

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss_fff'
Start-Transcript -Path (Join-Path $LogDir "kodisync_$stamp.log") | Out-Null

try {
    if (-not (Get-Module -ListAvailable SimplySql)) {
        throw "PowerShell module 'SimplySql' is missing. Run Setup-KodiSync.ps1 first."
    }
    Import-Module SimplySql

    # Never infer missing files when a configured share is inaccessible.
    foreach ($f in $Folders) {
        if (-not (Test-Path -LiteralPath "$LocalSsdRoot$f" -PathType Container)) { throw "SSD folder '$LocalSsdRoot$f' is inaccessible." }
        if (-not (Test-Path -LiteralPath "$LocalHddRoot$f" -PathType Container)) { throw "Archive folder '$LocalHddRoot$f' is inaccessible." }
    }

    $csb = [System.Data.Common.DbConnectionStringBuilder]::new()
    $csb['Server'] = $Server; $csb['Port'] = $Port; $csb['User ID'] = $User
    $csb['Password'] = [pscredential]::new($User, $Password).GetNetworkCredential().Password
    $csb['AllowPublicKeyRetrieval'] = ($SslMode -eq 'Preferred'); $csb['SslMode'] = $SslMode; $csb['Default Command Timeout'] = 600
    Open-MySqlConnection -ConnectionName $cn -ConnectionString $csb.ConnectionString
    if (-not $Database) {
        $dbs = Q "SELECT DISTINCT TABLE_SCHEMA AS db FROM information_schema.TABLES WHERE TABLE_NAME = 'movielinktvshow' AND TABLE_SCHEMA NOT LIKE '%\_bak\_%'"
        if (-not $dbs) { throw 'No Kodi video database found. Specify -Database.' }
        $Database = ($dbs | Sort-Object { [int]('0' + ($_.db -replace '^\D*(\d*)$', '$1')) } | Select-Object -Last 1).db
    }
    Close-SqlConnection -ConnectionName $cn
    if ($Database -notmatch '^[A-Za-z0-9_$]+$') { throw 'Detected database name contains unsupported characters.' }
    $csb['Database'] = $Database
    Open-MySqlConnection -ConnectionName $cn -ConnectionString $csb.ConnectionString
    $csb.Remove('Password') | Out-Null
    Write-Host "Database: $Database @ ${Server}:$Port" -ForegroundColor Cyan
    Write-Host 'Stop Kodi and do not change either share until this script exits.' -ForegroundColor Yellow
    if ($SslMode -eq 'Preferred') { Write-Host 'WARNING: TLS is optional and server identity is not verified. Use a trusted network.' -ForegroundColor Yellow }
    elseif ($SslMode -eq 'Required') { Write-Host 'TLS is required but server identity is not verified; use VerifyFull if supported.' -ForegroundColor Yellow }
    Write-Host 'Maintain a separate full MySQL backup.' -ForegroundColor Yellow
    if ($NoBackup) { Write-Host 'WARNING: table-data backup is disabled for this run.' -ForegroundColor Yellow }
    $backupCreated = $false
    $scanNumber = 0
    while ($true) {
    $scanNumber++
    foreach ($f in $Folders) {
        if (-not (Test-Path -LiteralPath "$LocalSsdRoot$f" -PathType Container) -or
            -not (Test-Path -LiteralPath "$LocalHddRoot$f" -PathType Container)) {
            throw "A configured SSD or archive folder is inaccessible: '$f'. No further changes will be made."
        }
    }

    #-- SSD inventory --------------------------------------------------------------------------------
    Write-Host 'Reading SSD inventory...'
    $dirSet  = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $fileSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $opt = [IO.EnumerationOptions]@{ RecurseSubdirectories = $true; IgnoreInaccessible = $false; AttributesToSkip = [IO.FileAttributes]::None }
    $inventoryCount = 0
    foreach ($f in $Folders) {
        [void]$dirSet.Add($f)
        foreach ($e in ([IO.DirectoryInfo](Join-Path $LocalSsdRoot $f)).EnumerateFileSystemInfos('*', $opt)) {
            $rel = $e.FullName.Substring($LocalSsdRoot.Length).TrimEnd('\')
            if ($e.Attributes -band [IO.FileAttributes]::Directory) { [void]$dirSet.Add($rel) } else { [void]$fileSet.Add($rel) }
            if ((++$inventoryCount % 100) -eq 0) { Write-Progress -Id 1 -Activity 'Reading SSD inventory' -Status "$inventoryCount entries scanned" }
        }
    }
    Write-Progress -Id 1 -Activity 'Reading SSD inventory' -Completed
    Write-Host ("  {0} folders, {1} files" -f $dirSet.Count, $fileSet.Count)

    #-- Planning ---------------------------------------------------------------------------------------
    $plan = [Collections.Generic.List[object]]::new()
    $rootParts = @(); $rootPar = @{}
    for ($i = 0; $i -lt $Folders.Count; $i++) {
        $rootParts += "LEFT(p.strPath, CHAR_LENGTH(@r$i)) = @r$i"
        $rootPar["r$i"] = "$SmbSsdRoot$($Folders[$i])/"
    }
    $rootCond = $rootParts -join ' OR '

    # Phase A: paths missing from SSD.
    Write-Progress -Id 2 -Activity 'Checking database entries' -Status 'Loading database entries'
    $ssdPaths = Q "SELECT p.idPath, p.strPath FROM path p WHERE $rootCond" $rootPar
    $ssdFiles = Q "SELECT f.idFile, f.idPath, f.strFilename, p.strPath FROM files f JOIN path p ON p.idPath = f.idPath WHERE $rootCond" $rootPar
    $missingDirs = $ssdPaths | Where-Object {
        $rel = ConvertTo-Rel $_.strPath $SmbSsdRoot
        ($rel -notin $Folders) -and -not $dirSet.Contains($rel)
    } | Sort-Object { $_.strPath.Length }, strPath

    $totalEntries = $ssdPaths.Count + $ssdFiles.Count
    $checked = $ssdPaths.Count - @($missingDirs).Count
    Write-Progress -Id 2 -Activity 'Checking database entries' -Status "$checked of $totalEntries entries" -PercentComplete $(if ($totalEntries) { [int][Math]::Floor(100 * $checked / $totalEntries) } else { 100 })
    foreach ($p in $missingDirs) {
        $checked++
        Write-Progress -Id 2 -Activity 'Checking database entries' -Status "$checked of $totalEntries entries" -PercentComplete ([int][Math]::Floor(100 * $checked / $totalEntries))
        $rel = ConvertTo-Rel $p.strPath $SmbSsdRoot
        $new = $SmbHddRoot + $p.strPath.Substring($SmbSsdRoot.Length)
        $item = [pscustomobject]@{ Typ = 'Ordner'; IdPath = [int]$p.idPath; IdFile = $null; Alt = $p.strPath; Neu = $new; Status = 'Umziehen'; Info = ''; Orphans = @(); HddDups = @(); SsdOrphans = @() }
        if (-not (Test-Archive $rel Container)) {
            $item.Status = 'NichtImArchiv'; $item.Info = 'Folder is also missing from the archive'
        }
        else {
            $files = Q 'SELECT idFile, strFilename FROM files WHERE idPath=@p' @{ p = $item.IdPath }
            $missingInArchive = @($files | Where-Object { $_.strFilename -notlike 'stack://*' -and -not (Test-Archive (Join-Path $rel $_.strFilename) Leaf) })
            if ($missingInArchive) {
                $item.Status = 'Unvollstaendig'; $item.Info = "$($missingInArchive.Count) file(s) missing from archive, e.g. $($missingInArchive[0].strFilename)"
            }
            else {
                $targetId = Get-PathId $new
                if ($targetId) {
                    $item.Info = "Archive path already exists (id $targetId); entries will be merged"
                    foreach ($fl in $files) {
                        $dup = Q 'SELECT idFile FROM files WHERE idPath=@t AND strFilename=@n' @{ t = $targetId; n = $fl.strFilename }
                        foreach ($d in $dup) {
                            if (-not (Test-FileReferenced $d.idFile)) { $item.Orphans += [int]$d.idFile }
                            elseif (Test-FileReferenced $fl.idFile) { $item.HddDups += , @([int]$fl.idFile, [int]$d.idFile) }
                            elseif ([int]$fl.idFile -notin $item.SsdOrphans) { $item.SsdOrphans += [int]$fl.idFile }
                        }
                    }
                    if ($item.HddDups) { $item.Info += "; $($item.HddDups.Count) archive duplicate(s) will be removed; watched state will be merged" }
                }
            }
        }
        $plan.Add($item)
    }

    # Block parent paths when prefix replacement would also move an unresolved child.
    foreach ($bad in @($plan | Where-Object Status -ne 'Umziehen')) {
        foreach ($anc in @($plan | Where-Object { $_.Status -eq 'Umziehen' -and $bad.Alt.StartsWith($_.Alt, [StringComparison]::OrdinalIgnoreCase) })) {
            $anc.Status = 'Blockiert'; $anc.Info = "Subfolder cannot be moved: $($bad.Alt)"
        }
    }

    # Phase B: individual files missing from existing SSD folders.
    $missingDirIds = [Collections.Generic.HashSet[int]]::new()
    foreach ($m in $missingDirs) { [void]$missingDirIds.Add([int]$m.idPath) }
    foreach ($fl in $ssdFiles) {
        $checked++
        if ($checked % 10 -eq 0 -or $checked -eq $totalEntries) {
            Write-Progress -Id 2 -Activity 'Checking database entries' -Status "$checked of $totalEntries entries" -PercentComplete ([int][Math]::Floor(100 * $checked / $totalEntries))
        }
        if ($missingDirIds.Contains([int]$fl.idPath)) { continue }
        $relDir = ConvertTo-Rel $fl.strPath $SmbSsdRoot
        $name = [string]$fl.strFilename
        if ($name -like 'stack://*') {
            $parts = $name.Substring(8) -split ' , '
            if ($parts | Where-Object { $_.StartsWith($SmbSsdRoot) -and -not $fileSet.Contains((ConvertTo-Rel $_ $SmbSsdRoot)) }) {
                $plan.Add([pscustomobject]@{ Typ = 'Datei'; IdPath = [int]$fl.idPath; IdFile = [int]$fl.idFile; Alt = $name; Neu = ''; Status = 'Manuell'; Info = 'Multipart stack file; check manually'; Orphans = @(); HddDups = @(); SsdOrphans = @() })
            }
            continue
        }
        if ($name.Contains('/') -or $fileSet.Contains("$relDir\$name")) { continue }

        $newDir = $SmbHddRoot + $fl.strPath.Substring($SmbSsdRoot.Length)
        $item = [pscustomobject]@{ Typ = 'Datei'; IdPath = [int]$fl.idPath; IdFile = [int]$fl.idFile; Alt = "$($fl.strPath)$name"; Neu = "$newDir$name"; Status = 'Umziehen'; Info = ''; Orphans = @(); HddDups = @(); SsdOrphans = @(); AltDir = $fl.strPath; NeuDir = $newDir }
        if (-not (Test-Archive "$relDir\$name" Leaf)) {
            $item.Status = 'NichtImArchiv'; $item.Info = 'File is also missing from its expected archive path'
        }
        else {
            Set-FileMoveTarget $item ([int]$fl.idFile) $newDir $name
        }
        $plan.Add($item)
    }

    Write-Progress -Id 2 -Activity 'Checking database entries' -Completed
    # Phase C: both library entries exist; preserve the SSD entry.
    Write-Progress -Id 3 -Activity 'Checking duplicates' -Status 'Querying database'
    $hddParts = @(); $hddPar = @{ ssd = $SmbSsdRoot; hdd = $SmbHddRoot }
    for ($i = 0; $i -lt $Folders.Count; $i++) {
        $hddParts += "LEFT(hp.strPath, CHAR_LENGTH(@h$i)) = @h$i"
        $hddPar["h$i"] = "$SmbHddRoot$($Folders[$i])/"
    }
    $hddCond = $hddParts -join ' OR '
    $refH = '(EXISTS(SELECT 1 FROM movie WHERE idFile=h.idFile) OR EXISTS(SELECT 1 FROM episode WHERE idFile=h.idFile) OR EXISTS(SELECT 1 FROM musicvideo WHERE idFile=h.idFile))'
    $refS = $refH.Replace('h.idFile', 's.idFile')
    $both = Q "SELECT h.idFile AS hf, s.idFile AS sf, h.strFilename AS n, hp.strPath AS hpath, sp.strPath AS spath
               FROM files h
               JOIN path hp ON hp.idPath = h.idPath
               JOIN path sp ON sp.strPath = CONCAT(@ssd, SUBSTRING(hp.strPath, CHAR_LENGTH(@hdd) + 1))
               JOIN files s ON s.idPath = sp.idPath AND s.strFilename = h.strFilename
               WHERE ($hddCond) AND h.strFilename NOT LIKE 'stack://%' AND $refH AND $refS" $hddPar
    foreach ($b in $both) {
        if (-not $fileSet.Contains((ConvertTo-Rel "$($b.spath)$($b.n)" $SmbSsdRoot))) { continue }
        $plan.Add([pscustomobject]@{ Typ = 'Datei'; IdPath = $null; IdFile = [int]$b.sf; Alt = "$($b.spath)$($b.n)"; Neu = "$($b.hpath)$($b.n)"; Status = 'Doppelt'
                Info = "Archive entry (idFile $($b.hf)) will be removed; watched state will be merged"; Orphans = @(); HddDups = @(, @([int]$b.sf, [int]$b.hf)); SsdOrphans = @() })
    }
    Write-Progress -Id 3 -Activity 'Checking duplicates' -Completed

    # Phase D: search the archive for files missing at their expected paths.
    $lost = @($plan | Where-Object Status -eq 'NichtImArchiv')
    if ($lost) {
        Write-Host 'Searching archive for renamed or moved files...'
        Write-Progress -Id 4 -Activity 'Indexing archive' -Status 'Scanning archive files'
        $arcIdx = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::OrdinalIgnoreCase)
        $arcCount = 0
        foreach ($f in $Folders) {
            foreach ($e in ([IO.DirectoryInfo](Join-Path $LocalHddRoot $f)).EnumerateFiles('*', $opt)) {
                if (-not $arcIdx.ContainsKey($e.Name)) { $arcIdx[$e.Name] = [Collections.Generic.List[string]]::new() }
                $arcIdx[$e.Name].Add($e.FullName.Substring($LocalHddRoot.Length)); $arcCount++
                if ($arcCount % 100 -eq 0) { Write-Progress -Id 4 -Activity 'Indexing archive' -Status "$arcCount files scanned" }
            }
        }
        Write-Progress -Id 4 -Activity 'Indexing archive' -Completed
        Write-Host ("  {0} files in archive" -f $arcCount)

        $cand = [Collections.Generic.List[object]]::new()
        foreach ($it in $lost) {
            if ($it.Typ -eq 'Ordner') {
                $files = Q 'SELECT idFile, strFilename FROM files WHERE idPath=@p' @{ p = $it.IdPath }
                foreach ($fl in $files) { $cand.Add([pscustomobject]@{ IdFile = [int]$fl.idFile; IdPath = $it.IdPath; Dir = $it.Alt; Name = [string]$fl.strFilename }) }
                $shows = @((Q 'SELECT t.c00 AS n FROM tvshowlinkpath l JOIN tvshow t ON t.idShow = l.idShow WHERE l.idPath=@p' @{ p = $it.IdPath }) | ForEach-Object n)
                $parts = @(if ($files.Count) { "$($files.Count) file(s), see individual entries" } else { 'no files' })
                if ($shows) { $parts += "Series folder for '$($shows -join "', '")'" }
                $it.Status = 'NurDatenbank'
                $it.Info = "Folder entry ($($parts -join ', ')) can be removed when empty"
            }
            else {
                $cand.Add([pscustomobject]@{ IdFile = $it.IdFile; IdPath = $it.IdPath; Dir = $it.AltDir; Name = $it.Alt.Substring($it.AltDir.Length) })
                [void]$plan.Remove($it)
            }
        }

        $candidateCount = 0
        foreach ($c in $cand) {
            $candidateCount++
            Write-Progress -Id 5 -Activity 'Resolving missing files' -Status "$candidateCount of $($cand.Count) files" -PercentComplete ([int][Math]::Floor(100 * $candidateCount / $cand.Count))
            $item = [pscustomobject]@{ Typ = 'Datei'; IdPath = $c.IdPath; IdFile = $c.IdFile; Alt = "$($c.Dir)$($c.Name)"; Neu = ''; Status = 'NurDatenbank'; Info = ''
                Orphans = @(); HddDups = @(); SsdOrphans = @(); AltDir = $c.Dir; NeuDir = '' }
            $label = Get-MediaLabel $c.IdFile
            $hits = @(if ($c.Name -notlike 'stack://*' -and $arcIdx.ContainsKey($c.Name)) { $arcIdx[$c.Name] })
            if ($hits.Count -gt 1) {
                # Prefer matches within the same series or movie folder.
                $seg = (ConvertTo-Rel $c.Dir $SmbSsdRoot).Split('\')
                $pre = ($seg[0..([Math]::Min(1, $seg.Count - 1))] -join '\') + '\'
                $narrow = @($hits | Where-Object { $_.StartsWith($pre, [StringComparison]::OrdinalIgnoreCase) })
                if ($narrow.Count) { $hits = $narrow }
            }
            if ($c.Name -like 'stack://*') {
                $item.Status = 'Manuell'; $item.Info = "$label - multipart file (stack://)"
            }
            elseif ($hits.Count -eq 1) {
                $relDir = Split-Path $hits[0] -Parent
                $item.NeuDir = $SmbHddRoot + $relDir.Replace('\', '/') + '/'
                $item.Neu = $item.NeuDir + $c.Name
                $item.Status = 'Umziehen'
                $item.Info = "$label - found in another archive folder: $relDir"
                Set-FileMoveTarget $item $c.IdFile $item.NeuDir $c.Name
            }
            elseif ($hits.Count -gt 1) {
                $item.Status = 'Manuell'; $item.Info = "$label - multiple archive matches: $($hits -join ' | ')"
            }
            else {
                $item.Info = "$label - file not found on SSD or in archive"
            }
            Write-Progress -Id 5 -Activity 'Resolving missing files' -Completed
            $plan.Add($item)
        }
    }

    #-- Report and menu --------------------------------------------------------------------------------
    Write-Host ''
    if ($plan.Count -eq 0) {
        Write-Host 'No orphaned SSD entries found.' -ForegroundColor Green
        return
    }
    $statusInfo = [ordered]@{
        Umziehen       = @('Green', 'Move', 'Missing on SSD, found in archive; update the library path.')
        Doppelt        = @('Cyan', 'Duplicate', 'Keep the SSD entry, remove the archive entry and merge watched state.')
        NurDatenbank   = @('Magenta', 'Database only', 'Not found on SSD or in archive; deletion requires confirmation.')
        Blockiert      = @('Yellow', 'Blocked', 'A child folder prevents this move; check again after other changes.')
        Unvollstaendig = @('Yellow', 'Incomplete', 'Archive folder is missing files; check the copy.')
        NichtImArchiv  = @('Red', 'Missing from archive', 'Not found on SSD or in archive.')
        Manuell        = @('DarkYellow', 'Manual', 'Multipart file or multiple archive matches; check manually.')
    }
    foreach ($st in $statusInfo.Keys) {
        $grp = @($plan | Where-Object Status -eq $st | Sort-Object Alt)
        if (-not $grp) { continue }
        Write-Host ("`n=== {0} ({1}) ===" -f $statusInfo[$st][1], $grp.Count) -ForegroundColor $statusInfo[$st][0]
        Write-Host "    $($statusInfo[$st][2])" -ForegroundColor DarkGray
        foreach ($i in $grp) {
            $typeName = if ($i.Typ -eq 'Ordner') { 'Folder' } else { 'File' }
            Write-Host ("  [{0,-6}] {1}" -f $typeName, $i.Alt.Replace($SmbSsdRoot, ''))
            if ($i.Info) { Write-Host "           $($i.Info.Replace($SmbSsdRoot, ''))" -ForegroundColor DarkGray }
        }
    }
    $csvPath = Join-Path $LogDir "kodisync_${stamp}_scan$scanNumber.csv"
    $plan | Select-Object @{n='Status';e={$statusInfo[$_.Status][1]}}, @{n='Type';e={if ($_.Typ -eq 'Ordner') {'Folder'} else {'File'}}}, IdPath, IdFile, @{n='OldPath';e={$_.Alt}}, @{n='NewPath';e={$_.Neu}}, Info |
        Export-Csv $csvPath -NoTypeInformation -Delimiter ';' -Encoding utf8
    Write-Host "`nSummary:"
    foreach ($st in $statusInfo.Keys) {
        $c = @($plan | Where-Object Status -eq $st).Count
        if ($c) { Write-Host ("  {0,-20} {1,5}" -f $statusInfo[$st][1], $c) -ForegroundColor $statusInfo[$st][0] }
    }
    Write-Host "  Details (CSV): $csvPath" -ForegroundColor DarkGray

    $actionable = @($plan | Where-Object Status -in 'Umziehen', 'Doppelt', 'NurDatenbank')
    if ($actionable.Count -eq 0) {
        Write-Host "`nNo automatic actions available. Review any blocked or manual entries above." -ForegroundColor Yellow
        return
    }
    while ($true) {
        Write-Host "`nChoose an action:"
        Write-Host '  1. Process all actionable entries'
        Write-Host '  2. Move entries only'
        Write-Host '  3. Remove duplicates only'
        Write-Host '  4. Delete database-only entries only'
        Write-Host '  0. Exit without further changes'
        $choice = Read-Host 'Selection'
        if ([string]::IsNullOrWhiteSpace($choice) -or $choice -eq '0') { return }
        $statuses = switch ($choice) {
            '1' { @('Umziehen', 'Doppelt', 'NurDatenbank') }
            '2' { @('Umziehen') }
            '3' { @('Doppelt') }
            '4' { @('NurDatenbank') }
            default { @() }
        }
        if (-not $statuses) { Write-Host 'Invalid selection.' -ForegroundColor Yellow; continue }
        $todo = @($actionable | Where-Object { $_.Status -in $statuses })
        if ($todo.Count -eq 0) { Write-Host 'No entries for this selection.' -ForegroundColor Yellow; continue }
        $nurDb = @($todo | Where-Object Status -eq 'NurDatenbank')
        if ($nurDb) {
            $nDat = @($nurDb | Where-Object Typ -eq 'Datei').Count
            $answer = Read-Host "Delete $nDat file and $($nurDb.Count - $nDat) folder database-only entries? Type DELETE to confirm"
            if ($answer -cne 'DELETE') {
                Write-Host 'Deletion not confirmed; returning to the menu without changes.' -ForegroundColor Yellow
                continue
            }
        }
        break
    }

    #-- Find text columns containing SSD paths ---------------------------------------------------------
    Write-Host 'Preparing database changes...'
    $needleRaw = $SmbSsdRoot
    $needleEnc = ConvertTo-KodiUrlEncoded $SmbSsdRoot
    $cols = Q "SELECT c.TABLE_NAME AS T, c.COLUMN_NAME AS C FROM information_schema.COLUMNS c
               JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
               WHERE c.TABLE_SCHEMA = @db AND t.TABLE_TYPE = 'BASE TABLE'
                 AND c.DATA_TYPE IN ('char','varchar','tinytext','text','mediumtext','longtext')
               ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION" @{ db = $Database }
    $script:TextColumns = [Collections.Generic.List[object]]::new()
    foreach ($g in ($cols | Group-Object T)) {
        $sel = ($g.Group | ForEach-Object { "MAX(INSTR(``$($_.C)``, @r) > 0 OR INSTR(``$($_.C)``, @e) > 0) AS ``$($_.C)``" }) -join ', '
        $row = (Q "SELECT $sel FROM ``$($g.Name)``" @{ r = $needleRaw; e = $needleEnc })[0]
        foreach ($c in $g.Group) {
            if ($g.Name -eq 'path' -and $c.C -eq 'strPath') { continue }
            $prop = if ($row) { $row.PSObject.Properties[$c.C] } else { $null }
            $v = if ($prop) { $prop.Value } else { $null }
            if ($v -isnot [DBNull] -and $null -ne $v -and [int64]$v -gt 0) { $script:TextColumns.Add([pscustomobject]@{ T = $g.Name; C = $c.C }) }
        }
    }
    Write-Host "Text columns containing SSD paths: $(($script:TextColumns | ForEach-Object { "$($_.T).$($_.C)" }) -join ', ')"

    #-- Backup -----------------------------------------------------------------------------------------
    if (-not $NoBackup -and -not $backupCreated) {
        $bak = "${Database}_bak_$stamp"
        if ($bak.Length -gt 64) { throw 'Backup database name exceeds the MySQL 64-character identifier limit.' }
        # This copies table data only, not database objects such as triggers or views.
        $tables = @((Q "SELECT TABLE_NAME AS t FROM information_schema.TABLES WHERE TABLE_SCHEMA=@db AND TABLE_TYPE='BASE TABLE'" @{ db = $Database }) | ForEach-Object t)
        Write-Host "Copying table data to backup database '$bak' ($($tables.Count) tables)..."
        U "CREATE DATABASE ``$bak``" | Out-Null
        foreach ($t in $tables) {
            U "CREATE TABLE ``$bak``.``$t`` LIKE ``$Database``.``$t``" | Out-Null
            U "INSERT INTO ``$bak``.``$t`` SELECT * FROM ``$Database``.``$t``" | Out-Null
        }
        if ($KeepBackups -gt 0) {
            $old = Q 'SELECT SCHEMA_NAME AS s FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE @l ORDER BY SCHEMA_NAME DESC' @{ l = "$($Database.Replace('_','\_'))\_bak\_%" }
            $old | Select-Object -Skip $KeepBackups | ForEach-Object { Write-Host "  Removing old backup: $($_.s)"; U "DROP DATABASE ``$($_.s)``" | Out-Null }
        }
        $backupCreated = $true
    }

    #-- Changes ---------------------------------------------------------------------------------------
    $script:TouchedShows.Clear()
    Start-SqlTransaction -ConnectionName $cn
    try {
        $textChanges = 0; $dupsRemoved = 0
        foreach ($it in ($todo | Where-Object Status -eq 'Doppelt')) {
            foreach ($d in $it.HddDups) { Merge-HddDuplicate $d[0] $d[1]; $dupsRemoved++ }
            Write-Host "  [Duplicate] $($it.Alt.Replace($SmbSsdRoot, '')) -> archive entry removed" -ForegroundColor Cyan
        }
        foreach ($it in ($todo | Where-Object { $_.Status -eq 'Umziehen' -and $_.Typ -eq 'Ordner' })) {
            $targetId = Get-PathId $it.Neu
            if (-not $targetId) {
                U 'UPDATE path SET strPath=@n WHERE idPath=@p' @{ n = $it.Neu; p = $it.IdPath } | Out-Null
                $id = $it.IdPath
            }
            else {
                foreach ($o in $it.Orphans) { U 'DELETE FROM files WHERE idFile=@f' @{ f = $o } | Out-Null }
                foreach ($o in $it.SsdOrphans) { U 'DELETE FROM files WHERE idFile=@f' @{ f = $o } | Out-Null }
                foreach ($d in $it.HddDups) { Merge-HddDuplicate $d[0] $d[1]; $dupsRemoved++ }
                $pp = @{ t = $targetId; p = $it.IdPath; ts = "$targetId"; ps = "$($it.IdPath)" }
                U 'UPDATE files SET idPath=@t WHERE idPath=@p' $pp | Out-Null
                U 'UPDATE IGNORE tvshowlinkpath SET idPath=@t WHERE idPath=@p' $pp | Out-Null
                U 'DELETE FROM tvshowlinkpath WHERE idPath=@p' $pp | Out-Null
                U 'UPDATE path SET idParentPath=@t WHERE idParentPath=@p' $pp | Out-Null
                U 'UPDATE movie SET c23=@ts WHERE c23=@ps' $pp | Out-Null
                U 'UPDATE episode SET c19=@ts WHERE c19=@ps' $pp | Out-Null
                U 'UPDATE musicvideo SET c14=@ts WHERE c14=@ps' $pp | Out-Null
                U 'DELETE FROM path WHERE idPath=@p' $pp | Out-Null
                $id = $targetId
            }
            $parentId = Initialize-ArchivePath (Get-ParentSmb $it.Neu)
            U 'UPDATE path SET idParentPath=@par WHERE idPath=@id' @{ par = $parentId; id = $id } | Out-Null
            $textChanges += Invoke-TextReplace $it.Alt $it.Neu
            Write-Host "  [Folder] $($it.Alt.Replace($SmbSsdRoot, '')) -> archive" -ForegroundColor Green
        }

        foreach ($it in ($todo | Where-Object { $_.Status -eq 'Umziehen' -and $_.Typ -eq 'Datei' })) {
            foreach ($o in $it.Orphans) { U 'DELETE FROM files WHERE idFile=@f' @{ f = $o } | Out-Null }
            if ($it.SsdOrphans) {
                U 'DELETE FROM files WHERE idFile=@f' @{ f = $it.IdFile } | Out-Null
                Write-Host "  [File] $($it.Alt.Replace($SmbSsdRoot, '')) -> redundant SSD entry removed" -ForegroundColor Green
                continue
            }
            foreach ($d in $it.HddDups) { Merge-HddDuplicate $d[0] $d[1]; $dupsRemoved++ }
            $targetId = Initialize-ArchivePath $it.NeuDir
            U 'UPDATE files SET idPath=@t WHERE idFile=@f' @{ t = $targetId; f = $it.IdFile } | Out-Null
            U 'UPDATE movie SET c22=@nd WHERE idFile=@f AND c22=@od' @{ nd = $it.NeuDir; od = $it.AltDir; f = $it.IdFile } | Out-Null
            $textChanges += Invoke-TextReplace $it.Alt $it.Neu
            Write-Host "  [File] $($it.Alt.Replace($SmbSsdRoot, '')) -> archive" -ForegroundColor Green
        }

        # Remove database-only entries.
        $dbOnlyRemoved = 0
        foreach ($it in ($todo | Where-Object { $_.Status -eq 'NurDatenbank' -and $_.Typ -eq 'Datei' })) {
            Remove-FileEntry $it.IdFile; $dbOnlyRemoved++
            Write-Host "  [File] $($it.Alt.Replace($SmbSsdRoot, '')) -> deleted from database" -ForegroundColor Magenta
        }
        foreach ($it in ($todo | Where-Object { $_.Status -eq 'NurDatenbank' -and $_.Typ -eq 'Ordner' } | Sort-Object { $_.Alt.Length } -Descending)) {
            $pp = @{ p = $it.IdPath; l = "$($it.Alt)_%" }
            $rest = [int](S 'SELECT (SELECT COUNT(*) FROM files WHERE idPath=@p) + (SELECT COUNT(*) FROM path WHERE idParentPath=@p OR strPath LIKE @l)' $pp)
            if ($rest -gt 0) {
                Write-Host "  [Folder] $($it.Alt.Replace($SmbSsdRoot, '')) -> not deleted (contains files or subfolders)" -ForegroundColor Yellow
                continue
            }
            $linked = @((Q 'SELECT idShow FROM tvshowlinkpath WHERE idPath=@p' $pp) | ForEach-Object { [int]$_.idShow })
            U 'DELETE FROM tvshowlinkpath WHERE idPath=@p' $pp | Out-Null
            foreach ($sh in $linked) {
                if ([int](S 'SELECT COUNT(*) FROM tvshowlinkpath WHERE idShow=@s' @{ s = $sh }) -gt 0) { continue }
                # Relink the series to an episode folder, or remove it if empty.
                $epPath = [string](S 'SELECT MIN(c18) FROM episode WHERE idShow=@s AND c18 NOT LIKE ''stack://%''' @{ s = $sh })
                $showDir = $null
                foreach ($root in $SmbHddRoot, $SmbSsdRoot) {
                    if ($epPath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                        $seg = $epPath.Substring($root.Length).Split('/')
                        if ($seg.Count -ge 3) { $showDir = "$root$($seg[0])/$($seg[1])/" }
                    }
                }
                if ($showDir) {
                    $sid = if ($showDir.StartsWith($SmbHddRoot)) { Initialize-ArchivePath $showDir } else { Get-PathId $showDir }
                    if ($sid) { U 'INSERT IGNORE INTO tvshowlinkpath (idShow, idPath) VALUES (@s, @p)' @{ s = $sh; p = $sid } | Out-Null; continue }
                }
                [void]$script:TouchedShows.Add($sh)
            }
            U 'DELETE FROM path WHERE idPath=@p' $pp | Out-Null; $dbOnlyRemoved++
            Write-Host "  [Folder] $($it.Alt.Replace($SmbSsdRoot, '')) -> deleted from database" -ForegroundColor Magenta
        }

        # Correct parent path IDs in media records.
        $pathById = @{}; $pathByStr = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($r in (Q 'SELECT idPath, strPath FROM path')) {
            $pathById[[int]$r.idPath] = [string]$r.strPath
            if (-not $pathByStr.ContainsKey([string]$r.strPath)) { $pathByStr[[string]$r.strPath] = [int]$r.idPath }
        }
        $fixed = 0
        foreach ($m in @(@{ T = 'movie'; Id = 'idMovie'; B = 'c22'; P = 'c23' }, @{ T = 'episode'; Id = 'idEpisode'; B = 'c18'; P = 'c19' }, @{ T = 'musicvideo'; Id = 'idMVideo'; B = 'c13'; P = 'c14' })) {
            $rows = Q "SELECT $($m.Id) AS id, $($m.B) AS b, $($m.P) AS p FROM $($m.T) WHERE LEFT($($m.B), CHAR_LENGTH(@h)) = @h" @{ h = $SmbHddRoot }
            foreach ($r in $rows) {
                $cur = 0; [void][int]::TryParse([string]$r.p, [ref]$cur)
                if ($pathById.ContainsKey($cur) -and -not $pathById[$cur].StartsWith($SmbSsdRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $parentStr = Get-ParentSmb ([string]$r.b)
                $parId = if ($pathByStr.ContainsKey($parentStr)) { $pathByStr[$parentStr] } else { Initialize-ArchivePath $parentStr }
                if ($parId -and $parId -ne $cur) {
                    U "UPDATE $($m.T) SET $($m.P)=@p WHERE $($m.Id)=@id" @{ p = "$parId"; id = [int]$r.id } | Out-Null
                    $pathById[[int]$parId] = $parentStr; $pathByStr[$parentStr] = [int]$parId
                    $fixed++
                }
            }
        }

        # Remove series left empty by the changes.
        $showsRemoved = 0
        foreach ($sh in $script:TouchedShows) {
            if ([int](S 'SELECT COUNT(*) FROM episode WHERE idShow=@s' @{ s = $sh }) -eq 0) {
                U 'DELETE FROM tvshow WHERE idShow=@s' @{ s = $sh } | Out-Null; $showsRemoved++
            }
        }

        Complete-SqlTransaction -ConnectionName $cn
        Write-Host ("`nFinished: {0} entries selected, {1} archive duplicates removed, {2} database-only entries deleted ({3} empty series removed), {4} text fields updated, {5} parent IDs corrected." -f $todo.Count, $dupsRemoved, $dbOnlyRemoved, $showsRemoved, $textChanges, $fixed) -ForegroundColor Green
        if (-not $NoBackup) { Write-Host "Table-data backup: database '$bak'" }
        Write-Host 'Rechecking the library. Restart Kodi after the script exits.'
    }
    catch {
        Undo-SqlTransaction -ConnectionName $cn
        Write-Host 'ERROR: transaction rolled back.' -ForegroundColor Red
        throw
    }
    }
}
finally {
    Write-Progress -Id 1 -Activity 'Reading SSD inventory' -Completed
    Write-Progress -Id 2 -Activity 'Checking database entries' -Completed
    Write-Progress -Id 3 -Activity 'Checking duplicates' -Completed
    Write-Progress -Id 4 -Activity 'Indexing archive' -Completed
    Write-Progress -Id 5 -Activity 'Resolving missing files' -Completed
    try { Close-SqlConnection -ConnectionName $cn -ErrorAction Stop } catch { Write-Verbose "No connection to close: $($_.Exception.Message)" }
    Stop-Transcript | Out-Null
}
