# tiny11-cancel-cleanup.ps1 -- Invoked by launcher/Gui/Handlers/CleanupHandlers.cs
# when the user clicks "Cancel build & clean up" or the cleanup button on the
# Build cancelled / Build failed screen. Runs the recovery commands documented
# in renderCleanupBlock (ui/app.js) against the mount/source directories where
# install.wim was being modified at cancel/failure time.
#
# It deletes only folders that a build created: those have a marker file beside
# them ("source" -> "source.tiny11", see src/Tiny11.Wim.psm1). Without a marker
# it touches nothing and says so.
#
# Operation order is load-bearing (2026-05-11 incident):
#   1. Unload any registry hives the pipeline `reg load`-ed into HKLM\z* --
#      otherwise the host System process keeps NTUSER.DAT et al. open, which
#      blocks the subsequent Remove-Item even though no other tool obviously
#      holds the files.
#   2. dism /Unmount-Image /Discard against MountDir. Requires
#      source\sources\install.wim to still exist on disk -- that's why we DO
#      NOT delete SourceDir until step 6.
#   3. dism /Cleanup-Mountpoints to sweep stale mount registrations.
#   4. Ask DISM whether an image is still mounted at MountDir. If so (typically
#      as Status: Invalid), retry /Cleanup-Mountpoints once after a 2 second
#      sleep, and if that does not help either, stop: "reboot required".
#   5. Remove MountDir (with takeown + icacls when it resists). If it stays,
#      stop with the same diagnostic and DO NOT proceed to step 6 -- leaving
#      SourceDir intact lets a post-reboot retry use install.wim as the
#      reference for a clean DISM unmount.
#   6. Only after MountDir is confirmed removed: remove SourceDir.
#
# Steps 1-3 are best-effort: DISM fails when nothing is mounted, and reg.exe
# returns non-zero for every "nothing to unload" key. What counts is step 4.
#
# Emits JSON markers on STDOUT for line-by-line parsing in CleanupHandlers
# (same forwarder pattern used by BuildHandlers):
#   cleanup-progress {step, percent}
#   cleanup-complete {message}
#   cleanup-error    {message, stackTrace}

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MountDir,
    [Parameter(Mandatory)][string]$SourceDir,
    # Optional. When supplied (build-complete cleanup case), the script refuses to
    # run if the output ISO falls inside either cleanup target -- defensive guard
    # against deleting the user's deliverable. The cancel/error case can omit this
    # because there is no completed output ISO to protect at that point.
    [string]$OutputIso = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

