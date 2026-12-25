Set-StrictMode -Version Latest
# Invoke-Takeown / Invoke-Icacls. No -Force: a reload would replace what the pipelines loaded.
Import-Module "$PSScriptRoot/Tiny11.Actions.Filesystem.psm1" -DisableNameChecking -Global

# ---------- Work folders ----------
# Each pipeline builds in two folders under the scratch folder, and deletes them. The scratch
# folder can be one the user picked by hand, so a folder of that name may hold the user's own
# files. What tells ours apart is a marker file BESIDE the folder ("source" -> "source.tiny11"):
# beside, because everything inside the source folder goes into the ISO.

function Get-Tiny11WorkDirMarker {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $Path.TrimEnd('\', '/') + '.tiny11'
}

function Assert-Tiny11WorkDir {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Path)
    # Throws when one of the folders exists, holds something, and was not created by us.
    foreach ($p in $Path) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        if (Test-Path -LiteralPath (Get-Tiny11WorkDirMarker -Path $p) -PathType Leaf) { continue }
        $empty = (Test-Path -LiteralPath $p -PathType Container) -and
                 -not (Get-ChildItem -LiteralPath $p -Force -ErrorAction Stop | Select-Object -First 1)
        if (-not $empty) {
            throw "'$p' already exists and was not created by this version of tiny11options, so it was left alone. An older version may have left it there: look into it, and delete it if you do not need it, or choose another scratch folder."
        }
    }
}

