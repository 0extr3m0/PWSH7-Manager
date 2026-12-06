<#
.SYNOPSIS
    Installs and updates PowerShell 7 (ZIP package) system-wide.
    Runs on Windows PowerShell 5.1; the scheduled auto-update runs as SYSTEM.

.DESCRIPTION
    Background: Starting with PowerShell 7.7 there is no MSI package anymore. The MSIX package is
    registered per user only and cannot be used by SYSTEM - so scheduled tasks, services and
    monitoring agents running as SYSTEM (e.g. Veeam B&R 13.x, which requires pwsh >= 7.6) have
    no supported way to get a current PowerShell 7.

    Layout:  C:\Program Files\pwsh\<a.b.c.d>\        one folder per version
             C:\Program Files\pwsh\7  -> symlink     points to the active version
             C:\ProgramData\pwsh-manager\            script (for the task), logs, status.json

    COMMANDS (one per call; every command requires admin rights - the script aborts
              immediately with a warning when not elevated)

      (no parameters)           Update run - this is what the scheduled task does:
                                1. determine the latest stable 7.x release (no preview/draft)
                                2. if new: download win-x64.zip into RAM (never written to disk),
                                   verify SHA256, extract from memory
                                3. smoke test (pwsh.exe starts and reports the expected version)
                                4. point the symlink to the latest version   (skipped when pinned)
                                5. clean up

      -List                     list available stable versions (with status
                                installed / active / pinned)

      -Setup                    initial setup:
                                - installs this script to C:\ProgramData\pwsh-manager\ and locks
                                  the folder down (inheritance off; SYSTEM + Administrators full
                                  control, Users read/execute only)
                                - installs the latest version and points the link to it
                                - adds C:\Program Files\pwsh\7 to the machine PATH
                                  (unless -AddToPath:$false)
      -Setup -Version 7.6.10    same, but installs a specific version.
                                Note: without -Pin, the next auto-update run switches back to the
                                latest version.
                                If a different version is pinned, -Setup aborts (run -Unpin first).
      -AddToPath:$false         (with -Setup) do not add the link folder to the machine PATH.
                                Default is $true. An existing PATH entry is left untouched.

      -Pin                      pin the active version (link target):
                                creates 'pwsh-manager.lock' (content: version number) in its folder.
      -Unpin                    remove the lock file(s).

      -AutoUpdate:$true         create the scheduled task '\pwsh-manager' (SYSTEM, daily at
                                -AutoUpdateTime). The task runs the installed copy
                                C:\ProgramData\pwsh-manager\Manage-Pwsh.ps1 (refreshed from the
                                calling script if it differs).
                                If the task already exists, it is updated without error.
                                Note: after 'git pull' run -Setup or -AutoUpdate:$true again so the
                                installed copy is refreshed.
      -AutoUpdate:$false        remove the scheduled task. No error if it does not exist.

    CLEANUP
      Kept: latest version + the last -Keep (default 2) older ones, plus always the pinned
      version and the current link target -> max. 4 versions.
      Folders that a running process was started from are not deleted.

    PIN
      When pinned, all steps run as usual except the symlink switch. New versions are therefore
      still downloaded and staged. If someone changed the link, it is reset to the pinned version.

    ROLLBACK
      .\Manage-Pwsh.ps1 -Setup -Version 7.7.0      (nothing is downloaded if it is still present)
      .\Manage-Pwsh.ps1 -Pin

    COMMON PARAMETERS
      -WhatIf                   dry run: shows what would be downloaded, switched, pinned,
                                deleted or (un)registered - changes nothing, writes no log/status.
      -Confirm                  asks before each change.
      -Verbose                  additional details (GitHub query, releases found, pin state,
                                cleanup decisions).

    Exit code: 0 = ok, 1 = error

