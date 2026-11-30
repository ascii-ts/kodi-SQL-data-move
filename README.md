# Kodi SSD-to-archive database sync

This tool updates a Kodi MySQL video database after media has been copied from an SSD share to an archive share and subsequently removed from the SSD. It compares database entries with the shares, reports proposed changes, and waits for an interactive choice.

**It does not copy, move, or delete media files.** Copy the media to the archive separately, for example with `rsync`, and verify that the copy is complete before using this tool.

> **Before making changes:** stop all Kodi clients, stop copy or cleanup jobs affecting the shares, and create and verify an independent full MySQL backup. Keep Kodi and those jobs stopped until the script exits. This script directly changes the Kodi database.

## Files

| File | Purpose |
| --- | --- |
| [Setup-KodiSync.ps1](./Setup-KodiSync.ps1) | One-time preparation: checks PowerShell and share access, installs SimplySql if needed, and tests the MySQL connection. |
| [Sync-KodiSsdToArchive.ps1](./Sync-KodiSsdToArchive.ps1) | Performs the inventory, displays a report and menu, and applies selected database changes. |
| [INSTALL.md](./INSTALL.md) | Prerequisites and step-by-step installation. |

Setup is separate so dependencies and connectivity can be checked without modifying the Kodi library. The sync script remains an interactive tool; setup does not register a scheduled task.

## Typical workflow

1. Follow [INSTALL.md](./INSTALL.md), configure the paths for your environment, and verify your independent database backup.
2. Stop Kodi and any jobs modifying either share. Ensure the archive copy is complete.
3. Start PowerShell 7 in the folder containing the scripts and run:

   ```powershell
   .\Sync-KodiSsdToArchive.ps1
   ```

4. Enter the MySQL password securely when prompted. Review the report and its CSV, especially archive matches and database-only entries.
5. Choose a menu action, or enter `0` (or press Enter) to exit without further changes. After an action the script rescans and presents the remaining actionable entries.
6. When finished, restart Kodi and check the library.

The script uses the defaults in its parameter block unless overridden on the command line. The included defaults describe the original environment and **must be checked and adapted** before use. To request a string value interactively, set its default to `''` or pass an empty string. Set `Folders` to `@()` to request the folder list. The password has no default and is requested as a `SecureString` unless one is supplied.

## What the script checks

- It inventories the configured SSD folders and checks database paths and files under the SSD SMB root.
- When a missing SSD file exists at the expected archive location, its database entry can be redirected to the archive.
- If an expected archive file is missing, the script indexes the configured archive folders and searches by **filename**, not file contents. When several filenames match, it prefers matches in the same relative top-level media/series folder; unresolved multiple matches require manual review. A unique filename match is not proof that the content is correct: review it before applying.
- For duplicate library entries at corresponding SSD and archive paths, the SSD entry is retained when the SSD file exists. The archive database entry is removed; watched play counts and the latest `lastPlayed` are merged. The resume point is taken from the more recently played archive entry when applicable.
- Missing files and empty folder entries can be removed from the database after explicit confirmation. Empty series may also be removed; series with remaining episodes may be relinked.

The script only considers the configured folders and Kodi database paths under the configured roots. It does not repair every possible Kodi library inconsistency. Multipart `stack://` entries and ambiguous matches may need manual work. When an archive folder is incomplete, check the copy before taking action.

## Report statuses

| Status | Meaning |
| --- | --- |
| **Move** | An SSD entry is missing on disk and an archive target was found. The database reference can be updated. |
| **Duplicate** | Matching SSD and archive library entries were found and the SSD file exists. The archive database entry can be removed while preserving the SSD entry and merging watched state. |
| **Database only** | A file was not found on the SSD or in the configured archive folders, or a missing folder has a database entry. Review carefully before deleting database entries. Folders are removed only when empty. |
| **Blocked** | A parent folder cannot be moved because a child cannot currently be moved. Resolve the child and rescan. |
| **Incomplete** | An archive folder exists but one or more expected files are missing. Check the archive copy. |
| **Missing from archive** | A missing SSD item was not found at its expected archive location. The filename search may reclassify it. |
| **Manual** | A multipart file or ambiguous archive match needs manual review. |

## Menu

| Choice | Action |
| --- | --- |
| `1` | Process all actionable **Move**, **Duplicate**, and **Database only** entries. |
| `2` | Process **Move** entries only. |
| `3` | Process **Duplicate** entries only. |
| `4` | Delete **Database only** entries only. |
| `0` or Enter | Exit without further changes. Previously committed actions remain in place. |