function Get-MountedImagePath {
    param([Parameter(Mandatory)][string]$Path)
    # Where DISM has an image on record as mounted, at $Path or below it. A scratch folder can lie
    # inside the work folder of an older build, and what is deleted there includes that mount.
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $below = $full + [System.IO.Path]::DirectorySeparatorChar
    Get-WindowsImage -Mounted -ErrorAction Stop | ForEach-Object { [System.IO.Path]::GetFullPath($_.Path).TrimEnd('\', '/') } |
        Where-Object { $_ -ieq $full -or $_.StartsWith($below, [StringComparison]::OrdinalIgnoreCase) }
}

function Test-Tiny11ImageMounted {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    # Is an image mounted at $Path or below it, as DISM has it on record? Throws when DISM does
    # not say; the caller must not read that as "no".
    @(Get-MountedImagePath -Path $Path).Count -gt 0
}

function Remove-DeepFolder {
    param([Parameter(Mandatory)][string]$Path)
    # Deletes a folder, or throws. After a killed build it can hold a whole Windows image, whose
    # paths are too long for Windows PowerShell and takeown, and with the link of a short path in
    # front as well. Then the folders in it go first, each through a link of its own.
    $delete = {
        param($Folder)
        $problem = $null
        foreach ($takeOwnership in $false, $true) {
            if (-not (Test-Path -LiteralPath $Folder)) { return }
            if ($takeOwnership) {
                Invoke-Takeown -Path $Folder -Recurse $true
                Invoke-Icacls -Path $Folder -Recurse $true
            }
            Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable problem
        }
        if (Test-Path -LiteralPath $Folder) { throw "$($problem | Select-Object -First 1)" }
    }
    $tooDeep = Use-Tiny11ShortPath -Path $Path -Script {
        param($Folder)
        Remove-Tiny11FolderLink -Path $Folder
        if (-not (Test-Path -LiteralPath $Folder)) { return $false }     # it was a link itself
        if ((Get-Tiny11LongestPath -Path $Folder) -ge 260) { return $true }
        & $delete $Folder
        $false
    }
    if (@($tooDeep) -notcontains $true) { return }
    foreach ($child in @(Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction Stop)) { Remove-DeepFolder -Path $child.FullName }
    Use-Tiny11ShortPath -Path $Path -Script $delete
}

function Remove-Tiny11WorkDir {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    # Deletes one work folder and then its marker, or throws. Only a folder with a marker is
    # deleted, and only while no image is mounted in it. The marker goes last, so a folder that
    # could not be deleted completely is still known as ours.
    $marker = Get-Tiny11WorkDirMarker -Path $Path
    if (Test-Path -LiteralPath $Path) {
        if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { throw "'$Path' was not created by this version of tiny11options, so it was not deleted. Look into it, and delete it yourself if you do not need it." }
        try { $mounted = @(Get-MountedImagePath -Path $Path) } catch { throw "'$Path' was not deleted, because DISM does not say what is mounted: $($_.Exception.Message)" }
        if ($mounted) { throw "'$Path' was not deleted, because an image is mounted at '$($mounted[0])'." }
        # What a failed build left of a Windows image has links to folders of this PC. They go
        # before anything recursive; when one could be left, nothing recursive runs at all.
        try { Remove-DeepFolder -Path $Path } catch { throw "'$Path' could not be deleted: $($_.Exception.Message)" }
    }
    if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force -ErrorAction Stop }
}

function Initialize-Tiny11WorkDir {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Path)
    # Gives a build its empty, marked work folders. Someone else's folder stops the build
    # before anything is written. Our own from an earlier build is cleared, so nothing old can
    # reach the new ISO; an image still mounted at one of them is discarded first, while the
    # image file in the other folder is still there. The caller names the mount folder first: what
    # does not go from it may still need that file.
    Assert-Tiny11WorkDir -Path $Path
    Remove-Tiny11ShortLink
    foreach ($p in $Path) {
        if (-not (Test-Path -LiteralPath (Get-Tiny11WorkDirMarker -Path $p))) { continue }
        $mounted = @(Get-MountedImagePath -Path $p)
        if (-not $mounted) { continue }
        # Of another build, with its scratch folder in here. Not ours to discard.
        $other = @($mounted | Where-Object { $_ -ine [System.IO.Path]::GetFullPath($p).TrimEnd('\', '/') })
        if ($other) { throw "An image of another build is mounted at '$($other[0])', inside '$p', which this build has to empty. Clean up that build first, or choose another scratch folder." }
        $result = Dismount-Tiny11WimMount -MountPath $p -Save $false
        if (-not $result.Released) { throw "An image from an earlier build is still mounted at '$p' and could not be discarded: $($result.Message) Restart the PC and try again, or choose another scratch folder." }
    }
    foreach ($p in $Path) {
        if (Test-Path -LiteralPath (Get-Tiny11WorkDirMarker -Path $p)) { Remove-Tiny11WorkDir -Path $p }
        New-Item -ItemType Directory -Force -Path $p -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath (Get-Tiny11WorkDirMarker -Path $p) -Value 'tiny11options created the folder with this name, and deletes it with everything in it. If you delete the folder yourself, delete this file too.' -Encoding ASCII -ErrorAction Stop
    }
}

# ---------- Images ----------

function Assert-Tiny11WimIntegrity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][int]$Index
    )
    # Validate the WIM is structurally readable -- its header + the serviced image's
    # metadata parse. Get-WindowsImage throws on a truncated / corrupt-header WIM, the
    # gross form of a silent partial Dismount-WindowsImage -Save commit (transient host
    # interference: AV scan, Search indexer, Controlled Folder Access, a stray handle)
    # -- before oscdimg wraps a broken install.wim into an ISO that fails Windows Setup
    # at the file-copy step. NOTE: this is a readability gate, not a per-resource hash
    # scan -- Get-WindowsImage has no -CheckIntegrity parameter (that switch is on the
    # write/mount/export cmdlets). The deep, full-resource verify is the
    # `dism /Export-Image ... /CheckIntegrity` pass on the normal (non-FastBuild) path.
    try {
        Get-WindowsImage -ImagePath $ImagePath -Index $Index -ErrorAction Stop | Out-Null
    } catch {
        throw ("Build aborted -- '$ImagePath' (index $Index) failed its post-save integrity check; " +
               "the image was NOT shipped. Likely transient host interference (AV real-time scan / " +
               "Windows Search indexer / Controlled Folder Access / a stray file handle). Re-run the build. " +
               "Underlying error: $($_.Exception.Message)")
    }
}

