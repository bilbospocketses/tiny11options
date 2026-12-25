Set-StrictMode -Version Latest

# Ctrl+C. The pipeline is stopped, and the finally blocks still run, but the first output in one of them
# ends it. So a progress line ahead of the cleanup means no cleanup: hives stay loaded, the image stays
# mounted. No exception shows that, and no mock of a progress callback that throws does either. These
# tests run the real build function in a second runspace, with output behind it as a console has, and
# stop it in the middle. DISM, reg.exe, robocopy and the ISO mount are stand-ins in that runspace.

BeforeAll {
    $script:src = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src')).Path

    # Runs in the second runspace. $state is shared with the test; "pause" says that the step to stop at is reached.
    $script:standIns = {
        function global:Suspend-Here { param($Where) if ($state.stopAt -eq $Where -and -not $state.reached.IsSet) { $state.reached.Set(); Microsoft.PowerShell.Utility\Start-Sleep -Seconds 600 } }
        function global:Start-Sleep { }
        # DISM: one mount, which it does not let go of while a hive of the image is loaded.
        function global:Get-WindowsImage { [CmdletBinding()] param($ImagePath, $Index, [switch]$Mounted) if ($Mounted) { if ($state.mounted) { [pscustomobject]@{ Path = $state.mountDir } } } else { [pscustomobject]@{ Architecture = 9 } } }
        function global:Clear-WindowsCorruptMountPoint { [CmdletBinding()] param() }
        function global:Mount-WindowsImage {
            [CmdletBinding()] param($ImagePath, $Index, $Path)
            $state.mounted = Split-Path -Leaf ($ImagePath -replace '\\', '/')
            Suspend-Here "mount $($state.mounted)"
        }
        function global:Dismount-WindowsImage {
            [CmdletBinding()] param($Path, [switch]$Save, [switch]$Discard)
            if ($state.hives.Count) { throw 'the directory could not be completely unmounted' }
            $state.log.Enqueue("$(if ($Save) { 'save' } else { 'discard' }) $($state.mounted), image file there: $(Test-Path -LiteralPath (Join-Path $state.sourceDir "sources/$($state.mounted)"))")
            $state.mounted = $null
        }
        & (Get-Module Tiny11.Hives) {
            # The first of them, in the order of this process: the others have to go after it.
            if ($state.stuckHive -eq 'first') { $state.stuckHive = "HKLM\z$(@($HiveMap.Keys)[0])" }
            function script:Invoke-RegCommand {
                param([Parameter(ValueFromRemainingArguments)][string[]]$RegArgs)
                if ($RegArgs[0] -eq 'load') { $state.hives[$RegArgs[1]] = 1 }
                if ($RegArgs[0] -eq 'unload') { if ($RegArgs[1] -eq $state.stuckHive) { throw 'Access is denied.' }; $state.hives.Remove($RegArgs[1]) }
            }
            function script:Invoke-Tiny11RegExe {
                param([Parameter(ValueFromRemainingArguments)][string[]]$RegArgs)
                [pscustomobject]@{ ExitCode = $(if ($RegArgs[0] -eq 'query' -and $state.hives.ContainsKey($RegArgs[1])) { 0 } else { 1 }); Output = @() }
            }
        }
        function global:Enter-Tiny11BuildLock { $state.locked = $true; 'the lock' }
        function global:Exit-Tiny11BuildLock { param($Lock) $state.locked = $false }
        function global:Mount-Tiny11Source { param($InputPath) $state.iso = $true; [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $true; IsoPath = 'C:\w.iso' } }
        function global:Dismount-Tiny11Source { param($IsoPath, [bool]$MountedByUs, [bool]$ForceUnmount) $state.iso = $false }
        function global:Install-Tiny11PostBootCleanup { param($MountDir, $Catalog, $ResolvedSelections, [bool]$Enabled) }
    }

    function Invoke-StoppedBuild {
        # -StopAt: the step to stop at. -Merge: the caller merges the streams, as both build wrappers do.
        param([ValidateSet('Standard', 'Core')][string]$Mode, [string]$StopAt, [switch]$Merge, [string]$StuckHive)
        $scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $iso = Join-Path $scratch 'the iso'
        New-Item -ItemType Directory -Force -Path (Join-Path $iso 'sources') | Out-Null
        foreach ($f in 'install.wim', 'boot.wim') { Set-Content -LiteralPath (Join-Path $iso "sources/$f") -Value $f }
        $state = [hashtable]::Synchronized(@{
            stopAt = $StopAt; stuckHive = $StuckHive; reached = [System.Threading.ManualResetEventSlim]::new(); log = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
            mounted = $null; hives = [hashtable]::Synchronized(@{}); locked = $false; iso = $false; isoFiles = $iso
            mountDir  = Join-Path $scratch $(if ($Mode -eq 'Core') { 'mount' } else { 'scratchdir' })
            sourceDir = Join-Path $scratch $(if ($Mode -eq 'Core') { 'source' } else { 'tiny11' })
        })
        $build = if ($Mode -eq 'Core') { $script:coreBuild } else { $script:standardBuild }
        $ps = [powershell]::Create()
        try {
            $null = $ps.AddScript({
                param($state, $src, $scratch, $standIns, $build, [bool]$merge)
                $global:state = $state
                $env:ProgramData = $null     # no short links here
                New-PSDrive -Name Q -PSProvider FileSystem -Root $state.isoFiles -Scope Global | Out-Null
                $standIns = [scriptblock]::Create($standIns); $build = [scriptblock]::Create($build)
                if ($merge) { . $build 3>&1 | ForEach-Object { "$_" } } else { . $build }
            }).AddArgument($state).AddArgument($script:src).AddArgument($scratch).AddArgument("$($script:standIns)").AddArgument("$build").AddArgument([bool]$Merge).AddCommand('Out-Default')     # as a console; into Out-Null, output never fails
            $running = $ps.BeginInvoke()
            # Waits for the step, or for the end of a build that never gets there. The limit is for a hang.
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $state.reached.Wait(100)) {
                if ($running.IsCompleted -or $clock.Elapsed.TotalMinutes -gt 3) {
                    $why = try { $null = $ps.EndInvoke($running); 'it ended' } catch { $_.Exception.Message }
                    throw "The build did not get to '$StopAt': $why $($ps.Streams.Error)"
                }
            }
            $ps.Stop()     # returns when the finally blocks are done
        } finally { $ps.Dispose() }
        [pscustomobject]@{ State = $state; Hives = @($state.hives.Keys); Folders = @(Get-ChildItem -LiteralPath $scratch -Force | Where-Object Name -notin 'the iso', 'oscdimg-cache' | ForEach-Object Name | Sort-Object); Log = @($state.log) }
    }

    $script:standardBuild = {
        Import-Module "$src/Tiny11.Worker.psm1" -Force -Global -DisableNameChecking
        . $standIns
        function global:Resolve-Tiny11Oscdimg { param($CacheDir) 'oscdimg.exe' }
        function global:Invoke-Tiny11HostTool {
            param([string]$Name, [string[]]$Arguments)
            if ($Name -eq 'robocopy.exe') { Get-ChildItem -LiteralPath $state.isoFiles | Copy-Item -Destination $Arguments[1] -Recurse -Force }
            elseif ($Arguments -contains '/Export-Image') { Set-Content -LiteralPath (Join-Path $state.sourceDir 'sources/install2.wim') -Value 'exported' }
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }
        # Exported functions of the module itself keep their own definition inside it.
        & (Get-Module Tiny11.Worker) { function script:Resolve-Tiny11Oscdimg { param($CacheDir) 'oscdimg.exe' } }
        function global:Invoke-Tiny11ApplyActions { param($Catalog, $ResolvedSelections, $ScratchDir, $ProgressCallback, $PercentFrom, $PercentTo) Suspend-Here 'tweaks of install.wim' }
        function global:Invoke-Tiny11Action { param($Action, $ScratchDir) Suspend-Here 'tweaks of boot.wim' }
        $catalog = [pscustomobject]@{ Path = (Join-Path $scratch 'app/catalog/catalog.json'); Items = @([pscustomobject]@{ id = 'hw'; category = 'hardware-bypass'; actions = @([pscustomobject]@{ type = 'registry' }) }) }
        Invoke-Tiny11BuildPipeline -Source 'C:\w.iso' -ImageIndex 6 -ScratchDir $scratch -OutputPath (Join-Path $scratch 'the iso/out.iso') -UnmountSource $true `
            -Catalog $catalog -ResolvedSelections @{ hw = [pscustomobject]@{ ItemId = 'hw'; EffectiveState = 'apply' } } `
            -ProgressCallback { param($p) if ($p.mountActive) { Suspend-Here "marker $($state.mounted)" }; Write-Output "[$($p.phase)] $($p.step)" }
    }

    $script:coreBuild = {
        foreach ($m in 'Worker', 'Core') { Import-Module "$src/Tiny11.$m.psm1" -Force -Global -DisableNameChecking }
        . $standIns
        # These are Core's own, so they last when the pipeline loads its modules again.
        & (Get-Module Tiny11.Core) {
            function script:Clear-Tiny11StaleHives { }
            function script:Invoke-Tiny11CoreWinSxsWipe { param($ScratchDir, $Architecture) }
            function script:Install-Tiny11CorePostBootCleanup { param($MountDir, $PostBootCleanupCatalog, $PostBootCleanupResolvedSelections, $PostBootCleanupEnabled) }
            function script:Remove-Tiny11OfflineTaskRegistration { param($RelPath) }
            function script:Set-CoreRegistryTweak { param($Tweak) Suspend-Here "tweaks of $($state.mounted)" }
            function script:Start-CoreProcess {
                param($FileName, $Arguments)
                $all = $Arguments -join ' '; $code = 0; $text = ''
                if ($all -match '/Mount-Image') { $state.mounted = $(if ($all -match 'boot\.wim') { 'boot.wim' } else { 'install.wim' }) }
                elseif ($all -match '/Unmount-Image') {
                    if ($state.hives.Count) { $code = 23; $text = 'The directory could not be completely unmounted.' }
                    else { $state.log.Enqueue("$(if ($all -match '/Commit') { 'save' } else { 'discard' }) $($state.mounted)"); $state.mounted = $null }
                }
                elseif ($all -match '/Get-WimInfo') { $text = 'Architecture : x64' }
                elseif ($all -match '/DestinationImageFile:(\S.*?\.(wim|esd))( /|$)') { Set-Content -LiteralPath ($Matches[1] -replace '\\', '/') -Value 'exported' }
                [pscustomobject]@{ ExitCode = $code; Output = $text }
            }
        }
        $global:again = $true
        Invoke-Tiny11CoreBuildPipeline -Source 'C:\w.iso' -ImageIndex 6 -ScratchDir $scratch -OutputIso (Join-Path $scratch 'the iso/out.iso') -EnableNet35 $false -UnmountSource $true -ProgressCallback {
            param($p)
            if ($global:again) {
                # The pipeline has just loaded its modules again, which put the real functions back.
                $global:again = $false
                . $standIns
                & (Get-Module Tiny11.Core) {
                    function script:Mount-Tiny11Source { param($InputPath) $state.iso = $true; [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $true; IsoPath = 'C:\w.iso' } }
                    function script:Dismount-Tiny11Source { param($IsoPath, [bool]$MountedByUs, [bool]$ForceUnmount) $state.iso = $false }
                    function script:Resolve-Tiny11Oscdimg { param($CacheDir) 'oscdimg.exe' }
                }
            }
            if ($p.mountActive) { Suspend-Here "marker $($state.mounted)" }
            Write-Output "[$($p.phase)] $($p.step)"
        }
    }
}