.NOTES
    Name     : PWSH7-Manager (Manage-Pwsh.ps1)
    Version  : 1.0.0 (2026-12-06)
    Author   : Chris (0extr3m0) - https://github.com/0extr3m0
    Project  : https://github.com/0extr3m0/PWSH7-Manager

    Copyright (C) 2026 Chris (0extr3m0)
    SPDX-License-Identifier: GPL-3.0-or-later

    This program is free software: you can redistribute it and/or modify it under the terms of
    the GNU General Public License as published by the Free Software Foundation, either
    version 3 of the License, or (at your option) any later version. It is distributed WITHOUT
    ANY WARRANTY; see the LICENSE file or <https://www.gnu.org/licenses/>.

    Additional term (GPLv3 section 7(b)): this author attribution - name, profile link and project
    link above - must be preserved in this file and in all copies, forks and derived works.

    Trademarks / no affiliation: PowerShell, Windows and Microsoft are trademarks of the
    Microsoft group of companies. This is an independent, community-built tool. It was created
    without the participation, review or endorsement of Microsoft and is not affiliated with
    Microsoft. No rights to Microsoft trademarks or products are claimed. PowerShell itself is
    downloaded unmodified from Microsoft's official GitHub releases and is subject to its own
    license (MIT).

    ASCII only, so that PS 5.1 reads the file correctly without a BOM.

.LINK
    https://github.com/0extr3m0/PWSH7-Manager
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]         $List,
    [switch]         $Setup,
    [string]         $Version,                       # only with -Setup, e.g. 7.6.10 or 7.6.10.0
    [switch]         $Pin,
    [switch]         $Unpin,
    [object]         $AutoUpdate,                    # -AutoUpdate:$true / -AutoUpdate:$false (bool or text)
    [string]         $AutoUpdateTime = '04:23',      # time of day for the daily task (HH:mm)
    [int]            $Major          = 7,
    [string]         $BaseDir        = 'C:\Program Files\pwsh',
    [string]         $StateDir       = 'C:\ProgramData\pwsh-manager',
    [int]            $Keep           = 2,            # older versions kept besides the latest
    [object]         $AddToPath      = $true,        # only with -Setup: add link folder to machine PATH (bool or text)
    [switch]         $Force                          # re-download/extract even if already present
)

# --- Admin check: abort immediately without elevation (applies to every command) ----------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning 'No administrator rights available for installation. Please run as administrator.'
    exit 1
}

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # otherwise Invoke-WebRequest is extremely slow in PS 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# -WhatIf / -Confirm: every change is gated explicitly via Approve() (ShouldProcess).
# The preference variables are reset afterwards so that cmdlets inside an approved block
# run normally instead of printing a second "What if" or asking a second time.
$script:Cmd = $PSCmdlet
$dry = [bool]$WhatIfPreference
$WhatIfPreference  = $false
$ConfirmPreference = 'None'

# --- Validate parameters -------------------------------------------------------------------
# -AutoUpdate and -AddToPath accept real booleans and text: with "powershell.exe -File ..."
# every argument arrives as a string ("$true", "True", "1", ...), which [bool] would reject.
function ConvertTo-Bool($value, [string]$name) {
    if ($value -is [bool]) { return $value }
    if ($value -is [int])  { return [bool]$value }
    switch -Regex ([string]$value) {
        '^\s*\$?(true|1|yes|on)\s*$'   { return $true }
        '^\s*\$?(false|0|no|off)\s*$'  { return $false }
    }
    Write-Host "Error: invalid value '$value' for -$name (use `$true or `$false)."   # Write-Host: not swallowed by the assignment
    exit 1
}
if ($null -ne $AutoUpdate) { $AutoUpdate = ConvertTo-Bool $AutoUpdate 'AutoUpdate' }
$AddToPath = ConvertTo-Bool $AddToPath 'AddToPath'

