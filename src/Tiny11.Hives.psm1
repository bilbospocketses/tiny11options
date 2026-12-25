Set-StrictMode -Version Latest

$HiveMap = @{
    'COMPONENTS' = 'Windows\System32\config\COMPONENTS'
    'DEFAULT'    = 'Windows\System32\config\default'
    'NTUSER'     = 'Users\Default\ntuser.dat'
    'SOFTWARE'   = 'Windows\System32\config\SOFTWARE'
    'SYSTEM'     = 'Windows\System32\config\SYSTEM'
}

function Resolve-Tiny11HivePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Hive, [Parameter(Mandatory)][string]$ScratchDir)
    if (-not $HiveMap.ContainsKey($Hive)) {
        throw "Unknown hive: $Hive (expected one of $($HiveMap.Keys -join ', '))"
    }
    Join-Path $ScratchDir $HiveMap[$Hive]
}

function Get-Tiny11HiveMountKey {
    param([Parameter(Mandatory)][string]$Hive)
    "HKLM\z$Hive"
}

function Get-Tiny11RegExePath {
    # Absolute path to the OS reg.exe rather than PATH resolution. reg.exe is an
    # OS-intrinsic servicing tool (it can't be vendored into the app -- it must be the
    # host's, to operate on the loaded offline hive), so the local-dependency rule is
    # satisfied by pinning the absolute OS path; this also blocks a PATH-hijacked reg.exe.
    # ($env:SystemRoot is the OS root, not a tool-locator env var like %ADB%/$FFMPEG.)
    Join-Path $env:SystemRoot 'System32\reg.exe'
}

function Get-Tiny11DismExePath {
    # Absolute path to the OS (inbox) dism.exe -- same local-deps rationale as
    # Get-Tiny11RegExePath. The build has always used the inbox dism (System32), not the
    # ADK copy; pinning the absolute path keeps that and blocks a PATH-hijacked dism.exe.
    Join-Path $env:SystemRoot 'System32\dism.exe'
}

function Invoke-Tiny11HostTool {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [string[]]$Arguments = @())
    # Runs an OS tool of the build PC by its absolute System32 path and returns its exit code
    # and its output lines (stdout and stderr). Callers decide what a non-zero exit means.
    # Continue: under Stop, Windows PowerShell 5.1 turns the first stderr line of a
    # redirected native command into an exception, and the exit code would be lost.
    $ErrorActionPreference = 'Continue'
    try {
        $out  = & (Join-Path $env:SystemRoot "System32\$Name") @Arguments 2>&1
        $exit = $LASTEXITCODE
    } catch {
        throw "$Name could not be started: $($_.Exception.Message)"
    }
    [pscustomobject]@{ ExitCode = $exit; Output = @($out | ForEach-Object { "$_" }) }
}

# ---------- Short paths ----------
# Windows PowerShell 5.1, takeown and icacls refuse paths of 260 characters and more, unless the
# PC has long paths switched on. A Windows image alone has paths of over 250, and WinSxS under
# the default scratch folder reaches about 300. So a step that walks or deletes a deep folder
# of the image calls it by a drive letter (subst) while it runs.
$script:ShortDrives = @{}     # 'Z:\' -> the folder it stands for, with a backslash at the end

