# tiny11 Core build wrapper -- invoked by launcher/Gui/Handlers/BuildHandlers.cs
# as a powershell.exe subprocess when the user picks Core mode in the Step 1
# wizard. Differs from tiny11maker-from-config.ps1: no -ConfigPath / no
# selections payload (the UI offers no choices in Core mode, so every catalog
# item gets its default), and adds -EnableNet35 (the Step 1 .NET 3.5
# sub-checkbox).
#
# Hands off to Invoke-Tiny11CoreBuildPipeline (src/Tiny11.Core.psm1) which
# orchestrates the 24-phase Core build. Progress markers + completion +
# error are emitted as JSON lines on STDOUT for line-by-line parsing in
# BuildHandlers (same forwarder used by tiny11maker-from-config.ps1).
#
# Persistent log: this wrapper writes an on-disk log to
# $ScratchDir\tiny11-core-build.log covering every phase, every DISM, takeown
# and icacls call with full output + exit code, every warning, and any caught
# exception (a reg.exe or oscdimg.exe that fails ends the build, so it is in
# there with its output). Survives the WinSxS-cancel cleanup commands
# (those only nuke `mount/` and `source/` subdirs of the scratch root).

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$OutputIso,
    [int]$ImageIndex = 0,
    [string]$Edition,
    [string]$ScratchDir,
    [switch]$EnableNet35,
    [switch]$UnmountSource,
    [switch]$FastBuild,
    [switch]$NoPostBootCleanup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Helper: write a JSON marker to STDOUT for the launcher's line-by-line forwarder.