$cmds = @()
if ($List)                 { $cmds += '-List' }
if ($Setup)                { $cmds += '-Setup' }
if ($Pin)                  { $cmds += '-Pin' }
if ($Unpin)                { $cmds += '-Unpin' }
if ($null -ne $AutoUpdate) { $cmds += '-AutoUpdate' }
if ($cmds.Count -gt 1) { Write-Output "Error: only one command per call allowed ($($cmds -join ', '))."; exit 1 }
if ($Version -and -not $Setup) { Write-Output 'Error: -Version can only be used together with -Setup.'; exit 1 }
if ($PSBoundParameters.ContainsKey('AddToPath') -and -not $Setup) { Write-Output 'Error: -AddToPath can only be used together with -Setup.'; exit 1 }

$lockName   = 'pwsh-manager.lock'
$taskName   = 'pwsh-manager'
$taskPath   = '\'
$logDir     = Join-Path $StateDir 'log'
$status     = Join-Path $StateDir 'status.json'
$scriptDest = Join-Path $StateDir 'Manage-Pwsh.ps1'
$link       = Join-Path $BaseDir ([string]$Major)
$logFile    = Join-Path $logDir ('pwsh-manager_{0:yyyy-MM-dd}.log' -f (Get-Date))
$ghHdr      = @{ 'User-Agent' = 'pwsh-manager'; 'Accept' = 'application/vnd.github+json' }

# --- Helper functions ----------------------------------------------------------------------
function Log([string]$msg, [string]$lvl = 'INFO') {
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $lvl, $msg
    if (-not $dry) { Add-Content -Path $logFile -Value $line -Encoding UTF8 }
    Write-Host $line    # deliberately not Write-Output: log lines would end up in function return values
}

# Gate for every change: honours -WhatIf (prints "What if: ...", returns $false) and -Confirm
function Approve([string]$target, [string]$action) {
    $script:Cmd.ShouldProcess($target, $action)
}

function Write-Status($state, $installed, $latest, $msg) {
    if ($dry) { Write-Verbose "status.json not written (WhatIf): state=$state current=$installed latest=$latest"; return }
    [ordered]@{
        checked = (Get-Date).ToUniversalTime().ToString('o')
        state   = $state        # ok | updated | pinned | installed | error
        link    = $link
        current = $installed
        latest  = $latest
        message = $msg
    } | ConvertTo-Json | Set-Content -Path $status -Encoding UTF8
}

function Get-LinkTarget($path) {
    if (-not (Test-Path $path)) { return $null }
    $item = Get-Item -LiteralPath $path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return [string]($item.Target | Select-Object -First 1) }
    throw "$path exists but is not a symlink - please check manually."
}

function Format-Ver([version]$v) {
    '{0}.{1}.{2}.{3}' -f $v.Major, $v.Minor, [math]::Max($v.Build, 0), [math]::Max($v.Revision, 0)
}

# Installed version folders (real directories, no links), newest first
function Get-VersionDirs {
    if (-not (Test-Path $BaseDir)) { return }
    Get-ChildItem -LiteralPath $BaseDir -Directory |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        ForEach-Object {
            $v = $null
            if ([version]::TryParse($_.Name, [ref]$v) -and $v.Major -eq $Major) {
                [pscustomobject]@{ V = $v; Dir = $_; Locked = (Test-Path (Join-Path $_.FullName $lockName)) }
            }
        } | Sort-Object V -Descending
}

# All stable releases (no preview/draft) with major version $Major, newest first
function Get-Releases {
    $uri = 'https://api.github.com/repos/PowerShell/PowerShell/releases?per_page=100'
    Write-Verbose "GitHub query: $uri"
    $rels = Invoke-RestMethod -UseBasicParsing -Headers $ghHdr -Uri $uri
    $out = foreach ($r in $rels) {
        if ($r.prerelease -or $r.draft) { continue }
        $v = $null
        if (-not [version]::TryParse(($r.tag_name -replace '^v', ''), [ref]$v)) { continue }
        if ($v.Major -ne $Major) { continue }
        [pscustomobject]@{ Version = $v; Name = (Format-Ver $v); Release = $r }
    }
    $out = @($out | Sort-Object Version -Descending)
    Write-Verbose "Releases returned: $(@($rels).Count), stable $Major.x: $($out.Count), latest: $(if ($out) { $out[0].Name })"
    $out
}

