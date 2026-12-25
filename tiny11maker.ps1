<#
.SYNOPSIS
    tiny11options -- builds a customized Windows 11 ISO from the command line.

.DESCRIPTION
    Each removable component and tweak is a catalog item; a profile says which to apply.
    This script opens no window: the wizard is in tiny11options.exe.

.EXAMPLE
    .\tiny11maker.ps1 -Source C:\Win11.iso -Edition "Windows 11 Pro" -Config profile.json -OutputPath C:\out\tiny11.iso

.PARAMETER Source
    Required. Path to a Windows 11 .iso file, or a drive letter for an already-mounted ISO/DVD.

.PARAMETER Config
    Path to a selection profile JSON. Without it, every catalog item gets its default.

.PARAMETER ImageIndex
    Edition index inside install.wim (e.g. 6 for Pro on consumer ISO). One of -ImageIndex or -Edition is required.

.PARAMETER Edition
    Edition name (case-insensitive exact match) e.g. 'Windows 11 Pro'. Resolved to ImageIndex by enumerating the source. Cleaner alternative to -ImageIndex which varies by ISO source.

.PARAMETER ScratchDir
    Working directory; needs about 15 GB free, or more. Defaults to $PSScriptRoot.

.PARAMETER OutputPath
    Where to write the resulting ISO. Defaults to <ScratchDir>\tiny11.iso.

.PARAMETER NonInteractive
    For automation: the script never asks for administrator rights, and stops with an error
    when it does not have them. Without this switch it restarts itself as administrator.

.PARAMETER FastBuild
    Skips the install.wim recompression pass at the end. Faster build, larger output ISO.

.PARAMETER NoPostBootCleanup
    Disables the post-boot cleanup scheduled task in the resulting image. Default is to install
    the task. Once the ISO is built, build-time choices are baked in for the life of the ISO -- a
    later mind-change requires a full reinstall.

.PARAMETER Internal
    For testing -- when set, the script defines functions and exits without running the orchestrator.
#>
[CmdletBinding()]
param(
    [string]$Source,
    [string]$Config,
    [int]$ImageIndex,
    [string]$Edition,
    [string]$ScratchDir,
    [string]$OutputPath,
    [switch]$NonInteractive,
    [switch]$FastBuild,
    [switch]$NoPostBootCleanup,
    [switch]$Internal
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$srcDir = Join-Path $PSScriptRoot 'src'
foreach ($mod in @('Tiny11.Catalog','Tiny11.Selections','Tiny11.Hives','Tiny11.Actions','Tiny11.Iso','Tiny11.Autounattend','Tiny11.Worker')) {
    Import-Module "$srcDir\$mod.psm1" -Force -DisableNameChecking
}

function Build-RelaunchArgs {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Bound, [Parameter(Mandatory)][string]$ScriptPath)
    # v1.0.8 audit WARNING scripts A2: type-aware serialization. Pre-fix used
    # naive "$val" interpolation -- arrays would flatten to a space-joined
    # single string, paths with embedded " would break parsing. Latent today
    # (all params are scalar [string]/[int]/[switch]) but a defensive fix for
    # future param growth.
    # Note: use string concatenation ('"' + ... + '"') rather than backtick-
    # quote wrapping (`"...$(...)`"`). The backtick form loses the doubled ""
    # from -replace because the outer double-quoted string re-parses the
    # subexpression result, eating one of the two quotes.
    $q = '"'
    # A backslash right before the closing quote would escape it, and the next parameters
    # would become part of this value: "E:\" needs to be "E:\\".
    $quote = { param($text) $q + (("$text" -replace '"', '""') -replace '(\\+)$', '$1$1') + $q }
    # -ExecutionPolicy: the elevated process does not inherit the Bypass of this one.
    $parts = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (& $quote $ScriptPath))
    foreach ($entry in $Bound.GetEnumerator()) {
        if ($entry.Key -eq 'Internal') { continue }
        $val = $entry.Value
        if ($val -is [switch]) {
            if ($val.IsPresent) { $parts += "-$($entry.Key)" }
        } elseif ($val -is [array]) {
            # Repeat the param name per array element so consumers parse
            # them as multiple values for the same parameter.
            foreach ($item in $val) {
                $parts += "-$($entry.Key)"
                $parts += & $quote $item
            }
        } else {
            $parts += "-$($entry.Key)"
            $parts += & $quote $val
        }
    }
    $parts -join ' '
}

function Resolve-BoundPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Bound)
    # Returns a copy of the bound parameters with every path absolute: the elevated process
    # starts in System32, where a relative path means something else.
    $copy = [ordered]@{}
    foreach ($entry in $Bound.GetEnumerator()) {
        $value = $entry.Value
        $isPath = $entry.Key -in 'Source', 'Config', 'ScratchDir', 'OutputPath' -and "$value".Trim()
        # E, E: and E:\ are a drive, not a relative path.
        if ($isPath -and -not ($entry.Key -eq 'Source' -and $value -match '^[a-zA-Z](:\\?)?$')) {
            $value = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($value)
        }
        $copy[$entry.Key] = $value
    }
    $copy
}