function Write-Marker($Type, [hashtable]$Payload) {
    $obj = @{ type = $Type; payload = $Payload }
    if (Get-Command -Name ConvertTo-Tiny11MarkerJson -ErrorAction SilentlyContinue) { $line = ConvertTo-Tiny11MarkerJson $obj }
    else {
        # Only for the error that src\Tiny11.Hives.psm1 could not be loaded: the same, inline.
        $line = [regex]::Replace(($obj | ConvertTo-Json -Compress -Depth 10), '[^\x20-\x7E]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
    }
    [Console]::WriteLine($line)
}

$rebootRequired = "REBOOT REQUIRED: after a reboot Windows has released the files, and this cleanup, or the next build in the same scratch folder, can finish. SourceDir '$SourceDir' has been preserved, because DISM needs the install.wim in it to discard the mount cleanly."

$lock = $null
try {
    $srcDir = Join-Path (Split-Path -Parent $PSCommandPath) 'src'
    Import-Module (Join-Path $srcDir 'Tiny11.Hives.psm1') -Force -DisableNameChecking -ErrorAction Stop
    Import-Module (Join-Path $srcDir 'Tiny11.Wim.psm1')   -Force -DisableNameChecking -ErrorAction Stop

    # Defensive: if the caller supplied an OutputIso path and it falls inside one of
    # the cleanup target dirs, refuse rather than delete the user's freshly-built
    # ISO. The launcher UI also gates this client-side, but the script-side guard
    # protects against direct CLI invocations and against future UI bugs.
    if ($OutputIso) {
        $normalizedOutput = [System.IO.Path]::GetFullPath($OutputIso)
        foreach ($target in @($MountDir, $SourceDir)) {
            $normalizedTarget = [System.IO.Path]::GetFullPath($target).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
            if ($normalizedOutput.StartsWith($normalizedTarget, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Refusing to clean up: output ISO '$OutputIso' is inside cleanup target '$target'. Move the ISO out of the scratch subdirectories first, or run cleanup manually."
            }
        }
    }

    # Both folders gone means that there is nothing here to clean, and that says nothing about
    # a mount somewhere else: a wrong path must not be answered with "complete".
    if (-not (Test-Path -LiteralPath $MountDir) -and -not (Test-Path -LiteralPath $SourceDir)) {
        throw "Nothing was cleaned up: neither '$MountDir' nor '$SourceDir' exists. If a build left files elsewhere, delete its scratch folder yourself after a reboot."
    }
    foreach ($target in @($MountDir, $SourceDir)) {
        if ((Test-Path -LiteralPath $target) -and -not (Test-Path -LiteralPath (Get-Tiny11WorkDirMarker -Path $target))) {
            throw "Nothing was cleaned up: '$target' has no marker file ('$(Get-Tiny11WorkDirMarker -Path $target)'). It can be your own, or left from an older version of tiny11options, which wrote no marker: look into it, and delete it yourself if you do not need it."
        }
    }

    # The hives below have the same names in every build, so a build that is running would lose
    # its own. The wait is for the build that was just canceled: its process may still be ending.
    $lock = Enter-Tiny11BuildLock -WaitSeconds 15
    foreach ($target in @($MountDir, $SourceDir)) { Remove-Tiny11ShortPath -Under $target }     # a killed build can leave a drive letter

    # Step 1 -- Unload any pipeline-loaded registry hives. The build pipeline
    # `reg load`-s these into HKLM\z* via Mount-Tiny11AllHives (src/Tiny11.Hives.psm1).
    # If the build was cancelled before Dismount-Tiny11AllHives ran, the host
    # System process holds NTUSER.DAT / SOFTWARE / SYSTEM / DEFAULT / COMPONENTS
    # open inside MountDir and Remove-Item silently fails on those files.
    Write-Marker 'cleanup-progress' @{ step = 'Unloading host registry hives (zCOMPONENTS / zDEFAULT / zNTUSER / zSOFTWARE / zSYSTEM)'; percent = 5 }
    foreach ($mountKey in @('zCOMPONENTS','zDEFAULT','zNTUSER','zSOFTWARE','zSYSTEM')) {
        $null = Invoke-Tiny11RegExe 'unload' "HKLM\$mountKey"
        # Non-fatal: hive may not be loaded. reg.exe returns non-zero for "not loaded".
    }

    # Step 2 -- Unmount the image. Needs install.wim still present in SourceDir.
    Write-Marker 'cleanup-progress' @{ step = "DISM /Unmount-Image /Discard on $MountDir"; percent = 15 }
    $unmount = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @('/Unmount-Image', "/MountDir:$MountDir", '/Discard')

    # Step 3 -- Sweep stale mount registrations.
    Write-Marker 'cleanup-progress' @{ step = 'DISM /Cleanup-Mountpoints'; percent = 30 }
    $null = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @('/Cleanup-Mountpoints')

    # Step 4 -- Verify the mount is no longer registered. If it still shows up
    # (Status: Invalid is the typical leftover state when source.wim is gone),
    # retry /Cleanup-Mountpoints once after a short pause to give the wimmount
    # driver a chance to flush.
    Write-Marker 'cleanup-progress' @{ step = 'Verifying DISM mount registry is clear'; percent = 40 }
    if (Test-Tiny11ImageMounted -Path $MountDir) {
        Start-Sleep -Seconds 2
        $null = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @('/Cleanup-Mountpoints')
        if (Test-Tiny11ImageMounted -Path $MountDir) {
            throw "Cleanup partial -- an image is still mounted at '$MountDir' (DISM /Unmount-Image exit $($unmount.ExitCode): $(($unmount.Output | Where-Object { $_.Trim() }) -join ' ')). $rebootRequired"
        }
    }

    # Step 5 -- Remove MountDir. If it stays, the wimmount driver is still holding
    # kernel handles on the contents (typical when the mount went Invalid because a
    # prior cleanup deleted source\install.wim before unmount completed). DO NOT
    # proceed to delete SourceDir then.
    if (Test-Path -LiteralPath $MountDir) {
        Write-Marker 'cleanup-progress' @{ step = "Removing $MountDir"; percent = 60 }
        try { Remove-Tiny11WorkDir -Path $MountDir }
        catch { throw "Cleanup partial -- $($_.Exception.Message) $rebootRequired" }
    } else {
        Write-Marker 'cleanup-progress' @{ step = "Mount dir $MountDir absent (already clean)"; percent = 60 }
        Remove-Tiny11WorkDir -Path $MountDir    # its marker, if one was left
    }

    # Step 6 -- Mount confirmed gone; safe to remove SourceDir.
    if (Test-Path -LiteralPath $SourceDir) {
        Write-Marker 'cleanup-progress' @{ step = "Removing $SourceDir"; percent = 90 }
    } else {
        Write-Marker 'cleanup-progress' @{ step = "Source dir $SourceDir absent (already clean)"; percent = 90 }
    }
    Remove-Tiny11WorkDir -Path $SourceDir

    Write-Marker 'cleanup-complete' @{ message = 'Cleanup complete. The scratch directories were removed.' }
    exit 0
} catch {
    Write-Marker 'cleanup-error' @{
        message    = $_.Exception.Message
        stackTrace = $_.ScriptStackTrace
    }
    exit 1
} finally {
    if ($lock) { Exit-Tiny11BuildLock -Lock $lock }
}
