Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Actions.psm1"        -Force -Global -DisableNameChecking
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1"          -Force -Global -DisableNameChecking
Import-Module "$PSScriptRoot/Tiny11.Iso.psm1"            -Force -Global -DisableNameChecking
Import-Module "$PSScriptRoot/Tiny11.Autounattend.psm1"   -Force -Global -DisableNameChecking
Import-Module "$PSScriptRoot/Tiny11.PostBoot.psm1"       -Force -Global -DisableNameChecking
Import-Module "$PSScriptRoot/Tiny11.Wim.psm1"            -Force -Global -DisableNameChecking

# A11/v1.0.3: Get-Tiny11ApplyItems and Invoke-Tiny11ApplyActions moved to
# Tiny11.Actions.psm1 (their natural home alongside the Invoke-Tiny11Action
# dispatcher). Both Worker and Core build pipelines now share the same
# catalog-iteration helpers via that module.

function Invoke-Tiny11BuildPipeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][int]$ImageIndex,
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][bool]$UnmountSource,
        [Parameter(Mandatory)] $Catalog,
        [Parameter(Mandatory)][hashtable]$ResolvedSelections,
        [Parameter(Mandatory)][scriptblock]$ProgressCallback,
        [Parameter()]$CancellationToken = $null,
        [Parameter()][bool]$FastBuild = $false,
        [Parameter()][bool]$InstallPostBootCleanup = $true
    )

    function CheckCancel { if ($CancellationToken -and $CancellationToken.IsCancellationRequested) { throw "Build canceled by user" } }

    # A module does not see its caller's preference: without this, a failed Remove-Item or
    # Rename-Item only prints an error and the build goes on.
    $ErrorActionPreference = 'Stop'
    $ScratchDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ScratchDir)
    $OutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    $tinyDir = Join-Path $ScratchDir 'tiny11'
    $scratchImg = Join-Path $ScratchDir 'scratchdir'

    # THE RULE FOR EVERY FINALLY BLOCK BELOW: first everything that has to happen, then what there
    # is to say. On Ctrl+C the pipeline is already stopped when a finally block runs, and the
    # first output in it, a progress line for example, ends the block at once. try/catch does not
    # help. A warning is output too when the caller merges the streams (3>&1).
    $progress = { param($p) & $ProgressCallback $p }

    $lock = Enter-Tiny11BuildLock
    $workDirsReady = $false     # ours to delete at the end
    $imageMounted  = $false     # an image DISM has not confirmed as unmounted
    $mountResult   = $null
    try {
        & $progress @{ phase='start'; step='Preparing the scratch folder'; percent=0 }

        # v1.0.26: recover from a prior build that exited with hives still loaded / a WIM mount
        # abandoned. A stranded HKLM\z<Hive> bricks `reg load` on every subsequent build with
        # "Access is denied"; corrupt mounts accumulate. Best-effort, never fatal.
        Clear-Tiny11StaleHives
        try { Clear-WindowsCorruptMountPoint | Out-Null } catch { Write-Warning "Build preflight: Clear-WindowsCorruptMountPoint failed: $($_.Exception.Message)" }

        # Before anything is written: stops when one of the folders is someone else's.
        Assert-Tiny11IsoOutsideWorkDir -Source $Source -OutputPath $OutputPath -WorkDir $tinyDir, $scratchImg
        Assert-Tiny11OutputSpace -Source $Source -OutputPath $OutputPath -TreeDir $tinyDir
        Initialize-Tiny11WorkDir -Path $scratchImg, $tinyDir
        $workDirsReady = $true

        # Again, now that the folders are there: only then does Windows say that a path with another
        # name, on a drive made by subst for example, leads into one of them.
        Assert-Tiny11IsoOutsideWorkDir -Source $Source -OutputPath $OutputPath -WorkDir $tinyDir, $scratchImg

        # What the last step needs, before the long work: a PC without internet, or an output
        # drive that is not there, fails now and not after half an hour.
        & $progress @{ phase='oscdimg-resolve'; step='Resolving oscdimg.exe'; percent=1 }
        New-Tiny11OutputFolder -Source $Source -OutputPath $OutputPath
        $oscdimgCache = Join-Path (Split-Path $Catalog.Path) '..\dependencies\oscdimg' | Resolve-Path -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Path
        if (-not $oscdimgCache) {
            $oscdimgCache = (New-Item -ItemType Directory -Force -Path (Join-Path $ScratchDir 'oscdimg-cache')).FullName
        }
        $null = Resolve-Tiny11Oscdimg -CacheDir $oscdimgCache

        & $progress @{ phase='mount-source'; step='Mounting source'; percent=3 }
        $mountResult = Mount-Tiny11Source -InputPath $Source
        $sourceRoot = "$($mountResult.DriveLetter):\"
        # Before the copy: an image that cannot be built ends the build here. The answer file
        # below is written for this architecture.
        $sourceImage = Get-Tiny11SourceImage -DriveLetter $mountResult.DriveLetter
        $architecture = Get-Tiny11WimArchitecture -ImagePath $sourceImage -Index $ImageIndex
        CheckCancel

        & $progress @{ phase='copy'; step='Copying ISO contents (robocopy /MT:8)'; percent=5 }
        # The root with its backslash: "E:" alone is the current folder of that drive.
        # /R /W: by default robocopy retries an unreadable file a million times, 30 seconds apart.
        $copy = Invoke-Tiny11HostTool -Name 'robocopy.exe' -Arguments @($sourceRoot, $tinyDir, '/MIR', '/MT:8', '/R:2', '/W:5', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/NS', '/NC')
        if ($copy.ExitCode -ge 8) { throw "robocopy failed (exit $($copy.ExitCode)) copying $sourceRoot to ${tinyDir}: $(($copy.Output | Where-Object { $_.Trim() }) -join ' ')" }
        CheckCancel

        if ((Test-Path -LiteralPath "$tinyDir\sources\install.esd") -and -not (Test-Path -LiteralPath "$tinyDir\sources\install.wim")) {
            & $progress @{ phase='convert'; step='Converting install.esd -> install.wim'; percent=10 }
        }
        # The selected edition's index in the scratch install.wim: the source index, or 1
        # when the edition was just exported out of an install.esd.
        $wimIndex = Convert-Tiny11InstallEsd -SourcesDir "$tinyDir\sources" -ImageIndex $ImageIndex
        # Its index in the SHIPPED install.wim, which is what autounattend.xml must name:
        # the /Export-Image pass below narrows the file to that one edition (index 1);
        # FastBuild skips the pass and ships every edition.
        $shippedIndex = if ($FastBuild) { $wimIndex } else { 1 }
        CheckCancel

        & $progress @{ phase='mount'; step='Mounting install.wim'; percent=15 }
        Set-ItemProperty -LiteralPath "$tinyDir\sources\install.wim" -Name IsReadOnly -Value $false
        Mount-WindowsImage -ImagePath "$tinyDir\sources\install.wim" -Index $wimIndex -Path $scratchImg -ErrorAction Stop | Out-Null
        $imageMounted = $true
        # mount-state marker for the UI cleanup button. Worker layout differs from Core:
        # mount dir is <scratch>\scratchdir (not \mount), copied source is <scratch>\tiny11 (not \source).
        & $progress @{ phase='mount-state'; step="install.wim mounted at $scratchImg"; percent=16; mountActive=$true; mountDir=$scratchImg; sourceDir=$tinyDir }

        # B6/B7: commit-on-success / discard-on-failure wrapper for the install.wim mount
        # window. Mirrors Core's $pipelineSucceeded pattern (Tiny11.Core.psm1). If any
        # step between Mount-WindowsImage and Install-Tiny11PostBootCleanup throws
        # (B7's phase context comes from the most-recent `& $progress` marker), the
        # finally branch unmounts with -Discard so we never commit a partially-mutated
        # install.wim. Pre-fix, an Install throw left the WIM mounted with no
        # Dismount-WindowsImage call in any outer finally -- the outer scratch-dir
        # cleanup ran first and the abandoned mount survived until reboot.
        $installPipelineSucceeded = $false
        try {
            & $progress @{ phase='autounattend-render'; step='Rendering autounattend.xml'; percent=18 }
            # Beside the catalog folder. When the file is missing, the module's own copy is used.
            $tplResult = Get-Tiny11AutounattendTemplate -LocalPath (Join-Path (Split-Path (Split-Path $Catalog.Path)) 'autounattend.template.xml')
            $bindings = Get-Tiny11AutounattendBindings -ResolvedSelections $ResolvedSelections -ImageIndex $shippedIndex -Architecture $architecture
            $renderedAutounattend = Render-Tiny11Autounattend -Template $tplResult.Content -Bindings $bindings

            & $progress @{ phase='autounattend-sysprep'; step='Injecting autounattend.xml into install.wim Sysprep'; percent=19 }
            $sysprepDir = Join-Path $scratchImg 'Windows\System32\Sysprep'
            Assert-Tiny11InsideImage -ImageRoot $scratchImg -Path (Join-Path $sysprepDir 'autounattend.xml') -IncludeTarget
            New-Item -ItemType Directory -Force -Path $sysprepDir | Out-Null
            # -Force, here and at the root of the ISO: a source can have an answer file, and it is read-only then.
            Set-Content -LiteralPath (Join-Path $sysprepDir 'autounattend.xml') -Value $renderedAutounattend -Encoding UTF8 -Force

            # The apps first, before any hive of the image is loaded, see Invoke-Tiny11AppRemoval.
            Invoke-Tiny11AppRemoval -Catalog $Catalog -ResolvedSelections $ResolvedSelections -ScratchDir $scratchImg -ProgressCallback $ProgressCallback -PercentFrom 20 -PercentTo 55 `
                -WayOut 'Keep the app (Step 2, or your profile), or try the build again.'
            CheckCancel

            # The hives are unloaded whatever happens, a load that stops half-way included:
            # DISM cannot unmount an image while one of its hives is loaded.
            & $progress @{ phase='hives'; step='Loading offline registry hives'; percent=56 }
            try {
                Mount-Tiny11AllHives -ScratchDir $scratchImg
                Invoke-Tiny11ApplyActions -Catalog $Catalog -ResolvedSelections $ResolvedSelections -ScratchDir $scratchImg -ProgressCallback $ProgressCallback -PercentFrom 56 -PercentTo 70
                CheckCancel
                & $progress @{ phase='hives-unload'; step='Unloading hives'; percent=70 }
            } finally {
                Dismount-Tiny11AllHives
            }

            if ($FastBuild) {
                & $progress @{ phase='cleanup-image-skip'; step='Skipping /Cleanup-Image (FastBuild)'; percent=75 }
            } else {
                & $progress @{ phase='cleanup-image'; step='dism /Cleanup-Image /StartComponentCleanup /ResetBase'; percent=75 }
                $shrink = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @("/Image:$scratchImg", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase')
                # Not fatal: DISM refuses this on an image with pending updates (0x800f0806 on
                # 25H2), and the only cost is a larger ISO.
                if ($shrink.ExitCode -ne 0) { Write-Warning "dism /Cleanup-Image failed (exit $($shrink.ExitCode)), so the ISO keeps superseded components and is larger than it could be." }
            }

            & $progress @{ phase='inject-postboot-cleanup'; step='Installing post-boot cleanup task'; percent=78 }
            Install-Tiny11PostBootCleanup -MountDir $scratchImg -Catalog $Catalog -ResolvedSelections $ResolvedSelections -Enabled:$InstallPostBootCleanup

            # Announced here and not in the finally block, see the rule above.
            & $progress @{ phase='wim-save'; step='Dismounting install.wim (save)'; percent=80 }
            $installPipelineSucceeded = $true
        }
        finally {
            $dismount = Dismount-Tiny11WimMount -MountPath $scratchImg -Save $installPipelineSucceeded
            $imageMounted = -not $dismount.Released
            # The UI offers its cleanup only while mountActive is true, so the marker says what
            # DISM confirmed and not what was attempted.
            & $progress @{ phase='mount-state'; step="install.wim: saved=$($dismount.Saved), unmounted=$($dismount.Released)"; percent=81; mountActive=$imageMounted; mountDir=$scratchImg; sourceDir=$tinyDir }
            # In a finally block a throw would replace the error that ended the build.
            if (-not $installPipelineSucceeded -and $dismount.Message) { Write-Warning "install.wim: $($dismount.Message)" }
        }
        if (-not $dismount.Saved) { throw "install.wim could not be saved: $($dismount.Message)" }

        # WIM-integrity gate (post-save). On the FastBuild path (export skipped below)
        # this is the gate on the shipped artifact; on the normal path the export adds
        # a second, full-resource verify.
        & $progress @{ phase='integrity-check'; step='Verifying install.wim integrity (post-save)'; percent=82 }
        Assert-Tiny11WimIntegrity -ImagePath "$tinyDir\sources\install.wim" -Index $wimIndex

        if ($FastBuild) {
            & $progress @{ phase='export-skip'; step='Skipping /Export-Image recovery compression (FastBuild)'; percent=85 }
        } else {
            & $progress @{ phase='export'; step='Exporting install.wim with recovery compression'; percent=85 }
            $export = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @('/Export-Image', "/SourceImageFile:$tinyDir\sources\install.wim", "/SourceIndex:$wimIndex", "/DestinationImageFile:$tinyDir\sources\install2.wim", '/Compress:recovery', '/CheckIntegrity')
            if ($export.ExitCode -ne 0) { throw "Build aborted -- dism /Export-Image failed (exit $($export.ExitCode)) for install.wim; the image was NOT shipped. Likely WIM corruption or transient host interference. Re-run the build. $($export.Output -join ' ')" }
            Remove-Item -LiteralPath "$tinyDir\sources\install.wim" -Force | Out-Null
            Rename-Item -LiteralPath "$tinyDir\sources\install2.wim" -NewName 'install.wim' | Out-Null
            & $progress @{ phase='integrity-check'; step='Verifying exported install.wim integrity'; percent=86 }
            Assert-Tiny11WimIntegrity -ImagePath "$tinyDir\sources\install.wim" -Index 1
        }

        & $progress @{ phase='bootwim'; step='Applying hardware-bypass tweaks to boot.wim'; percent=88 }
        $bootWim = "$tinyDir\sources\boot.wim"
        Set-ItemProperty -LiteralPath $bootWim -Name IsReadOnly -Value $false
        Mount-WindowsImage -ImagePath $bootWim -Index 2 -Path $scratchImg -ErrorAction Stop | Out-Null
        $imageMounted = $true
        & $progress @{ phase='mount-state'; step="boot.wim mounted at $scratchImg"; percent=89; mountActive=$true; mountDir=$scratchImg; sourceDir=$tinyDir }
        # Same commit-or-discard rule and same hive rule as the install.wim block above.
        $bootPipelineSucceeded = $false
        try {
            try {
                Mount-Tiny11AllHives -ScratchDir $scratchImg
                $hwItems = $Catalog.Items | Where-Object { $_.category -eq 'hardware-bypass' -and $ResolvedSelections[$_.id].EffectiveState -eq 'apply' }
                foreach ($item in $hwItems) {
                    foreach ($action in $item.actions) { Invoke-Tiny11Action -Action $action -ScratchDir $scratchImg }
                }
            } finally {
                Dismount-Tiny11AllHives
            }
            & $progress @{ phase='bootwim-save'; step='Dismounting boot.wim (save)'; percent=90 }
            $bootPipelineSucceeded = $true
        }
        finally {
            $dismount = Dismount-Tiny11WimMount -MountPath $scratchImg -Save $bootPipelineSucceeded
            $imageMounted = -not $dismount.Released
            & $progress @{ phase='mount-state'; step="boot.wim: saved=$($dismount.Saved), unmounted=$($dismount.Released)"; percent=91; mountActive=$imageMounted; mountDir=$scratchImg; sourceDir=$tinyDir }
            if (-not $bootPipelineSucceeded -and $dismount.Message) { Write-Warning "boot.wim: $($dismount.Message)" }
        }
        if (-not $dismount.Saved) { throw "boot.wim could not be saved: $($dismount.Message)" }

        # WIM-integrity gate (boot.wim, post-save). Smaller blast radius than
        # install.wim, but boot.wim corruption fails WinPE -- gate it for symmetry.
        & $progress @{ phase='integrity-check'; step='Verifying boot.wim integrity (post-save)'; percent=91 }
        Assert-Tiny11WimIntegrity -ImagePath $bootWim -Index 2

        & $progress @{ phase='autounattend-iso'; step='Writing autounattend.xml to ISO root'; percent=92 }
        Set-Content -LiteralPath "$tinyDir\autounattend.xml" -Value $renderedAutounattend -Encoding UTF8 -Force

        & $progress @{ phase='iso'; step='Building ISO'; percent=96 }
        # Resolved again, which checks the file again: it ran no step yet, and any program of
        # the user could have replaced it since the start.
        $oscdimg = Resolve-Tiny11Oscdimg -CacheDir $oscdimgCache
        Invoke-Tiny11Oscdimg -OscdimgPath $oscdimg -SourceDir $tinyDir -OutputPath $OutputPath

        & $progress @{ phase='complete'; step='Build complete'; percent=100; outputPath=$OutputPath }
    } finally {
        # Nothing in here may throw: it would replace the error that ended the build, and skip
        # the steps after it. Warnings of the steps are kept for the end, see the rule above.
        $notes = New-Object System.Collections.Generic.List[string]
        $quietly = { param($Step) & $Step 3>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.WarningRecord]) { $notes.Add($_.Message) } } }
        $kept = @()
        $discardTried = $false
        if ($workDirsReady) {
            # A stop while DISM mounts an image leaves $imageMounted false although there is a
            # mount. So DISM is asked, and no answer counts as "mounted".
            if (-not $imageMounted) {
                try { $imageMounted = Test-Tiny11ImageMounted -Path $scratchImg }
                catch { $imageMounted = $true; $notes.Add("DISM does not say what is mounted: $($_.Exception.Message)") }
            }
            if ($imageMounted) {
                $discardTried = $true
                $imageMounted = -not (Dismount-Tiny11WimMount -MountPath $scratchImg -Save $false).Released
            }
            if ($imageMounted) {
                # Deleting the image file under a live mount would make the mount impossible to
                # discard. The cleanup in the UI, or the next build here, needs both folders.
                $kept += "An image is still mounted at '$scratchImg', so the scratch files were kept. Run the cleanup, or build again with the same scratch folder."
            } else {
                # v1.0.8 audit WARNING ps-modules A6: surface scratch-cleanup failures. Locked
                # files usually go after a reboot. The mount folder goes first, and when it
                # stays, the image file in the other folder stays too: DISM may still need it.
                foreach ($path in $scratchImg, $tinyDir) {
                    try { & $quietly { Remove-Tiny11WorkDir -Path $path } }
                    catch { $kept += "$($_.Exception.Message) The next build with this scratch folder tries again."; break }
                }
            }
        }
        # The user's own choice, so it also covers an ISO they had mounted before the build.
        $sourceUnmounted = $false
        if ($UnmountSource -and $mountResult -and $mountResult.IsoPath) {
            try {
                & $quietly { Dismount-Tiny11Source -IsoPath $mountResult.IsoPath -MountedByUs:$mountResult.MountedByUs -ForceUnmount:$true }
                $sourceUnmounted = $true
            } catch { $notes.Add("The source ISO could not be unmounted: $($_.Exception.Message)") }
        }
        Exit-Tiny11BuildLock -Lock $lock

        # From here on only words.
        foreach ($note in $notes) { Write-Warning $note }
        if ($discardTried) { & $progress @{ phase='mount-state'; step="the image at $scratchImg`: unmounted=$(-not $imageMounted)"; percent=99; mountActive=$imageMounted; mountDir=$scratchImg; sourceDir=$tinyDir } }
        if ($sourceUnmounted) { & $progress @{ phase='unmount-source'; step='Source ISO unmounted'; percent=99 } }
        if ($kept) { & $progress @{ phase='cleanup-warn'; step=($kept -join ' '); percent=100 } }
    }
}

function New-Tiny11OutputFolder {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$OutputPath)
    Assert-Tiny11OutputIsNotSource -Source $Source -OutputPath $OutputPath
    # oscdimg does not create the folder it writes to, and the UI's default output folder does
    # not exist before the first build.
    $folder = [System.IO.Path]::GetDirectoryName($OutputPath)
    if (-not $folder -or (Test-Path -LiteralPath $folder -PathType Container)) { return }
    try { New-Item -ItemType Directory -Force -Path $folder -ErrorAction Stop | Out-Null }
    catch { throw "The output folder '$folder' could not be created: $($_.Exception.Message)" }
}