function Get-Pin {
    $locked = @(Get-VersionDirs | Where-Object { $_.Locked })
    if ($locked.Count -gt 1) {
        throw "Multiple lock files found ($(@($locked | ForEach-Object { $_.Dir.Name }) -join ', ')) - run -Unpin and pin again."
    }
    if ($locked.Count -eq 0) { Write-Verbose 'Pin: none'; return $null }
    $p = $locked[0]
    Write-Verbose "Pin: $($p.Dir.FullName)"
    $txt = Get-Content -LiteralPath (Join-Path $p.Dir.FullName $lockName) -Raw -ErrorAction SilentlyContinue
    if ($txt -and $txt.Trim() -ne $p.Dir.Name) {
        Log "Lock content '$($txt.Trim())' does not match folder $($p.Dir.Name) - the folder takes precedence." 'WARN'
    }
    $p
}

function Test-Pwsh([string]$exe, [version]$expect) {
    if (-not (Test-Path $exe)) { throw "Smoke test: $exe is missing." }
    $outp = & $exe -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Smoke test failed (exit $LASTEXITCODE): $outp" }
    $reported = [string]($outp | Select-Object -Last 1)
    if ($reported -notlike ('{0}.{1}.{2}*' -f $expect.Major, $expect.Minor, [math]::Max($expect.Build, 0))) {
        throw "Smoke test: $exe reports '$reported', expected $expect"
    }
    Log "Smoke test ok: pwsh $reported"
}

