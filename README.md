# PWSH7-Manager

`Manage-Pwsh.ps1` installs and updates PowerShell 7 (ZIP package) **system-wide** on Windows.
It runs on Windows PowerShell 5.1; the scheduled auto-update runs as SYSTEM.

## Why

Starting with PowerShell 7.7 Microsoft no longer ships an MSI package. The MSIX package is
registered per user only and cannot be used by SYSTEM (scheduled tasks, services, monitoring
agents). This script keeps a system-wide copy under `C:\Program Files\pwsh` instead.

## Layout

| Path | Purpose |
|---|---|
| `C:\Program Files\pwsh\<a.b.c.d>\` | one folder per version |
| `C:\Program Files\pwsh\7` | symlink to the active version - point your tasks here |
| `C:\ProgramData\pwsh-manager\` | script copy for the task, logs, `status.json` |

## Usage

All commands require an elevated shell. One command per call.

```powershell
.\Manage-Pwsh.ps1 -List                     # available stable 7.x versions (installed / active / pinned)
.\Manage-Pwsh.ps1 -Setup                    # install the latest version, point the link to it
.\Manage-Pwsh.ps1 -Setup -Version 7.6.10    # install a specific version, point the link to it
.\Manage-Pwsh.ps1 -Pin                      # keep the active version (creates pwsh-manager.lock)
.\Manage-Pwsh.ps1 -Unpin                    # release the pin
.\Manage-Pwsh.ps1 -AutoUpdate:$true         # create scheduled task \pwsh-manager (SYSTEM, daily 04:23)
.\Manage-Pwsh.ps1 -AutoUpdate:$false        # remove the scheduled task
.\Manage-Pwsh.ps1                           # update run (what the scheduled task does)
```

Common parameters: `-WhatIf` (dry run), `-Confirm`, `-Verbose`.
Options: `-AutoUpdateTime 'HH:mm'`, `-Keep <n>` (default 2), `-Force`.

## Behaviour

- Only stable releases (no preview/draft) of the configured major version (`-Major`, default 7).
- Download is verified against the SHA256 published with the GitHub release; no checksum, no install.
- The new `pwsh.exe` must start and report the expected version before the link is switched.
- **Pin:** all steps run as usual (new versions are staged), only the symlink is not switched.
- **Cleanup:** keeps the newest version + the last 2 older ones, plus always the pinned version and
  the current link target (max. 4). Folders with running processes are never deleted.

## Rollback

```powershell
.\Manage-Pwsh.ps1 -Setup -Version 7.7.0     # nothing is downloaded if it is still present
.\Manage-Pwsh.ps1 -Pin
```

## Status

Draft - not yet tested in production.