function Use-Tiny11ShortPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][scriptblock]$Script)
    # Runs $Script with one argument: a short path of the file or folder $Path, "Z:\<its name>".
    # It gets $Path itself when there is no drive letter to be had; short scratch paths work then.
    $parent = Split-Path -Parent $Path
    $drive = $null
    if ($parent -and (Test-Path -LiteralPath $parent -PathType Container)) {
        $taken = @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) }) + @((Get-PSDrive -PSProvider FileSystem).Name)
        $free = @([char[]](90..71) | Where-Object { "$_" -notin $taken } | Select-Object -First 3)     # Z down to G
        foreach ($letter in $free) {
            try { $made = Invoke-Tiny11HostTool -Name 'subst.exe' -Arguments @("${letter}:", $parent) } catch { break }
            if ($made.ExitCode -ne 0) { continue }
            if (Test-Path -LiteralPath "${letter}:\") { $drive = "${letter}:\"; break }
            $null = Invoke-Tiny11HostTool -Name 'subst.exe' -Arguments @("${letter}:", '/D')
        }
    }
    if (-not $drive) {
        if ($parent) { Write-Warning "There is no free drive letter to shorten the paths in '$Path' with. If one of them has 260 characters or more, this step can fail; a scratch folder with a shorter path, C:\build for example, avoids that." }
        return (& $Script $Path)
    }

    $script:ShortDrives[$drive] = $parent.TrimEnd('\') + '\'
    try { & $Script ($drive + (Split-Path -Leaf $Path)) }
    catch {
        if (-not $_.Exception.Message.Contains($drive)) { throw }
        throw (Get-Tiny11RealPath -Text $_.Exception.Message)
    }
    finally {
        $script:ShortDrives.Remove($drive)
        $removed = Invoke-Tiny11HostTool -Name 'subst.exe' -Arguments @($drive.TrimEnd('\'), '/D')
        if ($removed.ExitCode -ne 0) { Write-Warning "The drive letter $drive stands for '$parent' until you sign out: $($removed.Output | Select-Object -Last 1)" }
    }
}

function Get-Tiny11RealPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    # Puts the real folder back where a short path of Use-Tiny11ShortPath stands in a message.
    foreach ($drive in @($script:ShortDrives.Keys)) { $Text = $Text.Replace($drive, $script:ShortDrives[$drive]) }
    $Text
}

function Remove-Tiny11ShortPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Under)
    # Removes the drive letters that a killed build left for folders inside the work folder
    # $Under. Without this they stay until the user signs out, which does no harm.
    try { $list = Invoke-Tiny11HostTool -Name 'subst.exe' } catch { return }
    $folder = $Under.TrimEnd('\')
    foreach ($line in $list.Output) {
        if ($line -notmatch '^([A-Z]:)\\: => (.+)$') { continue }
        $drive, $target = $Matches[1], $Matches[2].TrimEnd('\')
        if ($target -eq $folder -or $target.StartsWith("$folder\", [StringComparison]::OrdinalIgnoreCase)) {
            $null = Invoke-Tiny11HostTool -Name 'subst.exe' -Arguments @($drive, '/D')
        }
    }
}

$script:Tiny11TakeownYes = $null

function Get-Tiny11TakeownYes {
    [CmdletBinding()] param()
    # `takeown /R` needs an answer for folders it cannot list, and only accepts the letter of
    # the Windows display language: Y in English, J in German, S in Spanish. choice.exe shows
    # the same letters in its default prompt, "[Y,N]?".
    if (-not $script:Tiny11TakeownYes) {
        $prompt = ''
        try { $prompt = (Invoke-Tiny11HostTool -Name 'cmd.exe' -Arguments @('/d', '/c', "$env:SystemRoot\System32\choice.exe <nul 2>nul")).Output -join ' ' } catch { $prompt = '' }
        $script:Tiny11TakeownYes = if ($prompt -match '\[(\w),') { $Matches[1] } else { 'Y' }
    }
    $script:Tiny11TakeownYes
}

function Enter-Tiny11BuildLock {
    [CmdletBinding()]
    param(
        [string]$Name = 'Global\tiny11options-build',
        [int]$WaitSeconds = 0
    )
    # One build at a time on this PC, whatever the user, the pipeline or the scratch folder:
    # the hive names (HKLM\zSOFTWARE ...) are machine-wide, so a second build would unload
    # the hives of the first. Returns the lock for Exit-Tiny11BuildLock. Windows releases it
    # by itself when the process that holds it ends.
    $mutex = $null
    $owned = $false
    try {
        $mutex = New-Object System.Threading.Mutex($false, $Name)
        $owned = $mutex.WaitOne([TimeSpan]::FromSeconds($WaitSeconds))
    }
    catch [System.Threading.AbandonedMutexException] { $owned = $true }     # its owner died; it is ours now
    catch [System.UnauthorizedAccessException]       { $owned = $false }    # another account holds it
    if (-not $owned) {
        if ($mutex) { $mutex.Dispose() }
        throw 'Another tiny11options build is already running on this PC. Wait until it has finished, or cancel it, and then try again.'
    }
    $mutex
}

function Exit-Tiny11BuildLock {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()]$Lock)
    # Runs in finally blocks, so it never throws. A lock that is not released here is released
    # by Windows when the process ends.
    if (-not $Lock) { return }
    try { $Lock.ReleaseMutex() } catch { Write-Warning "The build lock could not be released: $($_.Exception.Message)" }
    $Lock.Dispose()
}

