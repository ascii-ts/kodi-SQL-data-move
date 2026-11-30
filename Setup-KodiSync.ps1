<#
.SYNOPSIS
    Install the dependency and check access for Sync-KodiSsdToArchive.ps1.
.DESCRIPTION
    Requires PowerShell 7. Missing connection and share settings are requested interactively.
    The password is read securely and is not stored. SimplySql is installed for the current
    user if missing. The sync script is interactive and is not registered as a scheduled task.
    MySQL TLS is required by default. VerifyFull verifies the server certificate and
    hostname; Preferred permits an unencrypted connection and is suitable only on a trusted
    network. Configure the same SslMode when running the sync script.
    Edit the parameter defaults for your environment. Set a string default to ''
    or Folders to @() to request it interactively.
.EXAMPLE
    .\Setup-KodiSync.ps1
#>
[CmdletBinding()]
param(
    [string] $Server = '192.168.2.5',
    [ValidateRange(1, 65535)]
    [int] $Port = 3306,
    [string] $User = 'kodi',
    [securestring] $Password,
    [ValidateSet('Required', 'VerifyCA', 'VerifyFull', 'Preferred')]
    [string] $SslMode = 'Required',
    [string] $LocalSsdRoot = 'X:\',
    [string] $LocalHddRoot = 'U:\',
    [string[]] $Folders = @('filme', 'serien')
)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'Run this script with PowerShell 7 (pwsh.exe).' }
Write-Host "[OK] PowerShell $($PSVersionTable.PSVersion)" -ForegroundColor Green

foreach ($name in 'Server', 'User', 'LocalSsdRoot', 'LocalHddRoot') {
    if ([string]::IsNullOrWhiteSpace((Get-Variable -Name $name -ValueOnly))) {
        Set-Variable -Name $name -Value (Read-Host "Enter $name")
    }
    if ([string]::IsNullOrWhiteSpace((Get-Variable -Name $name -ValueOnly))) { throw "$name is required." }
}
if (-not $Password) { $Password = Read-Host 'Enter MySQL password' -AsSecureString }
if (-not $Folders -or $Folders.Count -eq 0) {
    $Folders = @((Read-Host 'Enter media folders (comma-separated, same names on both shares)').Split(',') | ForEach-Object { $_.Trim() })
}
foreach ($folder in $Folders) {
    if ([string]::IsNullOrWhiteSpace($folder) -or $folder -in '.', '..' -or
        $folder -match '[\\/:*?"<>|\x00-\x1f]' -or $folder -match '[. ]$') {
        throw "Invalid media folder name: '$folder'. Use a single folder name, not a path."
    }
    if (@($Folders | Select-Object -Unique).Count -ne $Folders.Count) { throw 'Media folder names must be unique.' }
}
foreach ($root in $LocalSsdRoot, $LocalHddRoot) {
    foreach ($folder in $Folders) {
        $path = Join-Path $root $folder
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { throw "Cannot access folder '$path'." }
        Write-Host "[OK] Access to $path" -ForegroundColor Green
    }
}

if (-not (Get-Module -ListAvailable SimplySql)) {
    $answer = Read-Host 'Install SimplySql from the configured PowerShell repository? Type INSTALL to confirm'
    if ($answer -cne 'INSTALL') { throw 'SimplySql installation was not confirmed.' }
    Write-Host 'Installing SimplySql for the current user...'
    if (Get-Command Install-PSResource -ErrorAction SilentlyContinue) {
        Install-PSResource SimplySql -Scope CurrentUser
    }
    else {
        Install-Module SimplySql -Scope CurrentUser -Force -AllowClobber
    }
}
Import-Module SimplySql
Write-Host "[OK] SimplySql $((Get-Module SimplySql).Version)" -ForegroundColor Green

$csb = [System.Data.Common.DbConnectionStringBuilder]::new()
$csb['Server'] = $Server; $csb['Port'] = $Port; $csb['User ID'] = $User
$csb['Password'] = [pscredential]::new($User, $Password).GetNetworkCredential().Password
$csb['AllowPublicKeyRetrieval'] = ($SslMode -eq 'Preferred'); $csb['SslMode'] = $SslMode
$connected = $false
try {
    Open-MySqlConnection -ConnectionName setup -ConnectionString $csb.ConnectionString
    $connected = $true
    $csb.Remove('Password') | Out-Null
    Write-Host "[OK] MySQL $((Invoke-SqlScalar -ConnectionName setup -Query 'SELECT VERSION()')) at ${Server}:$Port" -ForegroundColor Green
    $dbs = @(Invoke-SqlQuery -ConnectionName setup -Query "SELECT DISTINCT TABLE_SCHEMA AS db FROM information_schema.TABLES WHERE TABLE_NAME='movielinktvshow' AND TABLE_SCHEMA NOT LIKE '%\_bak\_%'")
    if (-not $dbs.Count) { throw 'No Kodi video database found; check the MySQL account permissions.' }
    Write-Host "[OK] Kodi video databases: $(($dbs | ForEach-Object db) -join ', ')" -ForegroundColor Green
    Write-Host 'The table-data backup requires CREATE database privileges; backup retention also requires DROP.'
    if ($SslMode -eq 'Preferred') { Write-Host 'WARNING: TLS is optional and server identity is not verified. Use a trusted network.' -ForegroundColor Yellow }
    elseif ($SslMode -eq 'Required') { Write-Host 'TLS is required but server identity is not verified; use VerifyFull if supported.' -ForegroundColor Yellow }
}
finally {
    $csb.Remove('Password') | Out-Null
    if ($connected) { Close-SqlConnection -ConnectionName setup }
}
Write-Host "`nNext: run .\Sync-KodiSsdToArchive.ps1 and review the report before choosing an action." -ForegroundColor Cyan