# Matches tiny11maker-from-config.ps1's Write-Marker exactly so the launcher's
# BuildHandlers forwarder routes Core markers identically to standard markers.
function Write-Marker($Type, [hashtable]$Payload) {
    $obj = @{ type = $Type; payload = $Payload }
    if (Get-Command -Name ConvertTo-Tiny11MarkerJson -ErrorAction SilentlyContinue) { $line = ConvertTo-Tiny11MarkerJson $obj }
    else {
        # Only for the error that src\Tiny11.Hives.psm1 could not be loaded: the same, inline.
        $line = [regex]::Replace(($obj | ConvertTo-Json -Compress -Depth 10), '[^\x20-\x7E]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
    }
    [Console]::WriteLine($line)
}

# Declared outside the try block so the catch can reference it even if the
# failure fires before the log path is initialized.
$logPath = $null
$lock = $null
$lastPercent = 0

try {
    # Locate bundled modules -- same dir as this wrapper (extracted by EmbeddedResources at runtime).
    $RepoRoot = Split-Path -Parent $PSCommandPath
    $ModulesDir = Join-Path $RepoRoot 'src'

    Import-Module (Join-Path $ModulesDir 'Tiny11.Iso.psm1')        -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Core.psm1')       -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Catalog.psm1')    -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Selections.psm1') -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Wim.psm1')        -Force -DisableNameChecking

    Assert-Tiny11BuildSession -Script 'tiny11Coremaker-from-config.ps1'
    # The launcher sends one of the two.
    if ($ImageIndex -and $Edition) { throw '-ImageIndex and -Edition are mutually exclusive; pick one.' }
    Assert-Tiny11OutputIsNotSource -Source $Source -OutputPath $OutputIso

    # Before the log is opened: a second build in the same scratch folder would empty the log
    # of the first.
    $lock = Enter-Tiny11BuildLock

    # Load default catalog + selections for the post-boot cleanup task. Core builds
    # don't expose Step 2 selections in the UI; the catalog defaults are sane targets
    # for re-removal (apps the user expected to be gone after a Core build).
    $catalogPath = Join-Path $RepoRoot 'catalog\catalog.json'
    $catalog     = Get-Tiny11Catalog -Path $catalogPath
    $selections  = New-Tiny11Selections -Catalog $catalog
    $resolved    = Resolve-Tiny11Selections -Catalog $catalog -Selections $selections

    # Scratch dir resolution. Honour caller's -ScratchDir if provided
    # (matches BuildHandlers payload pass-through); fall back to a process-
    # scoped temp dir.
    if (-not $ScratchDir) {
        $ScratchDir = Join-Path $env:TEMP "tiny11options-corebuild-$PID"
    }
    # A scratch folder whose `source` or `mount` is someone else's is refused before
    # anything is written into it, the log included. (The pipeline checks again.)
    Assert-Tiny11WorkDir -Path (Join-Path $ScratchDir 'source'), (Join-Path $ScratchDir 'mount')
    New-Item -ItemType Directory -Path $ScratchDir -Force | Out-Null

    # Initialize the persistent log NOW, before any operation that could fail.
    # Set-Tiny11CoreLogPath truncates any prior log so each run starts clean.
    $logPath = Join-Path $ScratchDir 'tiny11-core-build.log'
    Set-Tiny11CoreLogPath -Path $logPath
    Write-CoreLog '==== Tiny11 Core build wrapper start ===='
    Write-CoreLog "PSVersion=$($PSVersionTable.PSVersion) Architecture=$env:PROCESSOR_ARCHITECTURE OS=$([Environment]::OSVersion.VersionString)"
    Write-CoreLog "Wrapper params: Source='$Source' OutputIso='$OutputIso' ImageIndex=$ImageIndex Edition='$Edition' ScratchDir='$ScratchDir' EnableNet35=$($EnableNet35.IsPresent) UnmountSource=$($UnmountSource.IsPresent) FastBuild=$($FastBuild.IsPresent)"

    # Preflight: mount the source, enumerate editions, resolve -Edition to
    # -ImageIndex if needed. Same pattern as tiny11maker-from-config.ps1
    # (lines 77-91) -- keeps the source-mount-then-dismount window short
    # before the heavy build phases.
    Write-Marker 'build-progress' @{ phase = 'preflight'; step = 'Mounting source for edition enumeration'; percent = 0 }
    Write-CoreLog 'PREFLIGHT: Mount-Tiny11Source for edition enumeration'
    $preflightMount = Mount-Tiny11Source -InputPath $Source
    try {
        $editions = @(Get-Tiny11Editions -DriveLetter $preflightMount.DriveLetter)
        Write-CoreLog "PREFLIGHT: discovered $($editions.Count) edition(s)"
        if ($Edition -and $ImageIndex -le 0) {
            $ImageIndex = Resolve-Tiny11ImageIndex -Editions $editions -Edition $Edition
            Write-CoreLog "PREFLIGHT: resolved Edition='$Edition' to ImageIndex=$ImageIndex"
        }
        if ($ImageIndex -gt 0) { Assert-Tiny11ImageIndex -Editions $editions -ImageIndex $ImageIndex }
    } finally {
        # Back to how it was: an ISO the user had mounted stays mounted here. What happens to
        # it after the build is the pipeline's -UnmountSource.
        if ($preflightMount.MountedByUs) {
            Dismount-Tiny11Source -IsoPath $preflightMount.IsoPath -MountedByUs:$preflightMount.MountedByUs -ForceUnmount:$true
            Write-CoreLog 'PREFLIGHT: Dismount-Tiny11Source done'
        }
    }

    if ($ImageIndex -le 0) {
        throw "Image index could not be resolved (Edition='$Edition', ImageIndex=$ImageIndex). Pass -Edition or -ImageIndex."
    }

    # Hand off to Tiny11.Core's orchestrator. Progress markers stream via
    # the callback, terminating with build-complete or throwing on error
    # (caught by the outer try/catch and emitted as build-error).
    Invoke-Tiny11CoreBuildPipeline `
        -Source $Source `
        -ImageIndex $ImageIndex `
        -ScratchDir $ScratchDir `
        -OutputIso $OutputIso `
        -EnableNet35 $EnableNet35.IsPresent `
        -UnmountSource $UnmountSource.IsPresent `
        -FastBuild $FastBuild.IsPresent `
        -InstallPostBootCleanup (-not $NoPostBootCleanup.IsPresent) `
        -Catalog $catalog `
        -ResolvedSelections $resolved `
        -ProgressCallback {
            param($p)
            # Forward the entire payload, not just phase/step/percent. The Core
            # pipeline emits mount-state markers with extra fields (mountActive,
            # mountDir, sourceDir) that the launcher's auto-cleanup button
            # depends on. Per-key whitelisting drops those fields silently, so
            # JS never sees state.mountActive=true and the cleanup section
            # self-gates off. Pass $p through directly -- Write-Marker already
            # declares [hashtable]$Payload so any keys present flow through to
            # ConvertTo-Json verbatim.
            if ($p.ContainsKey('percent')) { $script:lastPercent = $p.percent }
            Write-Marker 'build-progress' $p
        } 3>&1 | ForEach-Object {
            # The launcher reads only markers, so a plain "WARNING: ..." line reached nobody.
            if ($_ -is [System.Management.Automation.WarningRecord]) {
                Write-Marker 'build-progress' @{ phase = 'warning'; step = "Warning: $($_.Message)"; percent = $script:lastPercent }
            }
        }

    Write-CoreLog '==== Tiny11 Core build SUCCESS ===='
    Write-Marker 'build-complete' @{ outputPath = $OutputIso }
    exit 0
}
catch {
    # Mirror the exception into the persistent log first (best-effort -- Write-CoreLog
    # is a no-op if Set-Tiny11CoreLogPath was never called or the module didn't load).
    if (Get-Command -Name Write-CoreLog -ErrorAction SilentlyContinue) {
        Write-CoreLog '==== Tiny11 Core build FAILED ===='
        Write-CoreLog "Exception.Message: $($_.Exception.Message)"
        Write-CoreLog "ScriptStackTrace:`n$($_.ScriptStackTrace)"
    }
    Write-Marker 'build-error' @{
        message    = $_.Exception.Message
        stackTrace = $_.ScriptStackTrace
        logPath    = $logPath
    }
    exit 1
}
finally {
    if ($lock) { Exit-Tiny11BuildLock -Lock $lock }
}