function Test-Tiny11LegacyQuoting {
    [CmdletBinding()] param()
    # Does this PowerShell pass a double quote inside a native argument on without escaping it?
    # Windows PowerShell 5.1 and pwsh before 7.3 do; later versions escape it themselves,
    # unless they are set to the old behavior.
    if ($PSVersionTable.PSVersion -lt [version]'7.3') { return $true }
    (Get-Variable -Name PSNativeCommandArgumentPassing -ValueOnly -ErrorAction SilentlyContinue) -eq 'Legacy'
}

function ConvertTo-Tiny11RegData {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][AllowNull()]$Value)
    # A value for `reg add /d` that arrives as it is. Without the escape, 5.1 would store
    # {"pinnedList": [{}]} as {pinnedList: [{}]}; with it, pwsh 7.3+ would store \" for ".
    $text = [string]$Value
    if (Test-Tiny11LegacyQuoting) { $text -replace '"', '\"' } else { $text }
}

function ConvertTo-Tiny11MarkerJson {
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)] $InputObject)
    # One marker as one line of JSON, for a script whose output the launcher reads. ASCII only,
    # every other character as \uXXXX: the script and the launcher can be on different code
    # pages, and a path with an accent in it would arrive damaged.
    $json = ConvertTo-Json -InputObject $InputObject -Compress -Depth 10
    [regex]::Replace($json, '[^\x20-\x7E]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}

function Invoke-RegCommand {
    param([Parameter(ValueFromRemainingArguments)][string[]]$RegArgs)
    $ErrorActionPreference = 'Continue'   # see Invoke-Tiny11HostTool
    $captured = (& (Get-Tiny11RegExePath) @RegArgs) 2>&1
    if ($LASTEXITCODE -ne 0) { throw "reg.exe failed (exit $LASTEXITCODE): $($RegArgs -join ' ')`n$captured" }
}

function Invoke-Tiny11RegExe {
    [CmdletBinding()]
    param([Parameter(ValueFromRemainingArguments)][string[]]$RegArgs)
    # Run the OS reg.exe (absolute path, child process) and return its exit code + stdout.
    # A child process closes its handles on exit, so -- unlike the .NET registry provider --
    # it never leaves an in-process hive handle that would lock Dismount-WindowsImage -Save.
    # Returning a structured result keeps callers off the ambient $LASTEXITCODE.
    $ErrorActionPreference = 'Continue'   # see Invoke-Tiny11HostTool
    $out = & (Get-Tiny11RegExePath) @RegArgs 2>$null
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($out) }
}

function Test-Tiny11HiveLoaded {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Hive)
    # Is HKLM\z<Hive> currently loaded? Checked via reg.exe (a child process; no in-process
    # handle), NOT `Test-Path` on the provider drive, which opens a .NET RegistryKey handle
    # that survives `reg unload` and locks the mount at Dismount-WindowsImage -Save.
    # `reg query` against a loaded hive root returns exit 0; an unloaded key returns non-zero.
    (Invoke-Tiny11RegExe 'query' (Get-Tiny11HiveMountKey -Hive $Hive)).ExitCode -eq 0
}