# SHA-256 of the file at $script:OscdimgUrl. It carries no signature, so this pin is the only
# proof of what gets run as administrator.
$script:OscdimgUrl    = 'https://msdl.microsoft.com/download/symbols/oscdimg.exe/3D44737265000/oscdimg.exe'
$script:OscdimgSha256 = 'f5129f313ed7eb46f2677cf522e64264a225f226307ed0ddb52bb14c46e7cfdd'

function Get-Sha256 {
    param([Parameter(Mandatory)][string]$Path)
    # Not Get-FileHash: Windows PowerShell can fail to find it when it inherits the module folder of
    # PowerShell 7 (PSModulePath), for example from a program started in a PowerShell 7 window.
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try { [System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '' }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Get-AdkOscdimgPath {
    # The copy of an installed Windows ADK, or nothing. Program Files is not writable without
    # administrator rights, so this one needs no check.
    $path = "C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\$env:PROCESSOR_ARCHITECTURE\Oscdimg\oscdimg.exe"
    if (Test-Path -LiteralPath $path) { $path }
}

function Resolve-Tiny11Oscdimg {
    [CmdletBinding()]
    param([string]$CacheDir)
    $adkPath = Get-AdkOscdimgPath
    if ($adkPath) { return $adkPath }
    if (-not $CacheDir) { return $null }

    # The cache sits in the scratch folder, where every program of the user can write, so the
    # copy there is checked each time. A download gets its name only after it was checked: one
    # that was cut off never looks like the tool.
    $local = Join-Path $CacheDir 'oscdimg.exe'
    if (Test-Path -LiteralPath $local) {
        if ((Get-Sha256 -Path $local) -ieq $script:OscdimgSha256) { return $local }
        Remove-Item -LiteralPath $local -Force -ErrorAction Stop
    }
    $partial = "$local.partial"
    try {
        $ProgressPreference = 'SilentlyContinue'    # the progress bar makes the download crawl
        try { Invoke-WebRequest -Uri $script:OscdimgUrl -OutFile $partial -UseBasicParsing -ErrorAction Stop }
        catch { throw "oscdimg.exe, which writes the ISO, could not be downloaded from ${script:OscdimgUrl}: $($_.Exception.Message) Connect the PC to the internet, or install the Deployment Tools of the Windows ADK, and build again." }
        $hash = Get-Sha256 -Path $partial
        if ($hash -ine $script:OscdimgSha256) { throw "The oscdimg.exe downloaded from $($script:OscdimgUrl) does not match the expected file (SHA-256 $hash), so it was not used. Try again, or install the Deployment Tools of the Windows ADK." }
        Move-Item -LiteralPath $partial -Destination $local -Force -ErrorAction Stop
    } finally {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue }
    }
    return $local
}

function Invoke-Tiny11Oscdimg {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$OscdimgPath,
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$OutputPath
    )
    # Writes the bootable ISO, or throws: both pipelines report 'Build complete' right after
    # this call, so a failed write must never return.
    if (-not $OscdimgPath -or -not (Test-Path -LiteralPath $OscdimgPath)) {
        throw 'oscdimg.exe could not be resolved (ADK not installed and download failed). Cannot create ISO.'
    }
    # An earlier ISO with this name stays until the new one is finished: a full drive or a canceled
    # build would otherwise leave a broken file in its place.
    $partial = "$OutputPath.partial"
    $keep = $false
    try {
        # Left by a build that was ended from outside, or could not give it the name. Deleted and not written over: if it is a link,
        # only the link goes, and what it leads to, the source ISO for example, stays as it is.
        [System.IO.File]::Delete($partial)
        # By a short path: in -bootdata, "," and "#" separate the parts, and a folder can have them in its name.
        $run = Use-Tiny11ShortPath -Path $SourceDir -Script {
            param($Dir)
            # An arm64 source can come without the BIOS boot file; arm64 PCs start by UEFI only.
            $uefi = "pEF,e,b$Dir\efi\microsoft\boot\efisys.bin"
            $bootData = if (Test-Path -LiteralPath "$Dir\boot\etfsboot.com") { "-bootdata:2#p0,e,b$Dir\boot\etfsboot.com#$uefi" } else { "-bootdata:1#$uefi" }
            $ErrorActionPreference = 'Continue'     # its text goes to stderr; see Invoke-Tiny11HostTool
            $output = & $OscdimgPath '-m' '-o' '-u2' '-udfver102' $bootData $Dir $partial 2>&1
            $code = $LASTEXITCODE
            [pscustomobject]@{ ExitCode = $code; Text = Get-Tiny11RealPath -Text ((@($output) | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Last 5) -join ' ') }
        }
        if ($run.ExitCode -ne 0) { throw "oscdimg failed (exit $($run.ExitCode)). ISO not created at $OutputPath. $($run.Text)" }
        if (-not (Test-Path -LiteralPath $partial)) { throw "oscdimg reported success but there is no ISO at $partial." }
        # It is complete, the work of the whole build, so from here on it stays, whatever happens.
        $keep = $true
        $problem = Move-FinishedIso -Path $partial -Destination $OutputPath
        if ($problem) {
            $earlier = if (Test-Path -LiteralPath $OutputPath) { ' The earlier ISO was left as it was.' }
            throw "The new ISO is complete, but it could not get its name '$OutputPath': $($problem.TrimEnd('.')). It was kept as '$partial'. You can rename it by hand; the next build to that output path deletes it.$earlier"
        }
    } finally {
        # First the work, then the words, as in the pipelines. A virus scanner can have the file open for a moment.
        $left = if (-not $keep) { Remove-PartialIso -Path $partial }
        if ($left) { Write-Warning "'$partial', a part of an ISO, could not be deleted: $left" }
    }
}

function Move-FinishedIso {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Destination)
    # Returns what went wrong, or nothing. Three tries, as for the hives: a virus scanner can have a new file open.
    foreach ($wait in 0, 1, 2) {
        if ($wait) { Start-Sleep -Seconds $wait }
        try {
            if (Test-Path -LiteralPath $Destination) { Move-Tiny11FileOver -Path $Path -Destination $Destination } else { [System.IO.File]::Move($Path, $Destination) }
            return
        } catch { $problem = $_.Exception.GetBaseException().Message }
    }
    $problem
}

function Remove-PartialIso {
    param([Parameter(Mandatory)][string]$Path)
    # Returns what went wrong, or nothing.
    foreach ($wait in 0, 1, 2) {
        if ($wait) { Start-Sleep -Seconds $wait }
        try { [System.IO.File]::Delete($Path); return } catch { $problem = $_.Exception.GetBaseException().Message }
    }
    $problem
}

Export-ModuleMember -Function Invoke-Tiny11BuildPipeline, New-Tiny11OutputFolder, Resolve-Tiny11Oscdimg, Invoke-Tiny11Oscdimg