function Invoke-Tiny11WimDismountSave {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountPath,
        [Parameter()][int]$Attempts = 3,
        [Parameter()][int]$DelaySeconds = 2
    )
    # Dismount-WindowsImage -Save is the big, slow write that commits every offline
    # modification back into the WIM. Under a transient lock (Defender real-time scan,
    # Search indexer, Controlled Folder Access, a lingering handle) it can fail. Retry
    # a bounded number of times with exponential backoff (base $DelaySeconds, x2 each
    # attempt) before giving up. Retry-on-any: the cost of retrying a genuine
    # (non-transient) dism error is just the backoff before the same failure resurfaces
    # -- acceptable for a step this critical.
    $lastError = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            Dismount-WindowsImage -Path $MountPath -Save -ErrorAction Stop | Out-Null
            return
        } catch {
            $lastError = $_
            if ($attempt -lt $Attempts) {
                $backoff = [int]($DelaySeconds * [math]::Pow(2, $attempt - 1))
                if ($backoff -gt 0) { Start-Sleep -Seconds $backoff }
            }
        }
    }
    throw "Dismount-WindowsImage -Save failed for '$MountPath' after $Attempts attempt(s): $($lastError.Exception.Message)"
}

function Get-Tiny11WimArchitecture {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [Parameter(Mandatory)][int]$Index
    )
    # 'amd64' or 'arm64', the names answer files and WinSxS use. DISM reports a number (9 or
    # 12) or a name, by version.
    $value = "$((Get-WindowsImage -ImagePath $ImagePath -Index $Index -ErrorAction Stop).Architecture)"
    if ($value -in '9', 'x64', 'amd64') { return 'amd64' }
    if ($value -in '12', 'arm64') { return 'arm64' }
    throw "DISM reports the architecture '$value' for '$ImagePath' (index $Index). Only x64 and arm64 images of Windows 11 can be built."
}

function Dismount-Tiny11WimMount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MountPath,
        [Parameter(Mandatory)][bool]$Save,
        [Parameter()][int]$Attempts = 3,
        [Parameter()][int]$DelaySeconds = 2
    )
    # Ends a mount, and never throws, because it runs in finally blocks. A save that keeps
    # failing is followed by a discard: the build is lost either way, but the PC must not be
    # left with a live mount.
    #   Saved    : the changes are in the image file
    #   Released : DISM confirmed that the image is no longer mounted
    #   Message  : what went wrong, if anything
    $problems = @()
    if ($Save) {
        try {
            Invoke-Tiny11WimDismountSave -MountPath $MountPath -Attempts $Attempts -DelaySeconds $DelaySeconds
            return [pscustomobject]@{ Saved = $true; Released = $true; Message = '' }
        } catch { $problems += $_.Exception.Message }
    }
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            Dismount-WindowsImage -Path $MountPath -Discard -ErrorAction Stop | Out-Null
            return [pscustomobject]@{ Saved = $false; Released = $true; Message = ($problems -join ' ') }
        } catch {
            if ($attempt -eq $Attempts) { $problems += "Dismount-WindowsImage -Discard failed for '$MountPath': $($_.Exception.Message)" }
            elseif ($DelaySeconds -gt 0) { Start-Sleep -Seconds ($DelaySeconds * $attempt) }
        }
    }
    [pscustomobject]@{ Saved = $false; Released = $false; Message = ($problems -join ' ') }
}

function Convert-Tiny11InstallEsd {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$SourcesDir,
        [Parameter(Mandatory)][int]$ImageIndex
    )
    # Makes sure $SourcesDir holds an install.wim that DISM can mount for writing, and
    # returns the index to service in it. An install.wim is left alone and keeps the
    # source index. An install.esd cannot be mounted for writing, so the selected edition
    # is exported to a new install.wim; that file holds ONE image, so its index is 1
    # whatever the edition's index was in the ESD.
    $wim = Join-Path $SourcesDir 'install.wim'
    $esd = Join-Path $SourcesDir 'install.esd'
    if (Test-Path -LiteralPath $wim) { return $ImageIndex }
    if (-not (Test-Path -LiteralPath $esd)) { throw "No install.wim or install.esd in $SourcesDir" }
    Export-WindowsImage -SourceImagePath $esd -SourceIndex $ImageIndex -DestinationImagePath $wim -CompressionType Maximum -CheckIntegrity -ErrorAction Stop | Out-Null
    Remove-Item -LiteralPath $esd -Force -ErrorAction Stop
    return 1
}

Export-ModuleMember -Function Get-Tiny11WorkDirMarker, Assert-Tiny11WorkDir, Test-Tiny11ImageMounted, Remove-Tiny11WorkDir, Initialize-Tiny11WorkDir, Get-Tiny11WimArchitecture, Dismount-Tiny11WimMount, Assert-Tiny11WimIntegrity, Invoke-Tiny11WimDismountSave, Convert-Tiny11InstallEsd
