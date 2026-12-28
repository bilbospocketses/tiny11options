# Path C launcher build wrapper -- invoked by launcher/Gui/Handlers/BuildHandlers.cs
# as a powershell.exe subprocess. The launcher writes the full JS-side build
# payload to a JSON file and passes it via -ConfigPath; CLI args carry the
# scalar fields that don't fit naturally in the config (and let the wrapper
# stay greppable from the launcher side).
#
# AUDIT REFERENCE: the non-interactive branch of tiny11maker.ps1 and its
# legacy `build` handler. This wrapper matches both: it does the same
# preflight (mount + enumerate + Edition/ImageIndex resolve) and then calls
# Invoke-Tiny11BuildPipeline with the same shape the legacy build worker did.
# Progress markers + completion + error are emitted as JSON lines on STDOUT
# for line-by-line parsing in BuildHandlers.

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigPath,
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$OutputIso,
    [int]$ImageIndex = 0,
    [string]$Edition,
    [string]$ScratchDir,
    [switch]$FastBuild,
    [switch]$UnmountSource,
    [switch]$NoPostBootCleanup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Helper: write a JSON marker to STDOUT for the launcher's line-by-line forwarder.
# All bridge-traffic -- progress, complete, error -- goes through STDOUT so
# BuildHandlers' single forwarder routes it consistently. (Legacy used a
# Dispatcher-marshal-back-to-WebView pattern; the launcher equivalent is line
# parsing in C#, but the JSON shape is identical: {type, payload}.)
function Write-Marker($Type, [hashtable]$Payload) {
    $obj = @{ type = $Type; payload = $Payload }
    if (Get-Command -Name ConvertTo-Tiny11MarkerJson -ErrorAction SilentlyContinue) { $line = ConvertTo-Tiny11MarkerJson $obj }
    else {
        # Only for the error that src\Tiny11.Hives.psm1 could not be loaded: the same, inline.
        $line = [regex]::Replace(($obj | ConvertTo-Json -Compress -Depth 10), '[^\x20-\x7E]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
    }
    [Console]::WriteLine($line)
}

$lastPercent = 0

try {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Config not found: $ConfigPath" }
    $ConfigJson = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json

    # Locate bundled modules -- same dir as this wrapper (extracted by EmbeddedResources at runtime).
    $RepoRoot = Split-Path -Parent $PSCommandPath
    $ModulesDir = Join-Path $RepoRoot 'src'

    Import-Module (Join-Path $ModulesDir 'Tiny11.Catalog.psm1')    -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Selections.psm1') -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Iso.psm1')        -Force
    Import-Module (Join-Path $ModulesDir 'Tiny11.Worker.psm1')     -Force

    Assert-Tiny11BuildSession -Script 'tiny11maker-from-config.ps1'
    # The launcher sends one of the two.
    if ($ImageIndex -and $Edition) { throw '-ImageIndex and -Edition are mutually exclusive; pick one.' }
    Assert-Tiny11OutputIsNotSource -Source $Source -OutputPath $OutputIso

    # PORTED: tiny11maker.ps1:126 -- Get-Tiny11Catalog expects the catalog.json
    # FILE PATH, not the directory. Round 1 audit (A4) rewrote this to point at
    # the directory, and Get-Content -Raw on a directory throws "Access to the
    # path '...' is denied." with no further hint that it's a path-shape bug.
    $catalogPath = Join-Path $RepoRoot 'catalog\catalog.json'
    $catalog = Get-Tiny11Catalog -Path $catalogPath

    # PORTED: tiny11maker.ps1:242-248 (legacy `build` handler) -- selections shape.
    # JS sends `selections` as a dict {itemId: 'apply'|'skip'} (state.selections in
    # ui/app.js). New-Tiny11Selections expects an Overrides hashtable of the same
    # shape, but ConvertFrom-Json deserializes JSON objects to PSCustomObject in
    # PS 5.1 -- so we have to walk the property bag, not iterate keys.
    $overrides = @{}
    if ($ConfigJson.PSObject.Properties.Name -contains 'selections' -and $ConfigJson.selections) {
        foreach ($prop in $ConfigJson.selections.PSObject.Properties) {
            $overrides[[string]$prop.Name] = [string]$prop.Value
        }
    }
    $rawSelections      = New-Tiny11Selections -Catalog $catalog -Overrides $overrides
    $resolvedSelections = Resolve-Tiny11Selections -Catalog $catalog -Selections $rawSelections

    # Preflight: mount the source, enumerate its editions, and resolve -Edition to
    # -ImageIndex if the caller passed an edition name.
    Write-Marker 'build-progress' @{ phase = 'preflight'; step = 'Mounting source for edition enumeration'; percent = 0 }
    $preflightMount = Mount-Tiny11Source -InputPath $Source
    try {
        $editions = @(Get-Tiny11Editions -DriveLetter $preflightMount.DriveLetter)
        if ($Edition -and $ImageIndex -le 0) {
            $ImageIndex = Resolve-Tiny11ImageIndex -Editions $editions -Edition $Edition
        }
        if ($ImageIndex -gt 0) { Assert-Tiny11ImageIndex -Editions $editions -ImageIndex $ImageIndex }
    } finally {
        # Back to how it was: an ISO the user had mounted stays mounted here. What happens to
        # it after the build is the pipeline's -UnmountSource.
        if ($preflightMount.MountedByUs) {
            Dismount-Tiny11Source -IsoPath $preflightMount.IsoPath -MountedByUs:$preflightMount.MountedByUs -ForceUnmount:$true
        }
    }

    if ($ImageIndex -le 0) {
        throw "Image index could not be resolved (Edition='$Edition', ImageIndex=$ImageIndex). Pass -Edition or -ImageIndex."
    }

    # Scratch dir resolution. Honour caller's -ScratchDir if provided (matches
    # legacy parity -- the GUI lets the user pick scratch); fall back to a
    # process-scoped temp dir.
    if (-not $ScratchDir) {
        $ScratchDir = Join-Path $env:TEMP "tiny11options-build-$PID"
    }
    New-Item -ItemType Directory -Path $ScratchDir -Force | Out-Null

    # PORTED: tiny11maker.ps1:166-171 (non-interactive build pipeline call) +
    # tiny11maker.ps1:271-278 (interactive build worker). Same shape; UnmountSource
    # toggle from JS payload, FastBuild from JS payload, ProgressCallback streams
    # JSON markers via Write-Marker.
    Invoke-Tiny11BuildPipeline `
        -Source $Source `
        -ImageIndex $ImageIndex `
        -ScratchDir $ScratchDir `
        -OutputPath $OutputIso `
        -UnmountSource $UnmountSource.IsPresent `
        -Catalog $catalog `
        -ResolvedSelections $resolvedSelections `
        -FastBuild $FastBuild.IsPresent `
        -InstallPostBootCleanup (-not $NoPostBootCleanup.IsPresent) `
        -ProgressCallback {
            param($p)
            # Forward the entire payload -- Worker pipeline emits mount-state
            # markers carrying mountActive/mountDir/sourceDir that the launcher
            # cleanup button reads. Per-key whitelisting drops them silently.
            # See tiny11Coremaker-from-config.ps1 for the matching change.
            if ($p.ContainsKey('percent')) { $script:lastPercent = $p.percent }
            Write-Marker 'build-progress' $p
        } 3>&1 | ForEach-Object {
            # The launcher reads only markers, so a plain "WARNING: ..." line reached nobody.
            if ($_ -is [System.Management.Automation.WarningRecord]) {
                Write-Marker 'build-progress' @{ phase = 'warning'; step = "Warning: $($_.Message)"; percent = $script:lastPercent }
            }
        }

    # PORTED: tiny11maker.ps1:279 -- legacy emits build-complete with {outputPath}.
    # JS reads `state.completed = msg.payload` then `c.outputPath` in renderComplete
    # (app.js:238). Match that exact field name.
    Write-Marker 'build-complete' @{ outputPath = $OutputIso }
    exit 0
}
catch {
    # PORTED: tiny11maker.ps1:282 -- legacy emits build-error on STDOUT via the
    # bridge marshal. We use STDOUT (not STDERR) so BuildHandlers' single
    # line-by-line forwarder routes it like every other marker.
    Write-Marker 'build-error' @{ message = $_.Exception.Message; stackTrace = $_.ScriptStackTrace }
    exit 1
}