function Test-IsAdmin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($id)
    $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-SelfElevate {
    param([Parameter(Mandatory)] $Bound)
    # v1.0.8 audit WARNING scripts A1: refuse self-elevation in -NonInteractive
    # mode. CI / headless callers MUST pre-elevate; self-elevation across the
    # UAC boundary can't propagate the elevated child's exit code back to the
    # original parent, silently breaking the documented exit-code contract.
    if ($Bound.ContainsKey('NonInteractive') -and $Bound['NonInteractive']) {
        throw "tiny11maker.ps1: -NonInteractive requires a pre-elevated session. Self-elevation across UAC cannot propagate exit codes back to the caller. Re-launch as administrator."
    }

    $argString = Build-RelaunchArgs -Bound (Resolve-BoundPath -Bound $Bound) -ScriptPath $PSCommandPath
    # Windows PowerShell, whatever runs this script: a pwsh started by pwsh is refused below.
    $pwshPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Write-Output "Restarting tiny11options as admin..."
    # v1.0.8 audit WARNING scripts A1: -Wait -PassThru captures the elevated
    # child's ExitCode so the caller (e.g. tiny11options.exe HeadlessRunner)
    # sees the actual build outcome, not a misleading 0.
    $proc = Start-Process -FilePath $pwshPath -ArgumentList $argString -Verb RunAs -Wait -PassThru
    exit $proc.ExitCode
}

if ($Internal) { return }

# tiny11options.exe reads this script's output as UTF-8 and says so here. A user's own console
# keeps the encoding it has.
if ($env:TINY11OPTIONS_UTF8 -eq '1') { try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { } }

# Before anything that acts, the restart as administrator included.
$missing = @()
if (-not $Source) { $missing += '-Source' }
if (-not $ImageIndex -and -not $Edition) { $missing += '-Edition (or -ImageIndex)' }
if ($missing) {
    Write-Output @"
tiny11maker.ps1 builds from the command line only, and needs to be told what to build.
Missing: $($missing -join ', ')

For the wizard, start tiny11options.exe:
  https://github.com/bilbospocketses/tiny11options/releases

To build from here, run this from an elevated PowerShell:
  .\tiny11maker.ps1 -Source "C:\path\to\Win11.iso" -Edition "Windows 11 Pro" -OutputPath "C:\out\tiny11.iso"

All options: Get-Help .\tiny11maker.ps1 -Detailed
"@
    exit 1
}
if ($ImageIndex -and $Edition) { throw "-ImageIndex and -Edition are mutually exclusive; pick one." }

# Block pwsh-from-pwsh: this combination deterministically produces ISOs that fail Setup product-key validation on Win11 25H2 (mechanism unknown; build output is content-identical to working invocations).
if ($PSVersionTable.PSEdition -eq 'Core') {
    $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue).ParentProcessId
    $parentName = $null
    if ($parentId) {
        $proc = Get-Process -Id $parentId -ErrorAction SilentlyContinue
        if ($proc) { $parentName = $proc.ProcessName }
    }
    if ($parentName -eq 'pwsh') {
        Write-Error @'
pwsh-from-pwsh invocation is not supported. This combination produces ISOs that fail
Setup product-key validation on Windows 11 25H2 (mechanism unknown; build output is
content-identical to working invocations).

Workarounds:
  1. Run from cmd.exe:               cmd /c pwsh -ExecutionPolicy Bypass -NoProfile -File tiny11maker.ps1 [args]
  2. Run from Windows PowerShell:    powershell -ExecutionPolicy Bypass -NoProfile -File tiny11maker.ps1 [args]
  3. Run via tiny11maker.ps1 directly from a cmd.exe or PowerShell 5.1 console.
  4. Use tiny11options.exe, which is not affected.
'@
        exit 1
    }
}

if (-not (Test-IsAdmin)) {
    Invoke-SelfElevate -Bound $PSBoundParameters
    # Invoke-SelfElevate always exits (either by throw on -NonInteractive or
    # by `exit $proc.ExitCode` post-elevation). The line below is unreachable
    # but kept defensively in case a future refactor makes the function
    # return-only.
    exit
}

# Started as administrator, the script did not go through Invoke-SelfElevate, which makes the
# paths absolute, and Windows mounts an ISO only by its full path.
$Source = (Resolve-BoundPath -Bound @{ Source = $Source }).Source
if (-not $ScratchDir) { $ScratchDir = $PSScriptRoot }
if (-not $OutputPath) { $OutputPath = Join-Path $ScratchDir 'tiny11.iso' }
$catalogPath = Join-Path $PSScriptRoot 'catalog\catalog.json'
$catalog = Get-Tiny11Catalog -Path $catalogPath

# Preflight: enumerate source editions and resolve -Edition to -ImageIndex if needed.
$preflightMount = Mount-Tiny11Source -InputPath $Source
try {
    $editions = @(Get-Tiny11Editions -DriveLetter $preflightMount.DriveLetter)
    if ($Edition) {
        $ImageIndex = Resolve-Tiny11ImageIndex -Editions $editions -Edition $Edition
        Write-Output "Resolved -Edition '$Edition' to ImageIndex $ImageIndex."
    }
    Assert-Tiny11ImageIndex -Editions $editions -ImageIndex $ImageIndex
} finally {
    if ($preflightMount.MountedByUs) {
        Dismount-Tiny11Source -IsoPath $preflightMount.IsoPath -MountedByUs:$preflightMount.MountedByUs -ForceUnmount:$true
    }
}

$selections = if ($Config) {
    Import-Tiny11Selections -Path $Config -Catalog $catalog
} else {
    New-Tiny11Selections -Catalog $catalog
}
$resolved = Resolve-Tiny11Selections -Catalog $catalog -Selections $selections

Invoke-Tiny11BuildPipeline `
    -Source $Source -ImageIndex $ImageIndex -ScratchDir $ScratchDir `
    -OutputPath $OutputPath -UnmountSource $true `
    -Catalog $catalog -ResolvedSelections $resolved `
    -FastBuild ([bool]$FastBuild) `
    -InstallPostBootCleanup (-not $NoPostBootCleanup.IsPresent) `
    -ProgressCallback { param($p) Write-Output "[$($p.phase)] $($p.step) ($($p.percent)%)" }

Write-Output "Build complete: $OutputPath"
exit 0
