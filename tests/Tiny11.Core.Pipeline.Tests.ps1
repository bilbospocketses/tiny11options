# Runs the real Invoke-Tiny11CoreBuildPipeline with stand-ins for Windows itself: the ISO
# mount, dism/takeown/icacls (Start-CoreProcess), reg.exe and oscdimg. $script:sim holds the
# state they share, so a test reads what the build left behind and not how the source looks.
Describe 'Invoke-Tiny11CoreBuildPipeline' {
    BeforeAll {
        # Worker first: the mocks below need the commands that the pipeline itself loads later.
        foreach ($m in 'Tiny11.Worker', 'Tiny11.Core') { Import-Module (Resolve-Path (Join-Path $PSScriptRoot '..' 'src' "$m.psm1")).Path -Force -Global -DisableNameChecking }

        Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
        $script:iso = Join-Path $TestDrive 'iso'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:iso 'sources') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:iso 'sources/install.wim') -Value 'iso install.wim'
        Set-Content -LiteralPath (Join-Path $script:iso 'sources/boot.wim') -Value 'iso boot.wim'
        New-PSDrive -Name Q -PSProvider FileSystem -Root $script:iso -Scope Global | Out-Null

        # The pipeline reloads its modules, which drops mocks inside them, so the two DISM
        # cmdlets that Tiny11.Wim calls are replaced by functions: a function wins over a cmdlet.
        $script:savedFunctions = @{}
        foreach ($n in 'Get-WindowsImage', 'Dismount-WindowsImage') {
            $before = Get-Command -Name $n -CommandType Function -ErrorAction SilentlyContinue
            $script:savedFunctions[$n] = if ($before) { $before.ScriptBlock }
        }
        $global:Tiny11TestMounts = @()
        function global:Get-WindowsImage { [CmdletBinding()] param($ImagePath, $Index, [switch]$Mounted) if ($Mounted) { @($global:Tiny11TestMounts | ForEach-Object { [pscustomobject]@{ Path = $_ } }) } }
        function global:Dismount-WindowsImage { [CmdletBinding()] param($Path, [switch]$Save, [switch]$Discard) $global:Tiny11TestMounts = @() }

        function Invoke-Sim {
            param([hashtable]$With = @{})
            $p = @{
                Source = 'C:\w.iso'; ImageIndex = 6; ScratchDir = $script:scratch; OutputIso = $script:out; EnableNet35 = $false; UnmountSource = $true
                Catalog = [pscustomobject]@{ Items = @() }; ResolvedSelections = @{ x = 1 }
                ProgressCallback = { param($m) $script:sim.markers.Add($m) }
            }
            foreach ($k in $With.Keys) { $p[$k] = $With[$k] }
            $script:sim.error = $null
            try { Invoke-Tiny11CoreBuildPipeline @p -WarningAction SilentlyContinue -WarningVariable script:warnings | Out-Null } catch { $script:sim.error = $_.Exception.Message }
        }
        function Get-MountStates { @($script:sim.markers | Where-Object { $_.phase -eq 'mount-state' }) }
    }
    AfterAll {
        Remove-PSDrive -Name Q -Scope Global -Force
        foreach ($n in $script:savedFunctions.Keys) {
            # Without "global:": with it, Remove-Item removes nothing and reports no error.
            Remove-Item "function:$n"
            if ($script:savedFunctions[$n]) { Set-Item "function:global:$n" -Value $script:savedFunctions[$n] }
            $left = Get-Command -Name $n -CommandType Function -ErrorAction SilentlyContinue
            if ($left -and $left.Definition -match 'Tiny11TestMounts') {
                $problem = "The stand-in for $n is still there, and every later test file would use it."
                Write-Host $problem     # written out here too; Pester 6.3.0 also reports the message of a throw in AfterAll
                throw $problem
            }
        }
        Remove-Variable -Name Tiny11TestMounts -Scope Global
    }

    BeforeEach {
        $script:scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:scratch | Out-Null
        $script:source = Join-Path $script:scratch 'source'
        $script:mount  = Join-Path $script:scratch 'mount'
        $script:out    = Join-Path $script:scratch 'out/core.iso'
        $script:logFile = Join-Path $script:scratch 'core.log'
        Set-Tiny11CoreLogPath -Path $script:logFile
        $global:Tiny11TestMounts = @()
        $script:sim = @{
            markers = [System.Collections.Generic.List[object]]::new(); log = [System.Collections.Generic.List[string]]::new()
            reg = [System.Collections.Generic.List[string]]::new()
            mounted = $null; hives = $false; error = $null; isoFiles = $null; sxsAtCommit = $null
            fail = @{}              # what DISM refuses: 'commit install.wim', 'discard', 'appx', 'wiminfo' ...
            failReg = $null; failHiveLoad = $false; arch = 'x64'
            apps = @('Microsoft.BingNews_4.5_x64')
            onMount = $null         # what else is in the image: runs when install.wim gets mounted
        }

        Mock -ModuleName Tiny11.Core Start-Sleep { }
        Mock -ModuleName Tiny11.Core Clear-Tiny11StaleHives { }
        Mock -ModuleName Tiny11.Core Clear-WindowsCorruptMountPoint { }
        Mock -ModuleName Tiny11.Core Get-Tiny11TakeownYes { 'Y' }
        Mock -ModuleName Tiny11.Core Mount-Tiny11Source { $script:sim.log.Add('mount-source'); [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $true; IsoPath = 'C:\w.iso' } }
        Mock -ModuleName Tiny11.Core Dismount-Tiny11Source { $script:sim.log.Add('dismount-source') }
        Mock -ModuleName Tiny11.Core Resolve-Tiny11Oscdimg { $script:sim.log.Add('oscdimg-resolve'); 'oscdimg.exe' }
        Mock -ModuleName Tiny11.Core Invoke-Tiny11Oscdimg {
            $script:sim.isoFiles = @(Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force | ForEach-Object Name)
            $script:sim.outDirThere = Test-Path -LiteralPath (Split-Path -Parent $OutputPath)
        }
        Mock -ModuleName Tiny11.Core Assert-Tiny11WimIntegrity { $script:sim.log.Add("integrity $(Split-Path -Leaf $ImagePath) $Index") }
        Mock -ModuleName Tiny11.Core Install-Tiny11CorePostBootCleanup { }
        Mock -ModuleName Tiny11.Core Remove-Tiny11OfflineTaskRegistration { $script:sim.log.Add("unregister $RelPath hives=$($script:sim.hives)") }
        Mock -ModuleName Tiny11.Core Mount-Tiny11AllHives { $script:sim.hives = $true; if ($script:sim.failHiveLoad) { throw 'reg load refused' } }
        Mock -ModuleName Tiny11.Core Dismount-Tiny11AllHives { $script:sim.hives = $false }
        Mock -ModuleName Tiny11.Core Invoke-Tiny11RegExe { [pscustomobject]@{ ExitCode = $(if ($script:sim.absent -and $RegArgs[1] -like $script:sim.absent) { 1 } else { 0 }); Output = @() } }
        Mock -ModuleName Tiny11.Core Invoke-RegCommand {
            $line = "$($script:sim.mounted): $($RegArgs -join ' ')"
            $script:sim.reg.Add($line)
            if ($script:sim.failReg -and $line -like $script:sim.failReg) { throw "reg.exe failed (exit 1): $line" }
        }
        Mock -ModuleName Tiny11.Core Start-CoreProcess {
            $all = "$FileName $($Arguments -join ' ')"
            $script:sim.log.Add($all)
            $value = { param($name) ($Arguments | Where-Object { $_ -like "${name}:*" } | Select-Object -First 1) -replace "^${name}:" }
            if ($FileName -eq 'robocopy.exe') { return (Invoke-RobocopyStandIn -Arguments $Arguments) }
            $code = 0; $text = ''
            $refuse = { param($key) if ($script:sim.fail[$key]) { $script:sim.fail[$key]--; $true } else { $false } }
            switch -Wildcard ($all) {
                '*/Mount-Image*' {
                    $script:sim.mounted = Split-Path -Leaf ((& $value '/ImageFile') -replace '\\', '/')
                    foreach ($d in 'Catalogs', 'Manifests', "$(if ($script:sim.arch -eq 'x64') { 'amd64' } else { 'arm64' })_microsoft-windows-servicingstack_31bf3856ad364e35_10.0.1", 'amd64_junk_1') {
                        New-Item -ItemType Directory -Force -Path (Join-Path $script:mount "Windows/WinSxS/$d") | Out-Null
                    }
                    if ($script:sim.onMount -and $script:sim.mounted -eq 'install.wim') { & $script:sim.onMount }
                }
                '*/Unmount-Image*' {
                    $verb = if ($Arguments -contains '/Commit') { 'commit' } else { 'discard' }
                    if ($script:sim.hives) { $code = 23; $text = 'The directory could not be completely unmounted.' }
                    elseif ((& $refuse "$verb $($script:sim.mounted)") -or (& $refuse $verb)) { $code = 32; $text = 'The file is being used by another process.' }
                    else {
                        if ($verb -eq 'commit' -and $script:sim.mounted -eq 'install.wim') { $script:sim.sxsAtCommit = @(Get-ChildItem -LiteralPath (Join-Path $script:mount 'Windows/WinSxS')).Name }
                        Get-ChildItem -LiteralPath $script:mount -Force | Remove-Item -Recurse -Force
                        $script:sim.mounted = $null
                    }
                }
                '*/Get-WimInfo*' { if (& $refuse 'wiminfo') { $code = 32 } else { $text = $(if ($script:sim.arch) { "Architecture : $($script:sim.arch)" } else { 'no such line' }) } }
                '*/Get-Intl*' { $text = 'Default system UI language : en-US' }
                '*/Get-ProvisionedAppxPackages*' { if (& $refuse 'appx') { $code = 1726; $text = 'The remote procedure call failed.' } else { $text = "DisplayName : x`nPackageName : " + ($script:sim.apps -join "`nPackageName : ") } }
                '*/Export-Image*' {
                    $destination = (& $value '/DestinationImageFile') -replace '\\', '/'
                    if (Test-Path -LiteralPath $destination) { $script:sim.log.Add('EXPORT INTO AN EXISTING FILE') }
                    Add-Content -LiteralPath $destination -Value 'exported'
                }
            }
            [pscustomobject]@{ ExitCode = $code; Output = $text }
        }
    }

    It 'builds, and leaves no mount and no hive' {
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.markers[-1].phase | Should -Be 'complete'
        $script:sim.mounted, $script:sim.hives | Should -Be @($null, $false)
        (Get-MountStates)[-1].mountActive | Should -BeFalse
        $script:sim.sxsAtCommit | Should -Not -Contain 'amd64_junk_1'
        $script:sim.sxsAtCommit | Should -Contain 'amd64_microsoft-windows-servicingstack_31bf3856ad364e35_10.0.1'
    }
    It 'keeps its marker files out of the ISO' {
        Invoke-Sim
        "$($script:source).tiny11" | Should -Exist
        $script:sim.isoFiles | Should -Contain 'boot.wim'
        $script:sim.isoFiles | Where-Object { $_ -like '*.tiny11' } | Should -BeNullOrEmpty
    }
    It 'refuses an output path that is another name for a place in "source", also when that folder is not there yet' {
        # As with a drive made by subst: the names say nothing, and Windows says where it leads only once the folder is there.
        $alias = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $alias -Target $script:scratch | Out-Null
        Mock -ModuleName Tiny11.Core Invoke-Tiny11Oscdimg { $script:sim.log.Add('oscdimg'); Set-Content -LiteralPath $OutputPath -Value 'the build' }
        Invoke-Sim -With @{ OutputIso = (Join-Path $alias 'source/new.iso') }
        $script:sim.error | Should -Match "The output ISO '.*new\.iso' is inside '.*source', a folder the build deletes"
        $script:sim.log | Should -Not -Contain 'mount-source'
        $script:sim.log | Should -Not -Contain 'oscdimg'
        # As at every other stop of a Core build: its folders stay, marked, for the cleanup or the next build. Nothing is in them.
        "$($script:source).tiny11", "$($script:mount).tiny11" | Should -Exist
        @(Get-ChildItem -LiteralPath $script:source, $script:mount -Force) | Should -BeNullOrEmpty
    }
    It 'leaves the user''s ISO alone when <Kind> leads to it in "source" of an earlier build, as the <Role>' -ForEach @(
        @{ Kind = 'a folder link'; Role = 'source' }, @{ Kind = 'a folder link'; Role = 'output' }, @{ Kind = 'a mapped network drive'; Role = 'source' }, @{ Kind = 'a mapped network drive'; Role = 'output' }
    ) {
        $dir = Join-Path $script:scratch 'source'
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath "$dir.tiny11" -Value 'of an earlier build'
        [System.IO.File]::WriteAllText((Join-Path $dir 'mine.iso'), 'the ISO of the user')
        $other = New-OtherFolderName -Kind $Kind -Folder $script:scratch
        try {
            $mine = [System.IO.Path]::Combine($other.Path, 'source/mine.iso')
            $mine | Should -Exist
            $ask = if ($Role -eq 'source') { @{ Source = $mine } } else { @{ OutputIso = $mine } }
            Invoke-Sim -With $ask
        } finally { & $other.Undo }
        $script:sim.error | Should -Match "The $Role ISO '.*mine\.iso' is inside '.*source', a folder the build deletes"
        [System.IO.File]::ReadAllText((Join-Path $dir 'mine.iso')) | Should -Be 'the ISO of the user'
    }
    It 'refuses a "<Folder>" folder that holds the user''s own files, before it writes to it' -ForEach @(@{ Folder = 'source' }, @{ Folder = 'mount' }) {
        $mine = Join-Path $script:scratch "$Folder/repos/Program.cs"
        New-Item -ItemType File -Force -Path $mine -Value 'user data' | Out-Null
        Invoke-Sim
        $script:sim.error | Should -Match 'not created by this version of tiny11options'
        Get-Content -LiteralPath $mine | Should -Be 'user data'
        @(Get-ChildItem -LiteralPath (Join-Path $script:scratch $Folder) -Force).Name | Should -Be 'repos'
        $script:sim.log | Should -BeNullOrEmpty
    }
    It 'ships nothing of the previous build in the same scratch folder (<Name>)' -ForEach @(@{ Name = 'normal, then fast'; Fast = $true }, @{ Name = 'normal, then normal'; Fast = $false }) {
        Invoke-Sim
        Join-Path $script:source 'sources/install.esd' | Should -Exist
        Invoke-Sim -With @{ FastBuild = $Fast }
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.log | Should -Not -Contain 'EXPORT INTO AN EXISTING FILE'
        @($script:sim.isoFiles | Where-Object { $_ -like 'install.*' }) | Should -Be $(if ($Fast) { 'install.wim' } else { 'install.esd' })
    }
    It 'refuses a source with install.wim and <Other>, before anything is copied' -ForEach @(@{ Other = 'install.esd' }, @{ Other = 'install.swm' }) {
        $second = Join-Path $script:iso "sources/$Other"
        Set-Content -LiteralPath $second -Value 'another image'
        try { Invoke-Sim } finally { Remove-Item -LiteralPath $second }
        $script:sim.error | Should -Match "more than one Windows image.*install\.wim and $([regex]::Escape($Other))"
        @(Get-ChildItem -LiteralPath $script:source, $script:mount -Force) | Should -BeNullOrEmpty
        $script:sim.isoFiles | Should -BeNullOrEmpty
        $script:sim.log | Should -Contain 'dismount-source'
    }
    It 'resolves oscdimg and creates the output folder before the source is copied' {
        Invoke-Sim
        $script:sim.log.IndexOf('oscdimg-resolve') | Should -BeLessThan $script:sim.log.IndexOf('mount-source')
        $script:sim.outDirThere | Should -BeTrue
    }
    It 'refuses to write over the source ISO, before it mounts or copies anything' {
        $isos = New-Item -ItemType Directory -Path (Join-Path $script:scratch 'isos')
        $source = Join-Path $isos.FullName 'Win11.iso'
        [System.IO.File]::WriteAllText($source, 'the ISO of the user')
        New-Item -ItemType Directory -Path (Join-Path $isos.FullName 'x') | Out-Null
        Mock -ModuleName Tiny11.Core Invoke-Tiny11Oscdimg { $script:sim.log.Add('oscdimg'); [System.IO.File]::WriteAllText($OutputPath, 'the build') }
        Invoke-Sim -With @{ Source = $source; OutputIso = (Join-Path (Join-Path (Join-Path $isos.FullName 'x') '..') 'Win11.iso') }
        [System.IO.File]::ReadAllText($source) | Should -Be 'the ISO of the user'
        $script:sim.error | Should -BeLike "The output ISO '$source' is the source ISO '$source'*"
        $script:sim.log | Should -Not -Contain 'oscdimg'
        $script:sim.log | Should -Not -Contain 'mount-source'
    }
    It 'builds beside the source ISO: <What>' -ForEach @(@{ What = 'a new file'; Before = $null }, @{ What = 'over an earlier build'; Before = 'an earlier build' }) {
        $isos = New-Item -ItemType Directory -Path (Join-Path $script:scratch 'isos')
        $source = Join-Path $isos.FullName 'Win11.iso'; $output = Join-Path $isos.FullName 'tiny11.iso'
        [System.IO.File]::WriteAllText($source, 'the ISO of the user')
        if ($Before) { [System.IO.File]::WriteAllText($output, $Before) }
        Mock -ModuleName Tiny11.Core Invoke-Tiny11Oscdimg { [System.IO.File]::WriteAllText($OutputPath, 'the build') }
        Invoke-Sim -With @{ Source = $source; OutputIso = $output }
        $script:sim.error | Should -BeNullOrEmpty
        [System.IO.File]::ReadAllText($output) | Should -Be 'the build'
        [System.IO.File]::ReadAllText($source) | Should -Be 'the ISO of the user'
    }
    It 'leaves the user''s ISO alone when it lies in a folder "<Folder>" of an earlier build, as the <Role>' -ForEach @(
        @{ Folder = 'source'; Role = 'source' }, @{ Folder = 'source'; Role = 'output' }, @{ Folder = 'mount'; Role = 'source' }, @{ Folder = 'mount'; Role = 'output' }
    ) {
        $dir = Join-Path $script:scratch $Folder
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath "$dir.tiny11" -Value 'of an earlier build'
        $mine = Join-Path $dir 'mine.iso'
        [System.IO.File]::WriteAllText($mine, 'the ISO of the user')
        $ask = if ($Role -eq 'source') { @{ Source = $mine } } else { @{ OutputIso = $mine } }
        Invoke-Sim -With $ask
        $mine | Should -Exist
        [System.IO.File]::ReadAllText($mine) | Should -Be 'the ISO of the user'
        $script:sim.error | Should -Match "The $Role ISO '.*mine\.iso' is inside '.*$Folder', a folder the build deletes"
        $script:sim.log | Should -Not -Contain 'mount-source'
    }
    It 'refuses an output path that is a folder, before anything is mounted or copied: <What>' -ForEach @(
        @{ What = 'it ends in a slash';   Output = 'new/'; Says = 'is a folder' }
        @{ What = 'the folder is there';  Output = 'isos'; Says = 'is a folder' }
        @{ What = 'a work folder, which is not there yet'; Output = 'mount'; Says = 'is itself a folder the build deletes' }
    ) {
        New-Item -ItemType Directory -Path (Join-Path $script:scratch 'isos') | Out-Null
        Invoke-Sim -With @{ OutputIso = "$($script:scratch)/$Output" }
        $script:sim.error | Should -Match "$($Output.TrimEnd('/'))[\\/]?' $Says.*add a file name, such as tiny11\.iso"
        $script:sim.log | Should -Not -Contain 'mount-source'
        $script:sim.log | Should -Not -Contain 'robocopy.exe'
        @(Get-ChildItem -LiteralPath (Join-Path $script:scratch 'isos')) | Should -BeNullOrEmpty
        Join-Path $script:scratch 'new' | Should -Not -Exist
    }
    It 'says before it starts that there is no room for both ISOs, and touches nothing' {
        $old = Join-Path $script:scratch 'source/of-an-earlier-build.txt'
        New-Item -ItemType File -Force -Path $old -Value 'x' | Out-Null
        Set-Content -LiteralPath (Join-Path $script:scratch 'source.tiny11') -Value 'ours'
        Mock -ModuleName Tiny11.Core Assert-Tiny11OutputSpace { $script:sim.space = "$Source|$OutputPath|$TreeDir"; throw 'no room for both' }
        Invoke-Sim
        $script:sim.error | Should -Be 'no room for both'
        $script:sim.space | Should -Be "C:\w.iso|$($script:out)|$(Join-Path $script:scratch 'source')"
        $script:sim.log | Should -Not -Contain 'mount-source'
        $old | Should -Exist
        Split-Path -Parent $script:out | Should -Not -Exist
    }
    It 'takes a drive letter as the source' {
        Mock -ModuleName Tiny11.Core Mount-Tiny11Source { [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $false; IsoPath = $null } }
        Invoke-Sim -With @{ Source = 'Q' }
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.log | Should -Not -Contain 'dismount-source'
    }
    It 'unmounts the source ISO only when asked to (UnmountSource <Unmount>)' -ForEach @(@{ Unmount = $true }, @{ Unmount = $false }) {
        Mock -ModuleName Tiny11.Core Dismount-DiskImage { $script:sim.log.Add('dismount-source') }
        Invoke-Sim -With @{ UnmountSource = $Unmount }
        ($script:sim.log -contains 'dismount-source') | Should -Be $Unmount
    }
    It 'unloads the hives and discards the image when a hive load fails half-way' {
        $script:sim.failHiveLoad = $true
        Invoke-Sim
        $script:sim.error | Should -Match 'reg load refused'
        $script:sim.hives, $script:sim.mounted | Should -Be @($false, $null)
        (Get-MountStates)[-1].mountActive | Should -BeFalse
    }
    It 'retries a commit of <Image> that fails twice' -ForEach @(@{ Image = 'install.wim' }, @{ Image = 'boot.wim' }) {
        $script:sim.fail["commit $Image"] = 2
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.markers[-1].phase | Should -Be 'complete'
    }
    It 'fails when <Image> cannot be committed, and discards it' -ForEach @(@{ Image = 'install.wim' }, @{ Image = 'boot.wim' }) {
        $script:sim.fail["commit $Image"] = 99
        Invoke-Sim
        $script:sim.error | Should -Match "$([regex]::Escape($Image)) could not be saved.*being used by another process"
        $script:sim.mounted | Should -BeNullOrEmpty
        (Get-MountStates)[-1].mountActive | Should -BeFalse
        $script:sim.markers.phase | Should -Not -Contain 'complete'
    }
    It 'says that <Image> is still mounted, and where, when DISM never lets go' -ForEach @(@{ Image = 'install.wim' }, @{ Image = 'boot.wim' }) {
        $script:sim.fail["commit $Image"] = 99; $script:sim.fail['discard'] = 99
        Invoke-Sim
        $last = (Get-MountStates)[-1]
        $last.mountActive | Should -BeTrue
        $last.mountDir, $last.sourceDir | Should -Be @($script:mount, $script:source)
    }
    It 'discards boot.wim, and does not commit it, when its tweaks fail' {
        $script:sim.failReg = 'boot.wim: add *LabConfig*'
        Invoke-Sim
        $script:sim.error | Should -Match 'LabConfig'
        $script:sim.mounted, $script:sim.hives | Should -Be @($null, $false)
        @($script:sim.log | Where-Object { $_ -like '*/Unmount-Image*/Commit*' }).Count | Should -Be 1   # install.wim's
    }
    It 'stops when a registry write is refused: <Name>' -ForEach @(
        @{ Name = 'a Defender service'; Pattern = 'install.wim: add *WinDefend*' }
        @{ Name = 'the Setup command line in boot.wim'; Pattern = 'boot.wim: add *CmdLine*' }
        @{ Name = 'the delete of a key that is there'; Pattern = 'install.wim: delete *UsoSvc*' }
    ) {
        $script:sim.failReg = $Pattern
        Invoke-Sim
        $script:sim.error | Should -Match 'reg\.exe failed'
        $script:sim.markers.phase | Should -Not -Contain 'complete'
        $script:sim.mounted, $script:sim.hives | Should -Be @($null, $false)
    }
    It 'does not try to delete a key the image does not have' {
        $script:sim.absent = '*UsoSvc*'
        $script:sim.failReg = 'install.wim: delete *UsoSvc*'
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
    }
    It 'stops when the app listing fails, instead of removing nothing' {
        $script:sim.fail['appx'] = 1
        Invoke-Sim
        $script:sim.error | Should -Match 'Get-ProvisionedAppxPackages.*1726.*remote procedure call'
    }
    Context 'when the catalog names apps, Paint among them, which Core''s own list does not have' {
        BeforeEach {
            # As in the tests of the Standard build: a DISM that refuses to list the apps while a hive of the image is loaded.
            $script:sim.apps = 'Microsoft.BingNews_4.5_x64', 'Microsoft.Paint_11.2_x64', 'Microsoft.WindowsStore_22.1_x64'
            $script:sim.stuck = $null; $script:sim.lists = 0; $script:sim.cut = $false; $script:sim.refuse = $null
            $script:withApps = @{
                Catalog = [pscustomobject]@{ Items = @(
                    [pscustomobject]@{ id = 'tweak'; actions = @([pscustomobject]@{ type = 'registry' }) }
                    [pscustomobject]@{ id = 'news';  actions = @([pscustomobject]@{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.BingNews' }) }
                    [pscustomobject]@{ id = 'paint'; actions = @([pscustomobject]@{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.Paint' }) }
                ) }
                ResolvedSelections = @{ tweak = @{ EffectiveState = 'apply' }; news = @{ EffectiveState = 'apply' }; paint = @{ EffectiveState = 'apply' } }
                ProgressCallback = {
                    param($m)
                    $script:sim.markers.Add($m)
                    if ($script:sim.markers.Count -gt 1) { return }
                    # At the first progress line: the pipeline has just loaded these modules again, which drops mocks in them.
                    Mock -ModuleName Tiny11.Actions Invoke-RegistryAction { $script:sim.log.Add("catalog tweak, hives=$($script:sim.hives)") }
                    Mock -ModuleName Tiny11.Actions.ProvisionedAppx Invoke-Tiny11HostTool {
                        if ($script:sim.hives) { return [pscustomobject]@{ ExitCode = 32; Output = @('Error: 32', 'An initialization error occurred.') } }     # measured
                        $asked = "$($Arguments | Where-Object { $_ -like '/PackageName:*' })" -replace '^/PackageName:'
                        if ($asked -and $asked -eq $script:sim.refuse) { return [pscustomobject]@{ ExitCode = 5; Output = @('Access is denied.') } }
                        if ($asked -and $asked -ne $script:sim.stuck) { $script:sim.apps = @($script:sim.apps | Where-Object { $_ -ne $asked }) }
                        if (-not $asked) { $script:sim.lists++ }
                        [pscustomobject]@{ ExitCode = 0; Output = @(if (-not $asked -and -not ($script:sim.cut -and $script:sim.lists -eq 2)) { $script:sim.apps | ForEach-Object { "PackageName : $_" } }) }
                    }
                }
            }
        }
        It 'removes them from the image while no hive is loaded, and applies the rest while they are' {
            Invoke-Sim -With $script:withApps
            $script:sim.error | Should -BeNullOrEmpty
            $script:sim.apps | Should -Be 'Microsoft.WindowsStore_22.1_x64'
            @($script:sim.log | Where-Object { $_ -like 'catalog *' }) | Should -Be 'catalog tweak, hives=True'
            @($script:sim.log | Where-Object { $_ -like '*/Commit*' }) | Should -Not -BeNullOrEmpty
            $percents = @($script:sim.markers | ForEach-Object { $_.percent })
            $percents | Should -Be @($percents | Sort-Object)
        }
        It 'stops, and saves nothing, when one is still there although DISM reported its removal' {
            $script:sim.stuck = 'Microsoft.Paint_11.2_x64'
            Invoke-Sim -With $script:withApps
            $script:sim.error | Should -Match 'still in the image.*: Microsoft\.Paint_11\.2_x64\. Try the build again\. To keep the app, build in Standard mode: a Core build always removes it\.$'
            @($script:sim.log | Where-Object { $_ -like '*/Commit*' }) | Should -BeNullOrEmpty
            $script:sim.mounted | Should -BeNullOrEmpty
        }
        It 'puts an app that is not in the image into the build log, and warns when it seems to be there under a new name' {
            $script:sim.apps += 'MicrosoftWindows.CrossDevice_1.0_x64'
            $script:withApps.Catalog.Items += [pscustomobject]@{ id = 'cross'; actions = @([pscustomobject]@{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.Windows.CrossDevice' }) }
            $script:withApps.ResolvedSelections.cross = @{ EffectiveState = 'apply' }
            Invoke-Sim -With $script:withApps
            $script:sim.error | Should -BeNullOrEmpty
            Get-Content -LiteralPath $script:logFile -Raw | Should -Match 'Selected, but not in this edition of Windows \(1\): Microsoft\.Windows\.CrossDevice'
            @($script:warnings | ForEach-Object { "$_" } | Select-Object -Unique) | Should -Contain "'cross' (Microsoft.Windows.CrossDevice) is not in this image, but MicrosoftWindows.CrossDevice is. It may be the same app under a new name, and it is not removed."
        }
        It 'stops, saves nothing, and says what to do in Core, when DISM refuses to remove one' {
            $script:sim.refuse = 'Microsoft.Paint_11.2_x64'
            Invoke-Sim -With $script:withApps
            $script:sim.error | Should -BeLike "'paint' could not be removed from the image. Try the build again. To keep the app, build in Standard mode: a Core build always removes it. DISM said: *Microsoft.Paint_11.2_x64 (exit 5): Access is denied."
            @($script:sim.log | Where-Object { $_ -like '*/Commit*' }) | Should -BeNullOrEmpty
            $script:sim.mounted | Should -BeNullOrEmpty
        }
        It 'stops, and saves nothing, when DISM lists nothing after the removal, although an app was to stay' {
            $script:sim.cut = $true
            Invoke-Sim -With $script:withApps
            $script:sim.error | Should -Match 'not whole.*\(1\): Microsoft\.WindowsStore_22\.1_x64$'
            @($script:sim.log | Where-Object { $_ -like '*/Commit*' }) | Should -BeNullOrEmpty
            $script:sim.mounted | Should -BeNullOrEmpty
        }
    }
    It 'removes the listed apps through the logged DISM wrapper' {
        Invoke-Sim
        @($script:sim.log | Where-Object { $_ -like '*/Remove-ProvisionedAppxPackage /PackageName:Microsoft.BingNews_4.5_x64' }).Count | Should -Be 1
    }
    It 'stops, and saves nothing, when <Link> in the image is a link to a folder of this PC' -ForEach @(
        @{ Link = 'Program Files (x86)/Microsoft'; File = 'Edge/msedge.exe' }
        @{ Link = 'Windows/System32/Recovery';     File = 'winre.wim' }
        @{ Link = 'Windows/System32/Tasks';        File = 'Microsoft/Windows/Chkdsk/Proxy' }
    ) {
        $pc = Join-Path $script:scratch 'host'
        New-Item -ItemType File -Force -Path (Join-Path $pc $File) -Value 'host data' | Out-Null
        $mount = $script:mount
        $script:sim.onMount = {
            $at = Join-Path $mount $Link
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $at) | Out-Null
            New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $at -Target $pc | Out-Null
        }.GetNewClosure()
        Invoke-Sim
        $script:sim.error | Should -Match 'is a link to .*nothing behind it was touched'
        Get-Content -LiteralPath (Join-Path $pc $File) | Should -Be 'host data'
        @($script:sim.log | Where-Object { $_ -like '*/Commit*' }) | Should -BeNullOrEmpty
        $script:sim.mounted | Should -BeNullOrEmpty
    }
    It 'empties winre.wim without touching a file of this PC that it is a link to' {
        $pcFile = Join-Path $script:scratch 'host.wim'
        Set-Content -LiteralPath $pcFile -Value 'host data'
        $winre = Join-Path $script:mount 'Windows/System32/Recovery/winre.wim'
        $script:sim.onMount = {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $winre) | Out-Null
            New-Item -ItemType SymbolicLink -Path $winre -Target $pcFile | Out-Null
        }.GetNewClosure()
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        @($script:sim.log | Where-Object { $_ -match '^(takeown|icacls)' -and $_ -match 'winre\.wim' }) | Should -BeNullOrEmpty
        Get-Content -LiteralPath $pcFile | Should -Be 'host data'
    }
    It 'leaves an app whose name only begins with, or contains, one on the list' {
        $script:sim.apps = 'Microsoft.Windows.Copilot_1.0_x64__8w', 'Microsoft.Windows.CopilotStudio_1.0_x64__8w', 'Contoso.Microsoft.Windows.Copilot_1.0_x64__ab'
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        @($script:sim.log | Where-Object { $_ -match 'Remove-ProvisionedAppxPackage /PackageName:(.+)$' } | ForEach-Object { $Matches[1] }) | Should -Be 'Microsoft.Windows.Copilot_1.0_x64__8w'
    }
    It 'stops when <Name>, instead of assuming amd64' -ForEach @(
        @{ Name = 'the image information cannot be read'; Fail = $true; Arch = 'arm64' }
        @{ Name = 'the image information names no architecture'; Fail = $false; Arch = $null }
    ) {
        if ($Fail) { $script:sim.fail['wiminfo'] = 1 }
        $script:sim.arch = $Arch
        Invoke-Sim
        $script:sim.error | Should -Match 'architecture'
        $script:sim.sxsAtCommit | Should -BeNullOrEmpty
    }
    It 'checks both shipped images before it writes the ISO (<Name>)' -ForEach @(@{ Name = 'normal'; Fast = $false; File = 'install.esd' }, @{ Name = 'fast'; Fast = $true; File = 'install.wim' }) {
        Invoke-Sim -With @{ FastBuild = $Fast }
        $script:sim.log | Should -Contain 'integrity boot.wim 2'
        $script:sim.log | Should -Contain "integrity $File 1"
    }
    It 'unregisters the scheduled tasks it deletes, while the hives are loaded' {
        Invoke-Sim
        $script:sim.log | Should -Contain 'unregister Microsoft\Windows\UpdateOrchestrator hives=True'
        @($script:sim.log | Where-Object { $_ -like 'unregister *' }).Count | Should -Be @(Get-Tiny11CoreScheduledTaskTargets).Count
    }
    It 'names the number of scheduled tasks it really removes' {
        Invoke-Sim
        ($script:sim.markers | Where-Object { $_.phase -eq 'scheduled-task-cleanup' }).step | Should -Match "^Removing $(@(Get-Tiny11CoreScheduledTaskTargets).Count) "
    }
    It 'puts a warning both in the build log and on the warning stream' {
        $stream = & (Get-Module Tiny11.Core) { Write-CoreWarning 'something to know' } 3>&1
        "$stream" | Should -Be 'something to know'
        Get-Content -LiteralPath $script:logFile -Raw | Should -Match 'WARNING: something to know'
    }
    Context 'when the source has an answer file at its root' {
        BeforeAll {
            function Get-AnswerFile {
                param([string]$MetaData, [string]$DataImage)
                $from = if ($MetaData) { "<InstallFrom>$MetaData</InstallFrom>" }
                $data = if ($DataImage) { "<DataImage><InstallFrom>$DataImage</InstallFrom></DataImage>" }
                # Line ends and spaces as no program would write them again: the file has to stay byte for byte.
                "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<unattend  xmlns='urn:schemas-microsoft-com:unattend'>`n<settings pass=`"windowsPE`"><component name=`"Microsoft-Windows-Setup`" processorArchitecture=`"amd64`"><ImageInstall><OSImage>$from</OSImage>$data</ImageInstall></component></settings></unattend>`n`n"
            }
            function Get-Bytes { param([string]$Path) [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Path)) }
            # What every version up to 1.0.31 wrote into the ISO of a Standard build, here for the first edition.
            $script:answerOf1031 = @'
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
    <settings pass="oobeSystem">
        <component xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <OOBE>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
            </OOBE>
        </component>
    </settings>
    <component xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
        <ConfigureChatAutoInstall>false</ConfigureChatAutoInstall>
    </component>
    <settings pass="windowsPE">
        <component xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <DynamicUpdate>
                <WillShowUI>OnError</WillShowUI>
            </DynamicUpdate>
            <ImageInstall>
                <OSImage>
                    <Compact>true</Compact>
                    <WillShowUI>OnError</WillShowUI>
                    <InstallFrom>
                        <MetaData wcm:action="add">
                            <Key>/IMAGE/INDEX</Key>
                            <Value>1</Value>
                        </MetaData>
                    </InstallFrom>
                </OSImage>
            </ImageInstall>
            <UserData>
                <ProductKey>
                    <Key/>
                </ProductKey>
            </UserData>
        </component>
    </settings>
</unattend>
'@
            # A PC can have reasons of its own for a warning, such as no place for the short links.
            function Get-Said { @($script:warnings | ForEach-Object { "$_" } | Where-Object { $_ -match 'autounattend\.xml' }) }
        }
        BeforeEach {
            $script:answer = Join-Path $script:iso 'autounattend.xml'
            $script:copy = Join-Path $script:source 'autounattend.xml'
            # What the build copied, before it does anything with it.
            $script:sim.onMount = { $script:sim.copyIsReadOnly = (Get-Item -LiteralPath $script:copy).IsReadOnly }
            Mock -ModuleName Tiny11.Core Invoke-Tiny11Oscdimg { $script:sim.inIso = if (Test-Path -LiteralPath $script:copy) { Get-Bytes -Path $script:copy } else { 'no file' } }
            function Invoke-SimWithAnswer {
                param([string]$Text, [bool]$Fast)
                # With a byte order mark, and read-only as every file of an ISO.
                [System.IO.File]::WriteAllText($script:answer, $Text, [System.Text.UTF8Encoding]::new($true))
                (Get-Item -LiteralPath $script:answer).IsReadOnly = $true
                $script:before = Get-Bytes -Path $script:answer
                Invoke-Sim -With @{ FastBuild = $Fast }
                $script:sim.error | Should -BeNullOrEmpty
                $script:sim.copyIsReadOnly | Should -BeTrue
                # The source itself is never touched.
                Get-Bytes -Path $script:answer | Should -BeExactly $script:before
                (Get-Item -LiteralPath $script:answer).IsReadOnly | Should -BeTrue
            }
        }
        AfterEach {
            if (Test-Path -LiteralPath $script:answer) { (Get-Item -LiteralPath $script:answer).IsReadOnly = $false; Remove-Item -LiteralPath $script:answer }
        }
        It 'leaves it out of the ISO, and says why, when it asks for an edition number the ISO does not have (Fast build <Fast>)' -ForEach @(@{ Fast = $true }, @{ Fast = $false }) {
            Invoke-SimWithAnswer -Fast $Fast -Text (Get-AnswerFile '<MetaData><Key>/IMAGE/INDEX</Key><Value>6</Value></MetaData>')
            $script:sim.inIso | Should -Be 'no file'
            $says = 'The source has an autounattend.xml that asks Windows Setup for edition number 6. This ISO has only number 1, so the file was left out. The source itself was not changed.'
            Get-Said | Should -Be $says
            Get-Content -LiteralPath $script:logFile -Raw | Should -Match "WARNING: $([regex]::Escape($says))"
        }
        It 'keeps it byte for byte, without a word, when it <What> (Fast build <Fast>)' -ForEach @(
            foreach ($fast in $true, $false) {
                @{ Fast = $fast; What = 'asks for number 1'; MetaData = '<MetaData><Key>/IMAGE/INDEX</Key><Value> 1 </Value></MetaData>' }
                @{ Fast = $fast; What = 'names no edition'; MetaData = '' }
                @{ Fast = $fast; What = 'names the edition by its name'; MetaData = '<MetaData><Key>/IMAGE/NAME</Key><Value>6</Value></MetaData>' }
            }
        ) {
            Invoke-SimWithAnswer -Fast $Fast -Text (Get-AnswerFile $MetaData)
            $script:sim.inIso | Should -BeExactly $script:before
            Get-Said | Should -BeNullOrEmpty
        }
        It 'leaves it out when the number is for the image file of this ISO: <What>' -ForEach @(
            @{ What = 'beside a data image with a number of its own'; Path = ''; Data = '<Path>\\nas\images\data.wim</Path><MetaData><Key>/IMAGE/INDEX</Key><Value>2</Value></MetaData>' }
            @{ What = 'also one that a data image asks for'; Path = '<Path>D:\images\w11.wim</Path>'; Data = '<Path>D:\sources\install.wim</Path><MetaData><Key>/IMAGE/INDEX</Key><Value>6</Value></MetaData>' }
            foreach ($p in 'D:\sources\install.wim', 'e:/Sources/Install.WIM', '\sources\install.esd', 'sources\install.wim', '..\sources\install.swm', '.\install.wim', 'install.wim') { @{ What = $p; Path = "<Path>$p</Path>"; Data = '' } }
        ) {
            Invoke-SimWithAnswer -Fast $true -Text (Get-AnswerFile "$Path<MetaData><Key>/IMAGE/INDEX</Key><Value>6</Value></MetaData>" -DataImage $Data)
            $script:sim.inIso | Should -Be 'no file'
            Get-Said | Should -BeLike '*asks Windows Setup for edition number 6. This ISO*'
        }
        It 'keeps it byte for byte, without a word, when the number is for another image file: <What>' -ForEach @(
            @{ What = 'a data image'; Text = { Get-AnswerFile '' -DataImage '<Path>\\nas\images\data.wim</Path><MetaData><Key>/IMAGE/INDEX</Key><Value>2</Value></MetaData>' } }
            @{ What = 'a data image that does not say which'; Text = { Get-AnswerFile '' -DataImage '<MetaData><Key>/IMAGE/INDEX</Key><Value>2</Value></MetaData>' } }
            foreach ($p in '\\nas\images\w11.wim', '\\nas\w11\sources\install.wim', 'E:\images\w11.wim', 'E:\w11\sources\install.wim', 'E:\install.wim', 'w11.wim') {
                @{ What = $p; Text = { Get-AnswerFile "<Path>$What</Path><MetaData><Key>/IMAGE/INDEX</Key><Value>6</Value></MetaData>" } }
            }
        ) {
            $text = & $Text
            $text | Should -Match '/IMAGE/INDEX</Key><Value>[26]<'
            Invoke-SimWithAnswer -Fast $true -Text $text
            $script:sim.inIso | Should -BeExactly $script:before
            Get-Said | Should -BeNullOrEmpty
        }
        It 'leaves it out, and says why, when 1.0.31 or older wrote it, also when it asks for number 1 (Fast build <Fast>)' -ForEach @(@{ Fast = $true }, @{ Fast = $false }) {
            Invoke-SimWithAnswer -Fast $Fast -Text $script:answerOf1031
            $script:sim.inIso | Should -Be 'no file'
            $says = 'The source has an autounattend.xml that version 1.0.31 or older of this app wrote. With it, the first-start script of this ISO would not run on a PC that came with Windows, so the file was left out. The source itself was not changed.'
            Get-Said | Should -Be $says
            Get-Content -LiteralPath $script:logFile -Raw | Should -Match "WARNING: $([regex]::Escape($says))"
        }
        It 'keeps it byte for byte, without a word, when it is <What>' -ForEach @(
            @{ What = 'that of 1.0.31 with a product key somebody put in'; Change = { $script:answerOf1031.Replace('<Key/>', '<Key>AAAAA-BBBBB</Key>') } }
            @{ What = 'that of 1.0.31 with a setting somebody added'; Change = { $script:answerOf1031.Replace('</OOBE>', '<ProtectYourPC>3</ProtectYourPC></OOBE>') } }
            @{ What = 'that of this version'; Change = {
                $values = @{ HIDE_ONLINE_ACCOUNT_SCREENS = 'true'; CONFIGURE_CHAT_AUTO_INSTALL = 'false'; COMPACT_INSTALL = 'true'; IMAGE_INDEX = '1'; ARCH = 'amd64' }
                [regex]::Replace((Get-Content -LiteralPath (Join-Path $PSScriptRoot '../autounattend.template.xml') -Raw), '\{\{(\w+)\}\}', { param($m) $values[$m.Groups[1].Value] })
            } }
        ) {
            $text = & $Change
            $text | Should -Not -Be $script:answerOf1031
            $text | Should -Not -Match '\{\{'
            Invoke-SimWithAnswer -Fast $true -Text $text
            $script:sim.inIso | Should -BeExactly $script:before
            Get-Said | Should -BeNullOrEmpty
        }
        It 'keeps it byte for byte, with a warning, when it is not valid XML' {
            Invoke-SimWithAnswer -Fast $true -Text '<unattend><Key>/IMAGE/INDEX</Key><Value>6</Value>'
            $script:sim.inIso | Should -BeExactly $script:before
            @(Get-Said).Count | Should -Be 1
            Get-Said | Should -BeLike 'The autounattend.xml of the source could not be read (*). It is in the ISO as it was, and Windows Setup may stop at it.'
        }
    }
    It 'says nothing about an answer file when the source has none' {
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        @($script:warnings | Where-Object { "$_" -match 'autounattend\.xml' }) | Should -BeNullOrEmpty
        $script:sim.isoFiles | Should -Not -Contain 'autounattend.xml'
    }
    It 'builds in a scratch folder with [ ] in its name' {
        $script:scratch = Join-Path $script:scratch '[iso] work'
        $script:source = Join-Path $script:scratch 'source'
        $script:mount  = Join-Path $script:scratch 'mount'
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.sxsAtCommit | Should -Not -Contain 'amd64_junk_1'
        $script:sim.isoFiles | Should -Contain 'install.esd'
    }
    It 'stops on a WinSxS that cannot be deleted, also when the caller continues on errors' {
        # A module does not inherit the preference of the script that calls it: typed at a
        # prompt, the wrapper ran this module with Continue and committed a broken WinSxS.
        Mock -ModuleName Tiny11.Core Remove-Item { Write-Error 'locked.dll is in use' } -ParameterFilter { "$LiteralPath$Path" -like '*WinSxS' }
        Mock -ModuleName Tiny11.Core Remove-Item { }
        Invoke-Sim
        $script:sim.error | Should -Match 'locked\.dll is in use'
        @($script:sim.log | Where-Object { $_ -like '*/Commit*' }) | Should -BeNullOrEmpty
    }
    It 'discards a mount left by an earlier build in the same scratch folder, then builds' {
        Invoke-Sim
        $global:Tiny11TestMounts = @($script:mount)
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $global:Tiny11TestMounts | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-Tiny11CoreWinSxsWipe on real folders' {
    BeforeAll {
        Import-Module (Resolve-Path (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Core.psm1')).Path -Force -DisableNameChecking
        Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
    }
    BeforeEach {
        $script:image = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:sxs = Join-Path $script:image 'Windows/WinSxS'
        foreach ($d in 'Catalogs', 'Manifests', 'FileMaps', 'amd64_microsoft-windows-servicingstack_31bf3856ad364e35_10.0.1', 'amd64_junk_1') {
            New-Item -ItemType Directory -Force -Path (Join-Path $script:sxs $d) | Out-Null
            Set-Content -LiteralPath (Join-Path $script:sxs "$d/f.dll") -Value $d
        }
        Mock -ModuleName Tiny11.Core Invoke-CoreTakeown { @{ ExitCode = 0 } }
        Mock -ModuleName Tiny11.Core Invoke-CoreIcacls { @{ ExitCode = 0 } }
        # Windows runs its own robocopy here.
        if (-not $IsWindows) { Mock -ModuleName Tiny11.Core Start-CoreProcess { Invoke-RobocopyStandIn -Arguments $Arguments } }
    }
    It 'keeps the folders on the list with their files, and drops the rest' {
        Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'amd64'
        @(Get-ChildItem -LiteralPath $script:sxs).Name | Sort-Object | Should -Be @('amd64_microsoft-windows-servicingstack_31bf3856ad364e35_10.0.1', 'Catalogs', 'FileMaps', 'Manifests')
        Get-Content -LiteralPath (Join-Path $script:sxs 'Catalogs/f.dll') | Should -Be 'Catalogs'
        Join-Path $script:image 'Windows/WinSxS_edit' | Should -Not -Exist
    }
    It 'deletes nothing when the image has no servicing stack of that architecture' {
        # Catalogs, Manifests and FileMaps are in every image, so "something matched" proves nothing.
        { Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'arm64' } | Should -Throw -ExpectedMessage '*no arm64 servicing stack*'
        Join-Path $script:sxs 'amd64_junk_1/f.dll' | Should -Exist
    }
    It 'deletes nothing when a copied folder is not complete, and names it' {
        Mock -ModuleName Tiny11.Core Start-CoreProcess {
            $result = Invoke-RobocopyStandIn -Arguments $Arguments
            if ($Arguments[1] -like '*Manifests') { Set-Content -LiteralPath (Join-Path $Arguments[1] 'f.dll') -Value 'cut' }
            $result
        }
        { Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'amd64' } | Should -Throw -ExpectedMessage "*Manifests' was not copied completely*1 files*1 files*"
        Join-Path $script:sxs 'amd64_junk_1/f.dll' | Should -Exist
    }
    It 'deletes nothing when robocopy fails, and shows what it said' {
        Mock -ModuleName Tiny11.Core Start-CoreProcess { [pscustomobject]@{ ExitCode = 8; Output = "copying`nERROR 5 (0x00000005) Access is denied." } }
        { Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'amd64' } | Should -Throw -ExpectedMessage '*robocopy failed (exit 8)*Access is denied*'
        Join-Path $script:sxs 'amd64_junk_1/f.dll' | Should -Exist
    }
    It 'does not put the new folder in place while the old one is still there' {
        Mock -ModuleName Tiny11.Core Remove-Item { }     # says nothing and deletes nothing
        { Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'amd64' } | Should -Throw -ExpectedMessage "*WinSxS' could not be deleted*"
    }
    It 'leaves the twin of a hard-linked file as it was, and keeps no link to it' {
        # Most files in WinSxS are the same file as one in System32, under a second name.
        $twin = Join-Path $script:image 'Windows/System32/c.dll'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $twin) | Out-Null
        New-Item -ItemType HardLink -Path $twin -Target (Join-Path $script:sxs 'Catalogs/f.dll') | Out-Null
        Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'amd64'
        Get-Content -LiteralPath $twin | Should -Be 'Catalogs'
        Set-Content -LiteralPath (Join-Path $script:sxs 'Catalogs/f.dll') -Value 'changed'
        Get-Content -LiteralPath $twin | Should -Be 'Catalogs'
    }
    It 'names the keep-list patterns that matched nothing in the build log' {
        $log = Join-Path $script:image 'core.log'
        Set-Tiny11CoreLogPath -Path $log
        Invoke-Tiny11CoreWinSxsWipe -ScratchDir $script:image -Architecture 'amd64'
        Get-Content -LiteralPath $log -Raw | Should -Match 'amd64_microsoft\.windows\.gdiplus_\S+ matched nothing'
    }
}
