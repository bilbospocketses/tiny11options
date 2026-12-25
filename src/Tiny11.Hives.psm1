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
# of the image reaches it through a short folder link (a junction) while it runs. Not through a
# drive letter from subst: takeown refuses one with "there is no support for ACLs".
#
# The link is %ProgramData%\t11-<8 hex digits>\l. Whoever can change a link decides what a delete
# that runs as administrator deletes, and users may write into what is created in %ProgramData%.
# So the link lies in a folder of its own that only Administrators and SYSTEM can change.
$script:ShortLinks = @{}     # the link -> the folder it leads to

function New-FolderLink {
    param([string]$Path, [string]$Target)
    New-Item -ItemType Junction -Path $Path -Target $Target -ErrorAction Stop | Out-Null
}

function New-AdminFolder {
    param([Parameter(Mandatory)][string]$Path)
    # Created with its final rights, so there is no moment in which others can change it.
    # Owner Administrators; full control for Administrators and SYSTEM; nothing inherited.
    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)')
    if ($PSVersionTable.PSVersion.Major -ge 6) { [System.IO.FileSystemAclExtensions]::CreateDirectory($security, $Path) | Out-Null }
    else { [System.IO.Directory]::CreateDirectory($Path, $security) | Out-Null }
}

function Test-AdminFolder {
    param([Parameter(Mandatory)][string]$Path)
    # Is this a real folder that New-AdminFolder made? Someone else cannot give a folder to the
    # Administrators group, so the owner tells ours from one that only has the same name.
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -isnot [System.IO.DirectoryInfo] -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
    # Not Get-Acl: Windows PowerShell can fail to load it when it inherits the module folder of
    # PowerShell 7 (PSModulePath), for example from a program started in a PowerShell 7 window.
    $parts = [System.Security.AccessControl.AccessControlSections]'Owner, Access'
    if ($PSVersionTable.PSVersion.Major -ge 6) { $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl($item, $parts) }
    else { $acl = $item.GetAccessControl($parts) }
    if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') { return $false }
    $others = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -notin 'S-1-5-32-544', 'S-1-5-18' })
    $others.Count -eq 0
}

function New-ShortLink {
    param([Parameter(Mandatory)][string]$Target, [Parameter(Mandatory)][string]$Leaf)
    # Returns a link of about 29 characters to $Target in which $Leaf can be seen, or throws.
    if (-not $env:ProgramData) { throw 'the variable ProgramData is not set' }
    $folder = Join-Path $env:ProgramData ('t11-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $link = Join-Path $folder 'l'
    if (Test-Path -LiteralPath $folder) { throw "'$folder' is already there" }
    New-AdminFolder -Path $folder
    if (-not (Test-AdminFolder -Path $folder)) {
        try { [System.IO.Directory]::Delete($folder) } catch { Write-Verbose "'$folder' stays: $($_.Exception.Message)" }     # not recursive
        throw "'$folder' does not have the owner and rights it was created with"
    }
    # Some versions of New-Item read [ ] in a target as a wildcard. What counts is whether the
    # link leads to the right folder.
    $reason = $null
    foreach ($text in @($Target, [WildcardPattern]::Escape($Target)) | Select-Object -Unique) {
        try { New-FolderLink -Path $link -Target $text } catch { if (-not $reason) { $reason = $_.Exception.Message } }
        if (Test-Path -LiteralPath (Join-Path $link $Leaf)) { return $link }
        Remove-FolderLink -Path $link
    }
    Remove-ShortLink -Link $link
    if (-not $reason) { $reason = "the link did not lead to '$Target'" }
    throw $reason
}

function Remove-FolderLink {
    param([Parameter(Mandatory)][string]$Path)
    # Removes the link itself and never what it leads to. A real folder is left alone.
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $item.Delete() }
}

function Remove-ShortLink {
    param([Parameter(Mandatory)][string]$Link)
    Remove-FolderLink -Path $Link
    # Not recursive: with anything still in it, this fails and deletes nothing.
    [System.IO.Directory]::Delete((Split-Path -Parent $Link))
}