Choices `1` and `4` require typing the exact uppercase word `DELETE` if they include database-only entries. Any other response returns to the menu without applying that selection. After an action, the script rescans; a previously blocked parent may then become actionable. If no automatic actions remain, it exits even if manual, incomplete, or blocked entries still require attention.

## Sync script parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `Server` | `192.168.2.5` | MySQL server hostname or IP address. |
| `Port` | `3306` | MySQL TCP port, from 1 to 65535. |
| `User` | `kodi` | MySQL account used for the database connection. |
| `Password` | Prompt | MySQL password as a `SecureString`; do not store plaintext passwords in scripts or publish them. |
| `SslMode` | `Required` | MySQL TLS mode: `Required`, `VerifyCA`, `VerifyFull`, or `Preferred`. See [TLS](#tls). |
| `Database` | Auto-detect | Video database name. Detection looks for databases containing `movielinktvshow` and selects the highest numeric suffix; specify the name if that is not the intended database. |
| `SmbSsdRoot` | `smb://192.168.2.5/downloads/` | SSD share root as stored in Kodi database paths. |
| `SmbHddRoot` | `smb://192.168.2.5/archive/` | Archive share root as stored in Kodi database paths. |
| `LocalSsdRoot` | `X:\` | Absolute Windows drive or UNC path to the same SSD share. |
| `LocalHddRoot` | `U:\` | Absolute Windows drive or UNC path to the same archive share. |
| `Folders` | `filme`, `serien` | Folder names directly below each share root to inspect. The same names must exist on both shares. |
| `NoBackup` | Off | Skip the script's table-data backup. Use only if an independent full backup is available. |
| `KeepBackups` | `0` | Number of script-created backups to retain. `0` retains all; a positive value causes older matching backup databases to be **dropped** after creating a backup. |
| `LogDir` | `logs` beside the script | Directory for transcripts and per-scan CSV reports. |

SSD and archive roots must refer to distinct, non-overlapping shares. The SMB roots must correspond to the Kodi paths; the local roots must correspond to those same shares. An inaccessible configured media folder stops the run. Only single folder names, not nested paths, are accepted in `Folders`.

Example with explicit settings:

```powershell
.\Sync-KodiSsdToArchive.ps1 `
    -Server 'nas.example.net' -User 'kodi' -Database 'MyVideos131' `
    -SmbSsdRoot 'smb://nas.example.net/downloads/' `
    -SmbHddRoot 'smb://nas.example.net/archive/' `
    -LocalSsdRoot '\\nas.example.net\downloads\' `
    -LocalHddRoot '\\nas.example.net\archive\' `
    -Folders 'filme','serien' -SslMode VerifyFull
```

This example requires a trusted server certificate matching the hostname. The password is prompted securely. Both scripts also support PowerShell's common parameters such as `-Verbose`. See `Get-Help .\Sync-KodiSsdToArchive.ps1 -Full` for embedded help.

## TLS

- `Required` requires encryption but does **not** verify server identity.
- `VerifyCA` verifies the server certificate chain.
- `VerifyFull` verifies both the certificate chain and server hostname; use it when the server and client trust are configured accordingly.
- `Preferred` can fall back to an unencrypted connection and does not verify server identity. Use it only when you understand the risk and trust the network.

Configure the same mode for setup and sync. If the server does not support TLS, the default `Required` connection fails rather than silently falling back.

## Backups, logs, and limitations

Before the first selected action in a run, the script normally creates a database named `<database>_bak_<timestamp>` and copies the base tables and their data. This is **not a complete MySQL backup**: triggers, routines, events, and views are not copied. The copy is not an atomic full-database snapshot. Maintain and test an independent full backup and recovery procedure.

Each selected action is attempted in a database transaction; on an error the script attempts a rollback. A rollback depends on the database tables and affected operations supporting transactions. Backup creation and optional old-backup removal occur outside that transaction. `-NoBackup` disables the script's copy, and a positive `-KeepBackups` can permanently delete older matching backup databases.

Progress is shown while scanning. The database-entry percentage covers the in-scope path and file rows; duplicate checks, archive indexing, reporting, and database changes are additional work. Large libraries can take time and use memory for the SSD inventory, plan, and archive filename index.

The transcript and CSV reports can contain database names, server addresses, media titles, and paths. Protect them and review them before sharing or publishing. The scripts do not intentionally save the password.