function Get-Tiny11RegValueNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Key,                 # native reg.exe form, e.g. HKLM\zNTUSER\<subkey>
        [Parameter()][string]$NamePattern = '*'
    )
    # Enumerate value names under $Key via reg.exe -- NEVER the .NET registry provider.
    # Get-Item / Get-ItemProperty / Test-Path on an offline-hive provider path cache an
    # in-process RegistryKey handle that keeps the hive's backing file (inside the mount)
    # open after `reg unload`, so Dismount-WindowsImage -Save fails "being used by another
    # process". reg.exe is a child process (handle closed on exit -- deterministic): the
    # reg.exe-only pattern of upstream tiny11builder and Microsoft's offline-servicing docs.
    # `reg query` exits non-zero when the key is absent -> return no names (legitimate no-op).
    $res = Invoke-Tiny11RegExe 'query' $Key
    if ($res.ExitCode -ne 0) { return @() }
    $names = foreach ($line in $res.Output) {
        # reg query value rows: 4-space indent, value NAME, 4-space gap, REG_<type>, gap, data.
        # Anchor on the 4-space + REG_<type> column (value names may themselves contain spaces).
        if ($line -match '^\s{4}(.+?)\s{4}REG_[A-Z_]+\b') { $Matches[1] }
    }
    @($names | Where-Object { $_ -like $NamePattern })
}

function Mount-Tiny11Hive {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Hive, [Parameter(Mandatory)][string]$ScratchDir)
    $path = Resolve-Tiny11HivePath -Hive $Hive -ScratchDir $ScratchDir
    Invoke-RegCommand 'load' (Get-Tiny11HiveMountKey -Hive $Hive) $path
}

function Dismount-Tiny11Hive {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Hive)
    Invoke-RegCommand 'unload' (Get-Tiny11HiveMountKey -Hive $Hive)
}

function Mount-Tiny11AllHives {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ScratchDir)
    foreach ($h in $HiveMap.Keys) { Mount-Tiny11Hive -Hive $h -ScratchDir $ScratchDir }
}

function Dismount-Tiny11AllHives {
    [CmdletBinding()] param()
    # Only what is loaded: a build can stop between two loads, and `reg unload` of a hive
    # that is not there is an error.
    foreach ($h in $HiveMap.Keys) {
        if (-not (Test-Tiny11HiveLoaded -Hive $h)) { continue }
        try { Dismount-Tiny11Hive -Hive $h } catch { Write-Warning "Failed to unload hive ${h}: $_" }
    }
}

function Clear-Tiny11StaleHives {
    [CmdletBinding()] param()
    # v1.0.26: recover from a prior build that exited with hives still loaded. A stranded
    # HKLM\z<Hive> makes the next build's `reg load` fail with "Access is denied", bricking
    # every subsequent build until manual cleanup. Best-effort + never throws: unload any
    # z-key currently present, ignoring per-hive failures (e.g. a hive genuinely in use).
    # Detection is via reg.exe (Test-Tiny11HiveLoaded), never the provider -- a stranded
    # hive is exactly the case where a Test-Path probe would open a fresh in-process handle.
    $ErrorActionPreference = 'Continue'
    foreach ($h in $HiveMap.Keys) {
        if (Test-Tiny11HiveLoaded -Hive $h) {
            try { Dismount-Tiny11Hive -Hive $h } catch { Write-Warning "Stale-hive recovery: could not unload HKLM\z${h}: $_" }
        }
    }
}

Export-ModuleMember -Function Resolve-Tiny11HivePath, Get-Tiny11HiveMountKey, Get-Tiny11RegExePath, Get-Tiny11DismExePath, Invoke-Tiny11HostTool, Use-Tiny11ShortPath, Get-Tiny11RealPath, Remove-Tiny11ShortPath, Get-Tiny11TakeownYes, Enter-Tiny11BuildLock, Exit-Tiny11BuildLock, Test-Tiny11LegacyQuoting, ConvertTo-Tiny11RegData, ConvertTo-Tiny11MarkerJson, Invoke-RegCommand, Invoke-Tiny11RegExe, Test-Tiny11HiveLoaded, Get-Tiny11RegValueNames, Mount-Tiny11Hive, Dismount-Tiny11Hive, Mount-Tiny11AllHives, Dismount-Tiny11AllHives, Clear-Tiny11StaleHives