function Use-Tiny11ShortPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][scriptblock]$Script)
    # Runs $Script with one argument: a short path of the file or folder $Path, which is a link
    # to the folder it is in and its own name. So no tool ever gets the link itself. When no
    # link can be made, $Script gets $Path as it is.
    $parent = Split-Path -Parent $Path
    $leaf = Split-Path -Leaf $Path
    $link = $null
    if ($parent -and (Test-Path -LiteralPath $Path)) {
        try { $link = New-ShortLink -Target $parent -Leaf $leaf }
        catch { Write-Warning "No short link to '$parent' could be made: $($_.Exception.Message.TrimEnd('.', ' ')). If a path in '$Path' has 260 characters or more, this step can fail; a scratch folder with a shorter path, C:\build for example, avoids that." }
    }
    if (-not $link) { return (& $Script $Path) }

    $script:ShortLinks[$link] = $parent.TrimEnd('\')
    try { & $Script (Join-Path $link $leaf) }
    catch {
        if (-not $_.Exception.Message.Contains($link)) { throw }
        throw (Get-Tiny11RealPath -Text $_.Exception.Message)
    }
    finally {
        $script:ShortLinks.Remove($link)
        try { Remove-ShortLink -Link $link } catch { Write-Warning "The folder link '$link' could not be removed: $($_.Exception.Message)" }
    }
}

function Get-Tiny11RealPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    # Puts the real folder back where a short path of Use-Tiny11ShortPath stands in a message.
    foreach ($link in @($script:ShortLinks.Keys)) { $Text = $Text.Replace($link, $script:ShortLinks[$link]) }
    $Text
}

function Test-WorkFolderTarget {
    param([string]$Target)
    # Does this lead into a folder of ours, or to the scratch folder around one? Ours have a
    # marker file beside them (see src/Tiny11.Wim.psm1).
    if (-not $Target) { return $false }
    if (Get-ChildItem -LiteralPath $Target -Filter '*.tiny11' -File -Force -ErrorAction SilentlyContinue) { return $true }
    for ($folder = $Target; $folder; $folder = Split-Path -Parent $folder) {
        if (Test-Path -LiteralPath "$folder.tiny11" -PathType Leaf) { return $true }
    }
    $false
}

function Remove-Tiny11ShortLink {
    [CmdletBinding()] param()
    # Removes the links that a killed build left. Only while the build lock is held, because a
    # running build needs its own; and only what is certainly ours: a link in a folder that
    # New-AdminFolder made, leading into a work folder.
    if (-not $env:ProgramData) { return }
    foreach ($folder in Get-ChildItem -LiteralPath $env:ProgramData -Filter 't11-*' -Directory -Force -ErrorAction SilentlyContinue) {
        if ($folder.Name -notmatch '^t11-[0-9a-f]{8}$' -or -not (Test-AdminFolder -Path $folder.FullName)) { continue }
        $link = Get-Item -LiteralPath (Join-Path $folder.FullName 'l') -Force -ErrorAction SilentlyContinue
        if (-not $link -or -not ($link.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { continue }
        if (-not (Test-WorkFolderTarget -Target (@($link.Target)[0] -replace '^\\\?\?\\', ''))) { continue }
        try { Remove-ShortLink -Link $link.FullName } catch { Write-Warning "The folder link '$($link.FullName)' could not be removed: $($_.Exception.Message)" }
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

Export-ModuleMember -Function Resolve-Tiny11HivePath, Get-Tiny11HiveMountKey, Get-Tiny11RegExePath, Get-Tiny11DismExePath, Invoke-Tiny11HostTool, Use-Tiny11ShortPath, Get-Tiny11RealPath, Remove-Tiny11ShortLink, Get-Tiny11TakeownYes, Enter-Tiny11BuildLock, Exit-Tiny11BuildLock, Test-Tiny11LegacyQuoting, ConvertTo-Tiny11RegData, ConvertTo-Tiny11MarkerJson, Invoke-RegCommand, Invoke-Tiny11RegExe, Test-Tiny11HiveLoaded, Get-Tiny11RegValueNames, Mount-Tiny11Hive, Dismount-Tiny11Hive, Mount-Tiny11AllHives, Dismount-Tiny11AllHives, Clear-Tiny11StaleHives
