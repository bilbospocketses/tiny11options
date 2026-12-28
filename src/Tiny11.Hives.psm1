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

# ---------- Paths inside a mounted image ----------

function Assert-Tiny11InsideImage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ImageRoot, [Parameter(Mandatory)][string]$Path, [switch]$IncludeTarget)
    # Throws when a folder between the root of the mounted image and $Path is a link. Links in an
    # image have absolute targets, and on the build PC those are its own folders: with a link at
    # "Program Files (x86)\Microsoft", deleting ...\Microsoft\Edge deletes Edge from this PC. The
    # tools' own switches do not help, because they only look at $Path and what is below it. So
    # this comes first, on the real path, before a short path leads around the folders above.
    #
    # A link at $Path itself is the caller's: a step that deletes removes the link. A step that
    # writes or loads the file goes through it, and passes -IncludeTarget.
    $separator = [System.IO.Path]::DirectorySeparatorChar
    $root = [System.IO.Path]::GetFullPath($ImageRoot.Replace([char]'\', $separator)).TrimEnd('\', '/')
    $full = [System.IO.Path]::GetFullPath($Path.Replace([char]'\', $separator))
    if (-not $full.StartsWith("$root$separator", [StringComparison]::OrdinalIgnoreCase)) { throw "'$Path' is not inside the image at '$ImageRoot', so it was left alone." }
    $names = $full.Substring($root.Length).Split([char[]]'\/', [StringSplitOptions]::RemoveEmptyEntries)
    $at = $root
    for ($i = 0; $i -lt $names.Count; $i++) {
        if ($i -eq $names.Count - 1 -and -not $IncludeTarget) { return }
        $at = "$at$separator$($names[$i])"
        try { $item = Get-Item -LiteralPath $at -Force -ErrorAction Stop }
        catch { if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { return }; throw }     # not there, so nothing below it either
        if ($null -eq $item) {
            # Windows PowerShell 5.1 can give nothing and no error for a path that is not there, seen
            # with [ ] in a folder above it. Only when Windows says so too is it taken as not there.
            try { $null = [System.IO.File]::GetAttributes($at) }
            catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { return }
            throw "'$at' in the image cannot be read, so it could be a link to a folder of this PC. Nothing was done there."
        }
        # By the kind of link and not by the attribute: other files and folders can have that too.
        if ($item.LinkType -in 'Junction', 'SymbolicLink') {
            throw "'$at' in the image is a link to '$(Get-LinkTarget -Item $item)'. On this PC that is not a part of the image, so nothing behind it was touched. The source is not a plain Windows image."
        }
    }
}

function Get-LinkTarget {
    param([Parameter(Mandatory)] $Item)
    # Where a link leads. Windows PowerShell gives a collection and PowerShell 7 a text, and the
    # target of a junction can be in the raw form \??\C:\...
    "$(@($Item.Target)[0])" -replace '^\\(\?\?|\\\?)\\', ''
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
    # Administrators group, so the owner tells ours from one that only has the same name. One
    # whose rights cannot be read is not ours either.
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -isnot [System.IO.DirectoryInfo] -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
    # Not Get-Acl: Windows PowerShell can fail to load it when it inherits the module folder of
    # PowerShell 7 (PSModulePath), for example from a program started in a PowerShell 7 window.
    $parts = [System.Security.AccessControl.AccessControlSections]'Owner, Access'
    try { $acl = Get-FolderAcl -Item $item -Parts $parts } catch { return $false }
    if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') { return $false }
    $others = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -notin 'S-1-5-32-544', 'S-1-5-18' })
    $others.Count -eq 0
}

function Get-FolderAcl {
    param($Item, [System.Security.AccessControl.AccessControlSections]$Parts)
    if ($PSVersionTable.PSVersion.Major -ge 6) { [System.IO.FileSystemAclExtensions]::GetAccessControl($Item, $Parts) }
    else { $Item.GetAccessControl($Parts) }
}

function Test-SameFolder {
    param([string]$One, [string]$Other)
    # GetFullPath first, and the end trimmed only after it: "C:" without its backslash is the
    # current folder of that drive.
    if (-not $One -or -not $Other) { return $false }
    $full = @(foreach ($path in $One, $Other) { [System.IO.Path]::GetFullPath($path).TrimEnd('\', '/') })
    $full[0] -ieq $full[1]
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
    # Some versions of New-Item read [ ] in a target as a wildcard, and then the link to
    # "work[1]" can lead to "work1", which may well have a folder $Leaf too. So what counts is
    # where the link leads.
    $reason = $null
    foreach ($text in @($Target, [WildcardPattern]::Escape($Target)) | Select-Object -Unique) {
        try { New-FolderLink -Path $link -Target $text } catch { if (-not $reason) { $reason = $_.Exception.Message } }
        $made = Get-Item -LiteralPath $link -Force -ErrorAction SilentlyContinue
        if ($made) {
            $leadsTo = Get-LinkTarget -Item $made
            if ((Test-SameFolder $leadsTo $Target) -and (Test-Path -LiteralPath (Join-Path $link $Leaf))) { return $link }
            if (-not $reason) { $reason = "the link leads to '$leadsTo' and not to '$Target'" }
        }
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
        if (-not (Test-WorkFolderTarget -Target (Get-LinkTarget -Item $link))) { continue }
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

# ---------- What a build script needs from the PowerShell that runs it ----------

function Test-PwshFromPwsh {
    # PowerShell 7 started by PowerShell 7? When Windows does not say who started it: no.
    if ($PSVersionTable.PSEdition -ne 'Core') { return $false }
    try {
        $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop).ParentProcessId
        (Get-Process -Id $parentId -ErrorAction Stop).ProcessName -eq 'pwsh'
    } catch { $false }
}

function Test-Administrator {
    $principal = New-Object System.Security.Principal.WindowsPrincipal ([System.Security.Principal.WindowsIdentity]::GetCurrent())
    $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Tiny11NotPwshFromPwsh {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Script)
    # ISOs from this combination failed Setup's product-key validation on Windows 11 25H2, every time.
    # Why is not known: the output has the same content as that of builds that work. Found with
    # Standard builds, not tried with Core.
    if (-not (Test-PwshFromPwsh)) { return }
    throw @"
pwsh-from-pwsh invocation is not supported. This combination has produced ISOs that fail
Setup product-key validation on Windows 11 25H2 (mechanism unknown; build output is
content-identical to working invocations).

Workarounds:
  1. Run from cmd.exe:               cmd /c pwsh -ExecutionPolicy Bypass -NoProfile -File $Script [args]
  2. Run from Windows PowerShell:    powershell -ExecutionPolicy Bypass -NoProfile -File $Script [args]
  3. Run via $Script directly from a cmd.exe or PowerShell 5.1 console.
  4. Use tiny11options.exe, which is not affected.
"@
}

function Assert-Tiny11BuildSession {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Script)
    # For the scripts that the launcher starts, as administrator and in Windows PowerShell. Someone
    # who runs one by hand would get an unclear error from DISM without the rights.
    Assert-Tiny11NotPwshFromPwsh -Script $Script
    if (-not (Test-Administrator)) { throw "$Script needs administrator rights. Open Windows PowerShell with 'Run as administrator' and start it there." }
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
    $problem = $null
    try { $Lock.ReleaseMutex() } catch { $problem = $_.Exception.Message }
    $Lock.Dispose()
    # Last: on Ctrl+C, output can end the block that calls this.
    if ($problem) { Write-Warning "The build lock could not be released: $problem" }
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
    # Through a link at Users\Default, the edits would go to the profile of this PC.
    Assert-Tiny11InsideImage -ImageRoot $ScratchDir -Path $path -IncludeTarget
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

function Dismount-LoadedHive {
    param([Parameter(Mandatory)][string]$Hive)
    # Unloads one hive when it is loaded, and returns what went wrong, or nothing. Never throws,
    # because the other hives have to go as well. Three tries: a virus scanner or the search
    # indexer can have the file open for a moment, and one hive left loaded keeps DISM from
    # unmounting the image.
    $problem = $null
    foreach ($wait in 0, 1, 2) {
        if ($wait) { Start-Sleep -Seconds $wait }
        try {
            if (-not (Test-Tiny11HiveLoaded -Hive $Hive)) { return }
            Dismount-Tiny11Hive -Hive $Hive
            return
        } catch { $problem = $_.Exception.Message }
    }
    $problem
}

function Dismount-Tiny11AllHives {
    [CmdletBinding()] param()
    # Only what is loaded: a build can stop between two loads, and `reg unload` of a hive
    # that is not there is an error. The warnings come after the last hive: this runs in finally
    # blocks, and on Ctrl+C the first output can end the block.
    $problems = @(foreach ($h in $HiveMap.Keys) { $problem = Dismount-LoadedHive -Hive $h; if ($problem) { "Failed to unload hive ${h}: $problem" } })
    foreach ($text in $problems) { Write-Warning $text }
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
        $problem = Dismount-LoadedHive -Hive $h
        if ($problem) { Write-Warning "Stale-hive recovery: could not unload HKLM\z${h}: $problem" }
    }
}

Export-ModuleMember -Function Resolve-Tiny11HivePath, Get-Tiny11HiveMountKey, Get-Tiny11RegExePath, Get-Tiny11DismExePath, Invoke-Tiny11HostTool, Assert-Tiny11InsideImage, Use-Tiny11ShortPath, Get-Tiny11RealPath, Remove-Tiny11ShortLink, Get-Tiny11TakeownYes, Assert-Tiny11NotPwshFromPwsh, Assert-Tiny11BuildSession, Enter-Tiny11BuildLock, Exit-Tiny11BuildLock, Test-Tiny11LegacyQuoting, ConvertTo-Tiny11RegData, ConvertTo-Tiny11MarkerJson, Invoke-RegCommand, Invoke-Tiny11RegExe, Test-Tiny11HiveLoaded, Get-Tiny11RegValueNames, Mount-Tiny11Hive, Dismount-Tiny11Hive, Mount-Tiny11AllHives, Dismount-Tiny11AllHives, Clear-Tiny11StaleHives
