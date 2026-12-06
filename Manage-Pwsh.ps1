<#
.SYNOPSIS
    Installs and updates PowerShell 7 (ZIP package) system-wide.
    Runs on Windows PowerShell 5.1; the scheduled auto-update runs as SYSTEM.

.DESCRIPTION
    Background: Starting with PowerShell 7.7 there is no MSI package anymore. The MSIX package is
    registered per user only and cannot be used by SYSTEM. Veeam B&R 13.x requires pwsh >= 7.6.

    Layout:  C:\Program Files\pwsh\<a.b.c.d>\        one folder per version
             C:\Program Files\pwsh\7  -> symlink     points to the active version
             C:\ProgramData\pwsh-manager\            script (for the task), logs, status.json

    COMMANDS (one per call; every command requires admin rights - the script aborts
              immediately with a warning when not elevated)

      (no parameters)           Update run - this is what the scheduled task does:
                                1. determine the latest stable 7.x release (no preview/draft)
                                2. if new: download win-x64.zip, verify SHA256, extract
                                3. smoke test (pwsh.exe starts and reports the expected version)
                                4. point the symlink to the latest version   (skipped when pinned)
                                5. clean up

      -List                     list available stable versions (with status
                                installed / active / pinned)

      -Setup                    initial setup: install the latest version and point the link to it.
      -Setup -Version 7.6.10    install a specific version and point the link to it.
                                Note: without -Pin, the next auto-update run switches back to the
                                latest version.
                                If a different version is pinned, -Setup aborts (run -Unpin first).

      -Pin                      pin the active version (link target):
                                creates 'pwsh-manager.lock' (content: version number) in its folder.
      -Unpin                    remove the lock file(s).

      -AutoUpdate:$true         create the scheduled task '\pwsh-manager' (SYSTEM, daily at
                                -AutoUpdateTime). Copies this script to
                                C:\ProgramData\pwsh-manager\Manage-Pwsh.ps1 for that purpose.
                                If the task already exists, it is updated without error.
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
    Status: 2026-12-06 - draft, test before deploying to FES-HOST.
    ASCII only, so that PS 5.1 reads the file correctly without a BOM.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]         $List,
    [switch]         $Setup,
    [string]         $Version,                       # only with -Setup, e.g. 7.6.10 or 7.6.10.0
    [switch]         $Pin,
    [switch]         $Unpin,
    [Nullable[bool]] $AutoUpdate,                    # -AutoUpdate:$true / -AutoUpdate:$false
    [string]         $AutoUpdateTime = '04:23',      # time of day for the daily task (HH:mm)
    [int]            $Major          = 7,
    [string]         $BaseDir        = 'C:\Program Files\pwsh',
    [string]         $StateDir       = 'C:\ProgramData\pwsh-manager',
    [int]            $Keep           = 2,            # older versions kept besides the latest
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
$cmds = @()
if ($List)                 { $cmds += '-List' }
if ($Setup)                { $cmds += '-Setup' }
if ($Pin)                  { $cmds += '-Pin' }
if ($Unpin)                { $cmds += '-Unpin' }
if ($null -ne $AutoUpdate) { $cmds += '-AutoUpdate' }
if ($cmds.Count -gt 1) { Write-Output "Error: only one command per call allowed ($($cmds -join ', '))."; exit 1 }
if ($Version -and -not $Setup) { Write-Output 'Error: -Version can only be used together with -Setup.'; exit 1 }

$lockName   = 'pwsh-manager.lock'
$taskName   = 'pwsh-manager'
$taskPath   = '\'
$logDir     = Join-Path $StateDir 'log'
$dlDir      = Join-Path $StateDir 'download'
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
        $zip = Join-Path $dlDir $zipName
        Log "Downloading $($asset.browser_download_url) ($([math]::Round($asset.size / 1MB, 1)) MB)"
        Invoke-WebRequest -UseBasicParsing -Headers @{ 'User-Agent' = 'pwsh-manager' } -Uri $asset.browser_download_url -OutFile $zip

        $actual = (Get-FileHash -Path $zip -Algorithm SHA256).Hash
        if ($actual -ne $expected.ToUpper()) {
            Remove-Item $zip -Force
            throw "SHA256 mismatch: expected $expected, got $actual"
        }
        Log "SHA256 ok: $actual"

        # Extract to a temp folder, then rename -> never a half-extracted version folder
        $tmpDir = "$verDir.tmp"
        if (Test-Path $tmpDir) { Remove-Item $tmpDir -Recurse -Force }
        if (Test-Path $verDir) { Remove-Item $verDir -Recurse -Force }   # only with -Force or a broken state
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmpDir)
        Rename-Item -Path $tmpDir -NewName (Split-Path $verDir -Leaf)
        Remove-Item $zip -Force
        Log "Extracted to $verDir"
    } else {
        Log "Version already present: $verDir"
    }
    Test-Pwsh $exe $rel.Version
    return $verDir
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
if (-not $dry) {
    foreach ($d in @($StateDir, $logDir, $dlDir, $BaseDir)) {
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

    # --- -AutoUpdate ---------------------------------------------------------------------
    if ($null -ne $AutoUpdate) {
        $existing = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
        if ($AutoUpdate) {
            # Copy the script to a fixed location so the task does not depend on Downloads/profiles
            if ($PSCommandPath -and ($PSCommandPath -ne $scriptDest)) {
                if (Approve $scriptDest "Copy script from $PSCommandPath") {
                    Copy-Item -LiteralPath $PSCommandPath -Destination $scriptDest -Force
                    Log "Script copied to $scriptDest." 'CHANGE'
                }
            }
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
        $verDir = Install-Release $rel
        if ($verDir) {
            if ((Set-Link $verDir) -or ($target -eq $verDir)) { $current = $rel.Name }
        } else {
            Log "Install of $($rel.Name) skipped - link not changed." 'WARN'
        }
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