Describe 'Ctrl+C in a Standard build' {
    It 'leaves no hive, no mount, no work folder and no lock when it comes <When>' -ForEach @(
        @{ When = 'during the tweaks of install.wim'; StopAt = 'tweaks of install.wim'; Image = 'install.wim' }
        @{ When = 'during the tweaks of boot.wim';    StopAt = 'tweaks of boot.wim';    Image = 'boot.wim' }
        @{ When = 'while DISM mounts install.wim';    StopAt = 'mount install.wim';     Image = 'install.wim' }
        @{ When = 'while DISM mounts boot.wim';       StopAt = 'mount boot.wim';        Image = 'boot.wim' }
        @{ When = 'right after install.wim is mounted'; StopAt = 'marker install.wim';  Image = 'install.wim' }
    ) {
        foreach ($merge in $false, $true) {
            $r = Invoke-StoppedBuild -Mode Standard -StopAt $StopAt -Merge:$merge
            $r.Hives | Should -BeNullOrEmpty
            $r.State.mounted | Should -BeNullOrEmpty
            $r.Log[-1] | Should -Be "discard $Image, image file there: True"
            $r.Folders | Should -BeNullOrEmpty
            $r.State.iso, $r.State.locked | Should -Be @($false, $false)
        }
    }
    It 'unloads the other hives, and keeps what the cleanup needs, when one hive stays' {
        # The warning about it must not end the block, also where a warning is output.
        $r = Invoke-StoppedBuild -Mode Standard -StopAt 'tweaks of install.wim' -Merge -StuckHive 'first'
        $r.Hives | Should -BeLike 'HKLM\z*'
        $r.Hives | Should -Be $r.State.stuckHive
        $r.State.mounted | Should -Be 'install.wim'
        $r.Folders | Should -Be @('scratchdir', 'scratchdir.tiny11', 'tiny11', 'tiny11.tiny11')
        $r.State.iso, $r.State.locked | Should -Be @($false, $false)
    }
}

