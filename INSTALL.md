# Installation and initial setup

This guide prepares the Windows computer that will run the scripts. For operation, menu choices, and the complete parameter reference, see [README.md](./README.md).

## Prerequisites

1. **Windows and PowerShell 7.** Run the scripts using `pwsh`, not Windows PowerShell 5.1. Check with:

   ```powershell
   $PSVersionTable.PSVersion
   ```

2. **Kodi MySQL video database.** The computer must be able to reach the MySQL server and port. The account needs access to the relevant Kodi database, metadata, and the tables that the sync script reads and modifies. The script was developed against a Kodi `MyVideos131` schema; test with a copy before using another schema or Kodi version.
3. **Database permissions.** Sync needs the relevant `SELECT`, `INSERT`, `UPDATE`, and `DELETE` permissions, including access required by Kodi triggers. Its default backup also needs permission to create a database and create and populate tables there. A positive `-KeepBackups` additionally requires permission to drop old backup databases. Ask the database administrator to grant only what is needed.
4. **Accessible SSD and archive shares.** Windows must be able to read and recursively enumerate every configured media folder on both shares. Network credentials and mapped drives must be available to the Windows user running PowerShell. UNC paths can be used instead of mapped drives.
5. **Matching paths.** Each Kodi SMB root must correspond to the same share as its Windows root. The configured media folders must exist directly beneath both share roots, with the same names. The SSD and archive must be distinct and non-overlapping.
6. **A completed archive copy and a full MySQL backup.** The tool does not copy media. Back up the entire database independently, including triggers, routines, events, and views, and verify that it can be restored.
7. **SimplySql PowerShell module.** Setup can install it for the current user from the configured PowerShell repository after confirmation. If it is not already installed, repository access and a trusted package source are required.

If MySQL runs in a NAS container, ensure its TCP port is published and reachable from the Windows computer and that firewall rules and the MySQL account permit the connection. For example, check the configured host and port with:

```powershell
Test-NetConnection -ComputerName 'nas.example.net' -Port 3306
```

## 1. Place and inspect the scripts

Place [Setup-KodiSync.ps1](./Setup-KodiSync.ps1) and [Sync-KodiSsdToArchive.ps1](./Sync-KodiSsdToArchive.ps1) in the same folder. Review the scripts and parameter defaults before running them. The included defaults are for the original environment and may not match yours.

Open PowerShell 7 in that folder. If Windows blocks downloaded scripts, inspect them and your organization's execution policy first; after confirming the files are trusted, they can be unblocked individually:

```powershell
Unblock-File .\Setup-KodiSync.ps1
Unblock-File .\Sync-KodiSsdToArchive.ps1
```

## 2. Configure the shares and database

You can edit the parameter defaults at the top of each script or pass parameters when starting it. Keep common settings consistent between both scripts. Set an editable string default to `''`, or `Folders` to `@()`, to be prompted instead. `Password` is always requested securely if omitted; do not put a plaintext password into the scripts.

The included defaults are:

| Setting | Default |
| --- | --- |
| MySQL server / port / user | `192.168.2.5` / `3306` / `kodi` |
| Kodi SSD / archive SMB roots | `smb://192.168.2.5/downloads/` / `smb://192.168.2.5/archive/` |
| Windows SSD / archive roots | `X:\` / `U:\` |
| Media folders on each share | `filme`, `serien` |

The Windows roots can be UNC paths such as `\\nas.example.net\downloads\`. Use the actual SMB paths stored by Kodi for `SmbSsdRoot` and `SmbHddRoot`; a mapped drive letter is only used for Windows file access.

For TLS, both scripts default to `-SslMode Required`: traffic is encrypted but server identity is not verified. Prefer `VerifyFull` when the server certificate is trusted and matches the hostname. `Preferred` can fall back to plaintext and should be used only on a trusted network when necessary. See the [TLS section](./README.md#tls).

## 3. Run setup

With the included defaults:

```powershell
.\Setup-KodiSync.ps1
```

Or provide your own settings:

```powershell
.\Setup-KodiSync.ps1 `
    -Server 'nas.example.net' -Port 3306 -User 'kodi' `
    -LocalSsdRoot '\\nas.example.net\downloads\' `
    -LocalHddRoot '\\nas.example.net\archive\' `
    -Folders 'filme','serien' -SslMode VerifyFull
```

Enter the MySQL password when prompted. If SimplySql is missing, inspect the configured repository and type `INSTALL` when asked to authorize installation; PowerShell may also request repository trust. Setup then tests the connection and lists detected Kodi video databases. It does not change library records or register a scheduled task.

Setup accepts `Server`, `Port`, `User`, `Password` (`SecureString`), `SslMode`, `LocalSsdRoot`, `LocalHddRoot`, and `Folders`. SMB database roots and `Database` are sync-script parameters, not setup parameters.

## 4. Review the first sync report

Stop all Kodi clients and jobs that change the shares. Check the archive copy and your independent backup, then run:

```powershell
.\Sync-KodiSsdToArchive.ps1
```

Pass your customized settings to the sync script as well, including both SMB roots; see the [sync example](./README.md#sync-script-parameters). If auto-detection selects the wrong video database, pass `-Database` explicitly.

Review the report and CSV before choosing an action. To leave without database changes, enter `0` or press Enter at the menu. `Database only` deletion also requires typing `DELETE` exactly. See the [menu and status descriptions](./README.md#menu) before making changes.

## Troubleshooting

- **Share inaccessible:** verify the mapped drive or UNC path and credentials in the same Windows account and PowerShell session. Check that every configured folder is readable on both shares.
- **Connection or TLS error:** check the host, published port, firewall, MySQL account, server TLS configuration, and certificate trust. Use the same `SslMode` in setup and sync.
- **No Kodi video database detected:** check database privileges and that the server hosts the Kodi database. Sync can accept an explicit `-Database`; setup itself uses detection.
- **Incomplete or manual entries:** review the archive copy and report. Ambiguous filename matches and multipart files require manual attention.
- **Execution blocked:** inspect the downloaded files and execution policy; use `Unblock-File` only after verifying that the files are trusted.