function Set-Link([string]$to) {
    $from = Get-LinkTarget $link
    if ($from -eq $to) { Log "Link already points to $to."; return $false }
    if (-not (Approve $link "Point symlink to $to (currently: $from)")) { return $false }
    if ($from) {
        # rmdir removes only the link, never the contents of its target
        cmd.exe /c "rmdir `"$link`"" | Out-Null
        if (Test-Path $link) { throw "Could not remove old link $link." }
    }
    New-Item -ItemType SymbolicLink -Path $link -Target $to | Out-Null
    Log "Link switched: $link -> $to (previously: $from)" 'CHANGE'
    return $true
}

# Downloads/verifies/extracts a release (if needed) and runs the smoke test. Returns the folder.
function Install-Release($rel) {
    $verDir = Join-Path $BaseDir $rel.Name
    $exe    = Join-Path $verDir 'pwsh.exe'
    if ($Force -and (Test-Path $verDir)) {
        $active = Get-LinkTarget $link
        if ($verDir -eq $active -or (Test-Path (Join-Path $verDir $lockName))) {
            throw "-Force is not allowed on the active or pinned version ($verDir) - switch the link or run -Unpin first."
        }
    }
    if ($Force -or -not (Test-Path $exe)) {
        $tag     = $rel.Release.tag_name -replace '^v', ''
        $zipName = "PowerShell-$tag-win-x64.zip"
        $asset   = $rel.Release.assets | Where-Object { $_.name -eq $zipName } | Select-Object -First 1
        if (-not $asset) { throw "Asset $zipName is missing in release $($rel.Release.tag_name)." }

        # Expected checksum: prefer the GitHub digest, otherwise hashes.sha256 from the release
        $expected = $null
        if ($asset.PSObject.Properties['digest'] -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
            $expected = $Matches[1]
        } else {
            $hAsset = $rel.Release.assets | Where-Object { $_.name -eq 'hashes.sha256' } | Select-Object -First 1
            if ($hAsset) {
                $hTxt = (Invoke-WebRequest -UseBasicParsing -Headers @{ 'User-Agent' = 'pwsh-manager' } -Uri $hAsset.browser_download_url).Content
                if ($hTxt -is [byte[]]) { $hTxt = [Text.Encoding]::UTF8.GetString($hTxt) }
                $m = [regex]::Match($hTxt, '(?im)^([0-9a-f]{64})\s+\*?' + [regex]::Escape($zipName) + '\s*$')
                if ($m.Success) { $expected = $m.Groups[1].Value }
            }
        }
        if (-not $expected) { throw "No SHA256 checksum found for $zipName - aborting for security reasons." }
        Write-Verbose "Asset: $($asset.browser_download_url), expected SHA256: $expected"

        if (-not (Approve $verDir "Download $zipName ($([math]::Round($asset.size / 1MB, 1)) MB), verify and extract")) {
            return $null
        }
        # Download straight into RAM (byte[]) - the ZIP never touches the disk
        Log "Downloading $($asset.browser_download_url) ($([math]::Round($asset.size / 1MB, 1)) MB) into memory"
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'pwsh-manager')
        try { $bytes = $wc.DownloadData($asset.browser_download_url) } finally { $wc.Dispose() }
        Write-Verbose "Received $($bytes.Length) bytes"

        $sha = [Security.Cryptography.SHA256]::Create()
        try { $actual = -join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('X2') }) } finally { $sha.Dispose() }
        if ($actual -ne $expected.ToUpper()) {
            $bytes = $null
            throw "SHA256 mismatch: expected $expected, got $actual"
        }
        Log "SHA256 ok: $actual"

        # Extract from memory to a temp folder, then rename -> never a half-extracted version folder
        $tmpDir = "$verDir.tmp"
        if (Test-Path $tmpDir) { Remove-Item $tmpDir -Recurse -Force }
        if (Test-Path $verDir) { Remove-Item $verDir -Recurse -Force }   # only with -Force or a broken state
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $ms = New-Object System.IO.MemoryStream(, $bytes)
        try {
            $za = New-Object System.IO.Compression.ZipArchive($ms, [IO.Compression.ZipArchiveMode]::Read)
            try { [IO.Compression.ZipFileExtensions]::ExtractToDirectory($za, $tmpDir) } finally { $za.Dispose() }
        } finally { $ms.Dispose(); $bytes = $null; [GC]::Collect() }
        Rename-Item -Path $tmpDir -NewName (Split-Path $verDir -Leaf)
        Log "Extracted to $verDir"
    } else {
        Log "Version already present: $verDir"
    }
    Test-Pwsh $exe $rel.Version
    return $verDir
}

# Lock down the state folder: no inheritance from C:\ProgramData (where Users may create files);
# SYSTEM + Administrators full control, Users read/execute. SIDs keep it language-independent.
function Set-StateDirAcl {
    if (-not (Approve $StateDir 'Set permissions (inheritance off; SYSTEM/Administrators full, Users read)')) { return }
    $sys   = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $admin = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $users = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $inh   = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $prop  = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($admin)
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sys,   'FullControl',    $inh, $prop, $allow)))
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($admin, 'FullControl',    $inh, $prop, $allow)))
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($users, 'ReadAndExecute', $inh, $prop, $allow)))
    Set-Acl -LiteralPath $StateDir -AclObject $acl
    # Files/folders already inside: drop explicit ACEs and inherit from the locked-down folder
    Get-ChildItem -LiteralPath $StateDir -Recurse -Force | ForEach-Object {
        $a = Get-Acl -LiteralPath $_.FullName
        $a.SetAccessRuleProtection($false, $false)
        foreach ($r in @($a.Access | Where-Object { -not $_.IsInherited })) { [void]$a.RemoveAccessRuleSpecific($r) }
        Set-Acl -LiteralPath $_.FullName -AclObject $a
    }
    Log "Permissions set on $StateDir (inheritance off; SYSTEM/Administrators full, Users read)." 'CHANGE'
}

# Install this script into the state folder (the scheduled task always runs that copy)
function Install-Self {
    if (-not $PSCommandPath) { Log 'Script path unknown - cannot install the script copy.' 'WARN'; return }
    if ($PSCommandPath -eq $scriptDest) { Write-Verbose 'Running from the installed copy - nothing to copy.'; return }
    if ((Test-Path $scriptDest) -and
        ((Get-FileHash $scriptDest -Algorithm SHA256).Hash -eq (Get-FileHash $PSCommandPath -Algorithm SHA256).Hash)) {
        Log "Installed script copy is up to date: $scriptDest"
        return
    }
    if (Approve $scriptDest "Install script copy from $PSCommandPath") {
        Copy-Item -LiteralPath $PSCommandPath -Destination $scriptDest -Force
        Log "Script installed to $scriptDest." 'CHANGE'
    }
}

# Append the link folder to the machine PATH if missing (existing entries are left untouched).
# Edits the registry value directly and keeps its existing type (REG_SZ or REG_EXPAND_SZ) and
# unexpanded entries like %SystemRoot% ([Environment]::SetEnvironmentVariable would rewrite them).
function Add-PwshToPath {
    $keyPath = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($keyPath, $true)
    try {
        $raw   = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $parts = @($raw -split ';' | Where-Object { $_ })
        $hit = $parts | Where-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') -eq $link.TrimEnd('\') }
        if ($hit) { Log "Machine PATH already contains $link."; return }
        if (-not (Approve 'Machine PATH' "Append $link")) { return }
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        if ($key.GetValueNames() -contains 'Path') { $kind = $key.GetValueKind('Path') }
        Write-Verbose "Machine PATH value type: $kind (kept)"
        $key.SetValue('Path', (($parts + $link) -join ';'), $kind)
    } finally { $key.Close() }

    # Tell running applications (Explorer etc.) that the environment changed
    if (-not ('PwshMgr.Native' -as [type])) {
        Add-Type -Namespace PwshMgr -Name Native -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam,
    uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
    }
    $res = [UIntPtr]::Zero
    [void][PwshMgr.Native]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$res)
    Log "Added $link to the machine PATH (applies to new sessions)." 'CHANGE'

    $other = $parts | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) } |
        Where-Object { Test-Path (Join-Path $_ 'pwsh.exe') } | Select-Object -First 1
    if ($other) { Log "Note: $other\pwsh.exe comes earlier in PATH and takes precedence." 'WARN' }
}

# Keep the newest installed + $Keep older ones; pinned version and link target are always kept
# and do not count towards $Keep
function Invoke-Cleanup {
    $all = @(Get-VersionDirs)
    if ($all.Count -eq 0) { return }
    $newest = $all[0].Dir.FullName
    $active = Get-LinkTarget $link
    $cand = @($all | Where-Object { $_.Dir.FullName -ne $newest -and -not $_.Locked -and $_.Dir.FullName -ne $active })
    $old  = @($cand | Select-Object -Skip $Keep)
    Write-Verbose "Cleanup: installed=$(@($all | ForEach-Object { $_.Dir.Name }) -join ', ') | newest=$(Split-Path $newest -Leaf) | active=$(if ($active) { Split-Path $active -Leaf }) | pinned=$(@($all | Where-Object Locked | ForEach-Object { $_.Dir.Name }) -join ', ') | keep older=$(@($cand | Select-Object -First $Keep | ForEach-Object { $_.Dir.Name }) -join ', ') | delete=$(@($old | ForEach-Object { $_.Dir.Name }) -join ', ')"
    foreach ($o in $old) {
        $busy = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            try { $_.Path -and $_.Path.StartsWith($o.Dir.FullName + '\', [StringComparison]::OrdinalIgnoreCase) } catch { $false }
        }
        if ($busy) { Log "Keeping $($o.Dir.FullName) - still in use (PID $(@($busy.Id) -join ','))" 'WARN'; continue }
        if (-not (Approve $o.Dir.FullName 'Delete old version')) { continue }
        Remove-Item -LiteralPath $o.Dir.FullName -Recurse -Force
        Log "Removed old version: $($o.Dir.FullName)" 'CHANGE'
    }
}

# ===========================================================================================
# -List: no log, no changes
# ===========================================================================================
if ($List) {
    try {
        $active = $null; try { $active = Get-LinkTarget $link } catch {}
        $inst = @{}; foreach ($d in @(Get-VersionDirs)) { $inst[$d.Dir.Name] = $d }
        Get-Releases | ForEach-Object {
            $s = @()
            if ($inst.ContainsKey($_.Name)) {
                $s += 'installed'
                if ($inst[$_.Name].Dir.FullName -eq $active) { $s += 'active' }
                if ($inst[$_.Name].Locked) { $s += 'pinned' }
            }
            [pscustomobject]@{
                Version = $_.Name
                Tag     = $_.Release.tag_name
                Date    = ([datetime]$_.Release.published_at).ToString('yyyy-MM-dd')
                Status  = ($s -join ', ')
            }
        } | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
        exit 0
    } catch { Write-Output "Error: $($_.Exception.Message)"; exit 1 }
}

# ===========================================================================================
# All other commands: logging, single instance
# ===========================================================================================
$newStateDir = -not (Test-Path $StateDir)
if (-not $dry) {
    foreach ($d in @($StateDir, $logDir, $BaseDir)) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
}
if ($dry) { Write-Host '*** WhatIf: dry run - nothing is changed, no log or status is written ***' }

$mutex = New-Object System.Threading.Mutex($false, 'Global\pwsh-manager')
if (-not $mutex.WaitOne(0)) { Write-Output 'Already running - aborting.'; exit 0 }

$current = $null; $latestName = $null
try {
    $target = Get-LinkTarget $link
    if ($target) { $current = Split-Path $target -Leaf }
    Log "Start [$(if ($cmds) { $cmds -join ' ' } else { 'Update' })] (Major=$Major, User=$([Environment]::UserName), Link -> $target)"

    # A freshly created state folder is always locked down; -Setup re-applies the permissions
    if ($newStateDir -or $Setup) { Set-StateDirAcl }

    # --- -AutoUpdate ---------------------------------------------------------------------
    if ($null -ne $AutoUpdate) {
        $existing = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
        if ($AutoUpdate) {
            # The task runs the installed copy, never the caller's file (e.g. a clone in a user profile)
            Install-Self
            $at       = [datetime]::ParseExact($AutoUpdateTime, 'HH:mm', $null)
            $action   = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                          -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$scriptDest`""
            $trigger  = New-ScheduledTaskTrigger -Daily -At $at
            $princ    = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
                          -ExecutionTimeLimit (New-TimeSpan -Hours 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
            $verb = $(if ($existing) { 'Update' } else { 'Create' })
            if (Approve "$taskPath$taskName" "$verb scheduled task (daily at $AutoUpdateTime, SYSTEM)") {
                Register-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Action $action -Trigger $trigger `
                    -Principal $princ -Settings $settings -Force `
                    -Description 'Keeps PowerShell 7 (ZIP) under C:\Program Files\pwsh up to date. See C:\ProgramData\pwsh-manager.' | Out-Null
                Log "Scheduled task $taskPath$taskName $(if ($existing) { 'updated' } else { 'created' }) (daily at $AutoUpdateTime, SYSTEM)." 'CHANGE'
            }
        } else {
            if ($existing) {
                if (Approve "$taskPath$taskName" 'Remove scheduled task') {
                    Unregister-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Confirm:$false
                    Log "Scheduled task $taskPath$taskName removed." 'CHANGE'
                }
            } else {
                Log "Scheduled task $taskPath$taskName does not exist - nothing to do."
            }
        }
        exit 0
    }

    # --- -Pin / -Unpin -------------------------------------------------------------------
    if ($Pin) {
        if (-not $target) { throw "No link $link present - nothing to pin." }
        foreach ($l in @(Get-VersionDirs | Where-Object { $_.Locked -and $_.Dir.FullName -ne $target })) {
            $lf = Join-Path $l.Dir.FullName $lockName
            if (Approve $lf 'Remove old pin') {
                Remove-Item -LiteralPath $lf -Force
                Log "Removed old pin: $($l.Dir.FullName)" 'CHANGE'
            }
        }
        $lf = Join-Path $target $lockName
        if (Approve $lf "Pin version $current") {
            Set-Content -Path $lf -Value $current -Encoding ASCII
            Log "Pinned to $current" 'CHANGE'
            Write-Status 'pinned' $current $null "pinned to $current"
        }
        exit 0
    }
    if ($Unpin) {
        $locked = @(Get-VersionDirs | Where-Object { $_.Locked })
        if (-not $locked) { Log 'No pin present.' }
        foreach ($l in $locked) {
            $lf = Join-Path $l.Dir.FullName $lockName
            if (Approve $lf 'Remove pin') {
                Remove-Item -LiteralPath $lf -Force
                Log "Pin removed: $($l.Dir.FullName)" 'CHANGE'
            }
        }
        Write-Status 'ok' $current $null 'pin removed - next run updates again'
        exit 0
    }

    $pinInfo  = Get-Pin
    $releases = @(Get-Releases)
    if ($releases.Count -eq 0) { throw "No stable release with major version $Major found." }
    $latestName = $releases[0].Name

    # --- -Setup [-Version x] -------------------------------------------------------------
    if ($Setup) {
        if ($Version) {
            $want = $null
            if (-not [version]::TryParse($Version, [ref]$want)) { throw "Invalid version '$Version'." }
            $rel = $releases | Where-Object { $_.Name -eq (Format-Ver $want) } | Select-Object -First 1
            if (-not $rel) { throw "Version $Version not found among stable releases (see -List)." }
        } else {
            $rel = $releases[0]
        }
        if ($pinInfo -and $pinInfo.Dir.Name -ne $rel.Name) {
            throw "Pinned to $($pinInfo.Dir.Name) - -Setup for $($rel.Name) aborted. Run -Unpin first."
        }
        Install-Self
        $verDir = Install-Release $rel
        if ($verDir) {
            if ((Set-Link $verDir) -or ($target -eq $verDir)) { $current = $rel.Name }
        } else {
            Log "Install of $($rel.Name) skipped - link not changed." 'WARN'
        }
        if ($AddToPath) { Add-PwshToPath } else { Log 'PATH not changed (-AddToPath:$false).' }
        Invoke-Cleanup
        if ($rel.Name -ne $latestName -and -not $pinInfo) {
            Log "Note: $($rel.Name) is not the latest version - without -Pin the next auto-update run switches to $latestName." 'WARN'
        }
        Write-Status 'installed' $current $latestName "setup $($rel.Name)"
        Log "Done (setup $($rel.Name))."
        exit 0
    }

    # --- Update run (no parameters / scheduled task) -------------------------------------
    $verDir = Install-Release $releases[0]
    $state  = 'ok'
    if ($pinInfo) {
        $state = 'pinned'
        if (Set-Link $pinInfo.Dir.FullName) { Log 'Link did not point to the pinned version - corrected.' 'WARN'; $current = $pinInfo.Dir.Name }
        if ($verDir -and $latestName -ne $pinInfo.Dir.Name) { Log "Newer version staged: $verDir (active remains $($pinInfo.Dir.Name), pinned)." }
    } elseif (-not $verDir) {
        Log "Install of $latestName skipped - link not changed." 'WARN'
    } elseif (Set-Link $verDir) {
        $state = 'updated'
        $current = $latestName
    }
    Invoke-Cleanup

    Write-Status $state $current $latestName $(if ($pinInfo) { "pinned to $current" } else { 'ok' })
    Log "Done ($state)."
    exit 0
}
catch {
    Log $_.Exception.Message 'ERROR'
    try { Write-Status 'error' $current $latestName $_.Exception.Message } catch {}
    exit 1
}
finally {
    $mutex.ReleaseMutex() | Out-Null
    # Delete logs older than 30 days
    if (-not $dry) { Get-ChildItem $logDir -Filter 'pwsh-manager_*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) } | Remove-Item -Force -ErrorAction SilentlyContinue }
}