Describe 'Ctrl+C in a Core build' {
    It 'leaves no hive and no mount when it comes at the <StopAt>, and the folders for the cleanup' -ForEach @(
        @{ StopAt = 'tweaks of install.wim'; Image = 'install.wim' }, @{ StopAt = 'tweaks of boot.wim'; Image = 'boot.wim' }
        @{ StopAt = 'marker install.wim'; Image = 'install.wim' }, @{ StopAt = 'marker boot.wim'; Image = 'boot.wim' }
    ) {
        foreach ($merge in $false, $true) {
            $r = Invoke-StoppedBuild -Mode Core -StopAt $StopAt -Merge:$merge
            $r.Hives | Should -BeNullOrEmpty
            $r.State.mounted | Should -BeNullOrEmpty
            $r.Log[-1] | Should -Be "discard $Image"
            $r.Folders | Should -Be @('mount', 'mount.tiny11', 'source', 'source.tiny11')
            $r.State.iso | Should -BeFalse
        }
    }
}

Describe 'The finally blocks of both pipelines' {
    It '<File>: do all their work before the first thing they say' -ForEach @(@{ File = 'Tiny11.Worker.psm1'; AtLeast = 5 }, @{ File = 'Tiny11.Core.psm1'; AtLeast = 4 }) {
        # The tests above see only the outcome, and a second discard at the end of a Standard build covers
        # for one that was skipped. This one holds the rule for each block.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:src $File), [ref]$null, [ref]$null)
        $isCommand = { param($n) $n -is [System.Management.Automation.Language.CommandAst] }
        $says = '^(& \$(progress|ProgressCallback)|Write-)'
        $blocks = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Finally }, $true) | ForEach-Object Finally |
            Where-Object { $_.Extent.Text -match 'Dismount-|Exit-Tiny11BuildLock' })
        $blocks.Count | Should -BeGreaterOrEqual $AtLeast
        foreach ($block in $blocks) {
            $commands = @($block.FindAll($isCommand, $true))
            $first = $commands | Where-Object { $_.Extent.Text -match $says } | Select-Object -First 1
            if (-not $first) { continue }
            $after = @($commands | Where-Object { $_.Extent.StartOffset -gt $first.Extent.StartOffset -and $_.Extent.Text -notmatch $says } | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Extent.Text)" })
            $after | Should -BeNullOrEmpty -Because "line $($first.Extent.StartLineNumber) says something first"
        }
    }
}
