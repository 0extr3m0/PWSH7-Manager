# PWSH7-Manager

**System-wide PowerShell 7 for Windows servers - installed, updated and pinned by one script, without MSI and without MSIX.**

`Manage-Pwsh.ps1` downloads the official PowerShell 7 ZIP package from Microsoft's GitHub releases,
verifies it, installs it under `C:\Program Files\pwsh\<version>` and keeps a stable symlink
`C:\Program Files\pwsh\7` pointing to the active version. A daily scheduled task running as SYSTEM
keeps it up to date - with a smoke test before every switch, version pinning, easy rollback and
automatic cleanup. The script itself runs on the built-in **Windows PowerShell 5.1**, so it works on
a machine that has no PowerShell 7 at all.

> **Disclaimer:** This is an independent community project. It is not made, endorsed or supported by
> Microsoft. See [Trademarks and affiliation](#trademarks-and-affiliation).

---

## Table of contents

- [Why this exists](#why-this-exists)
- [Features](#features)
- [Requirements](#requirements)
- [Getting started](#getting-started)
- [Commands](#commands)
- [How it works](#how-it-works)
- [Pinning and rollback](#pinning-and-rollback)
- [Files and folders](#files-and-folders)
- [Security](#security)
- [Updating the tool itself](#updating-the-tool-itself)
- [Troubleshooting](#troubleshooting)
- [License](#license)
- [Trademarks and affiliation](#trademarks-and-affiliation)

---

## Why this exists

Starting with **PowerShell 7.7**, Microsoft no longer publishes an MSI installer. The remaining
installer is an **MSIX** package, and MSIX packages are registered **per user**:

- Installing it as an administrator - even with `winget install --scope machine` - registers it
  only for that one user account.
- The **SYSTEM** account cannot use it at all.

That breaks everything that runs as SYSTEM and needs a current `pwsh.exe`: scheduled tasks,
services, deployment tools and monitoring agents. One real-world example: the PowerShell module of
Veeam Backup & Replication 13.x requires PowerShell **7.6 or later** and refuses to load in Windows
PowerShell 5.1.

PowerShell 7 is still published as a plain **ZIP package** for every release. PWSH7-Manager turns
that ZIP into a proper, system-wide, self-updating installation.

## Features

- **System-wide**: one installation under `C:\Program Files\pwsh`, usable by every account
  including SYSTEM.
- **Stable path**: point tasks and services at `C:\Program Files\pwsh\7\pwsh.exe` - the symlink is
  switched on update, your configuration never changes.
- **Verified downloads**: every ZIP is checked against the SHA256 published with the GitHub
  release. No checksum, no install.
- **Download into RAM**: the ZIP is downloaded into memory, verified and extracted from there - it
  is never written to disk.
- **Smoke test** before every switch: the new `pwsh.exe` must start and report the expected version,
  otherwise the link stays where it is.
- **Daily auto-update** as a scheduled task running as SYSTEM.
- **Pinning**: freeze the active version; new versions are still downloaded and staged, but not
  activated.
- **Easy rollback**: the last versions stay on disk, switching back needs no download.
- **Automatic cleanup**: keeps the newest version, the two previous ones, plus the pinned and the
  active version - at most four.
- **Optional PATH entry**: `pwsh` works from any new console.
- **Safe to try**: `-WhatIf`, `-Confirm` and `-Verbose` on every command.
- **No dependencies**: Windows PowerShell 5.1 and an internet connection to GitHub are all it needs.

## Requirements

**In production use** on Windows Server 2022 (Windows PowerShell 5.1.20348) with PowerShell 7.6.10
and 7.7.0, running a Veeam Backup & Replication 13.1 collector as SYSTEM.

- Windows 10 / 11 or Windows Server 2016 or later, x64 (only Windows Server 2022 has been tested so far)
- Windows PowerShell 5.1 (built into Windows)
- Administrator rights
- HTTPS access to `api.github.com` and `github.com` (release downloads)

## Getting started

```powershell
# 1. Get the script
git clone https://github.com/0extr3m0/PWSH7-Manager.git
cd PWSH7-Manager

# 2. Open an elevated Windows PowerShell and install
powershell -ExecutionPolicy Bypass -File .\Manage-Pwsh.ps1 -Setup

# 3. Enable the daily auto-update (SYSTEM, 04:23 by default)
powershell -ExecutionPolicy Bypass -File .\Manage-Pwsh.ps1 -AutoUpdate:$true
```

From now on everything runs from `C:\ProgramData\pwsh-manager\`. The cloned folder is no longer
needed and can be deleted.

Then point your scheduled tasks, services or agents at:

```
C:\Program Files\pwsh\7\pwsh.exe
```

**Notes on starting the script**

- On Windows 10/11 the default execution policy is `Restricted`, so a plain `.\Manage-Pwsh.ps1`
  does not run. Use `powershell -ExecutionPolicy Bypass -File ...` as shown above.
- If you downloaded the script as a ZIP through a browser, Windows marks it as coming from the
  internet. Run `Unblock-File .\Manage-Pwsh.ps1` first.
- Without administrator rights the script stops immediately with a warning and changes nothing.

Want to see first what would happen? Add `-WhatIf -Verbose` to any command.

## Commands

One command per call. Every command requires an elevated shell.

| Command | What it does |
|---|---|
| `-List` | Lists all available stable 7.x releases with date and status (*installed*, *active*, *pinned*). Changes nothing. |
| `-Setup` | Installs the script to `C:\ProgramData\pwsh-manager\` (with locked-down permissions), installs the latest version, points the link to it and adds the link folder to the machine PATH. |
| `-Setup -Version 7.6.10` | Same, but installs and activates a specific version (`7.6.10` and `7.6.10.0` both work). |
| `-Setup -AddToPath:$false` | Setup without touching the machine PATH. |
| `-Pin` | Pins the active version. |
| `-Unpin` | Releases the pin. |
| `-AutoUpdate:$true` | Creates the scheduled task `\pwsh-manager` (SYSTEM, daily). Updates it without error if it already exists. |
| `-AutoUpdate:$false` | Removes the scheduled task. No error if it does not exist. |
| *(no command)* | Update run - this is what the scheduled task does. |

**Options**

| Option | Default | Meaning |
|---|---|---|
| `-AutoUpdateTime 'HH:mm'` | `04:23` | Time of day for the scheduled task (with `-AutoUpdate:$true`). |
| `-AddToPath <bool>` | `$true` | With `-Setup`: append `C:\Program Files\pwsh\7` to the machine PATH. An existing entry is never removed. |
| `-Keep <n>` | `2` | Number of older versions kept besides the newest one. |
| `-Major <n>` | `7` | Major version to manage. |
| `-Force` | - | Re-download and extract a version that is already present (not allowed for the active or pinned version). |
| `-WhatIf` | - | Dry run: shows every change, performs none, writes no log or status. |
| `-Confirm` | - | Asks before each change. |
| `-Verbose` | - | Shows details: GitHub query, releases found, checksums, pin state, cleanup decisions. |

## How it works

Each update run (scheduled task or call without a command):

1. **Find** the latest stable release of the major version from the GitHub API. Previews and drafts
   are ignored; a future 8.x is never put behind the `7` link.
2. **Download** `PowerShell-<version>-win-x64.zip` into memory, **verify** its SHA256 against the
   checksum published with the release and **extract** it to `C:\Program Files\pwsh\<a.b.c.d>`.
   Extraction goes to a temporary folder that is renamed at the end, so there is never a
   half-extracted version folder.
3. **Smoke test**: start the new `pwsh.exe` and check that it reports the expected version.
4. **Switch** the symlink `C:\Program Files\pwsh\7` to the new version (skipped when pinned).
5. **Clean up** old versions.

Example with a pin on 7.6.0.0:

| New version | Link points to | Kept | Deleted |
|---|---|---|---|
| 7.7.0.0 | 7.6.0.0 (pinned) | 7.7.0.0, 7.6.0.0 | - |
| 7.7.1.0 | 7.6.0.0 (pinned) | 7.7.1.0, 7.7.0.0, 7.6.0.0 | - |
| 7.8.0.0 | 7.6.0.0 (pinned) | 7.8.0.0, 7.7.1.0, 7.7.0.0, 7.6.0.0 | - |
| 7.8.1.0 | 7.6.0.0 (pinned) | 7.8.1.0, 7.8.0.0, 7.7.1.0, 7.6.0.0 | 7.7.0.0 |

Version folders that a running process was started from are never deleted.

## Pinning and rollback

**Pin** the active version - for example while a dependent application is being tested:

```powershell
.\Manage-Pwsh.ps1 -Pin       # creates pwsh-manager.lock in the active version folder
.\Manage-Pwsh.ps1 -Unpin     # the next run activates the newest version again
```

While pinned, new versions are still downloaded, verified and staged - only the symlink is not
switched. If someone changes the link by hand, the next run resets it to the pinned version.

**Roll back** to a previous version (no download if it is still on disk):

```powershell
.\Manage-Pwsh.ps1 -Setup -Version 7.7.0
.\Manage-Pwsh.ps1 -Pin       # otherwise the next auto-update switches to the newest version again
```

## Files and folders

| Path | Content |
|---|---|
| `C:\Program Files\pwsh\<a.b.c.d>\` | One folder per installed version (about 250 MB each) |
| `C:\Program Files\pwsh\7` | Symlink to the active version |
| `C:\Program Files\pwsh\<a.b.c.d>\pwsh-manager.lock` | Pin marker (content: version number) |
| `C:\ProgramData\pwsh-manager\Manage-Pwsh.ps1` | Installed copy of the script - this is what the scheduled task runs |
| `C:\ProgramData\pwsh-manager\status.json` | Result of the last run (`ok`, `updated`, `pinned`, `installed`, `error`) - handy for monitoring |
| `C:\ProgramData\pwsh-manager\log\` | Daily log files, kept for 30 days |
| Task Scheduler `\pwsh-manager` | Daily auto-update, runs as SYSTEM |

Example `status.json`:

```json
{
    "checked": "2026-12-06T13:20:09.5013010Z",
    "state": "installed",
    "link": "C:\\Program Files\\pwsh\\7",
    "current": "7.7.0.0",
    "latest": "7.7.0.0",
    "message": "setup 7.7.0.0"
}
```

Exit codes: `0` = ok, `1` = error.

## Security

- **Checksums**: downloads are verified against the SHA256 digest published by GitHub for the
  release asset (fallback: `hashes.sha256` from the release). A missing or mismatching checksum
  aborts the installation.
- **No temporary files**: the ZIP stays in memory; only the extracted files are written.
- **SYSTEM never runs a user-writable script**: the scheduled task always runs the installed copy in
  `C:\ProgramData\pwsh-manager\`, never the file you started `-Setup` from (for example a clone in
  your user profile).
- **Locked-down state folder**: `C:\ProgramData\pwsh-manager` does not inherit the default
  `C:\ProgramData` permissions (where every user may create files). It is set to: SYSTEM and
  Administrators full control, Users read and execute only. Permissions are set by SID, so they
  work on every Windows language.
- **Admin check up front**: without elevation the script does nothing.
- **PATH handling**: the machine PATH is edited in the registry directly, so its existing type
  (`REG_SZ` or `REG_EXPAND_SZ`) and unexpanded entries such as `%SystemRoot%` are preserved.

## Updating the tool itself

The scheduled task runs the installed copy in `C:\ProgramData\pwsh-manager\`. After a `git pull`,
refresh that copy:

```powershell
powershell -ExecutionPolicy Bypass -File .\Manage-Pwsh.ps1 -Setup
```

`-Setup` (and `-AutoUpdate:$true`) only copies the script if it differs from the installed one.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `running scripts is disabled on this system` | Execution policy. Start with `powershell -ExecutionPolicy Bypass -File ...`. |
| `No administrator rights available for installation` | Start the console with *Run as administrator*. |
| `pwsh` still starts another version | Another `pwsh.exe` (e.g. an old MSI install in `C:\Program Files\PowerShell\7`) comes earlier in PATH. The script warns about this. Remove the old installation or the PATH entry. |
| New PATH entry not visible | Only new sessions see it. Open a new console (services may need a restart). |
| `No SHA256 checksum found` | GitHub did not return a checksum for the asset - the install is aborted on purpose. Try again later. |
| Status `error` in `status.json` | Details are in the log under `C:\ProgramData\pwsh-manager\log\`. |

## License

Copyright (C) 2026 Chris ([0extr3m0](https://github.com/0extr3m0))

This program is free software: you can redistribute it and/or modify it under the terms of the
**GNU General Public License version 3** as published by the Free Software Foundation, or (at your
option) any later version. See [LICENSE](LICENSE).

Forks, modifications and redistribution are welcome under the terms of the GPLv3.

**Additional term (GPLv3 section 7(b))** - see [NOTICE](NOTICE): the author attribution
"Chris (0extr3m0) - https://github.com/0extr3m0" and the link to the original project
https://github.com/0extr3m0/PWSH7-Manager must be preserved in the script header and in the
documentation of all copies, forks and derived works.

This program is distributed in the hope that it will be useful, but **WITHOUT ANY WARRANTY**;
without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

## Trademarks and affiliation

- **PowerShell**, **Windows** and **Microsoft** are trademarks of the Microsoft group of companies.
  All other trademarks belong to their respective owners. They are used here only to describe what
  this tool works with.
- **No rights are claimed** to any Microsoft trademark, product or software.
- **PWSH7-Manager is an independent, self-built tool.** It was created without the participation,
  review, approval or endorsement of Microsoft and is not affiliated with Microsoft in any way.
- PowerShell itself is **not part of this repository**. The script downloads the official, unmodified
  release packages directly from Microsoft's GitHub repository
  ([PowerShell/PowerShell](https://github.com/PowerShell/PowerShell)); PowerShell is licensed
  separately by Microsoft under its own license.
- Veeam is mentioned only as an example of software that needs a system-wide PowerShell 7; this
  project is not affiliated with Veeam either.
