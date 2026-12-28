Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Worker'

# Runs the real Invoke-Tiny11BuildPipeline with stand-ins for Windows itself: the ISO mount,
# DISM, reg.exe, robocopy and oscdimg. $script:sim holds the state they share, so a test reads
# what the build left behind and not how the source text looks.
Describe 'Invoke-Tiny11BuildPipeline' {
    BeforeAll {
        $script:iso = Join-Path $TestDrive 'iso'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:iso 'sources') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:iso 'sources/install.wim') -Value 'iso install.wim'
        Set-Content -LiteralPath (Join-Path $script:iso 'sources/boot.wim') -Value 'iso boot.wim'
        New-PSDrive -Name Q -PSProvider FileSystem -Root $script:iso -Scope Global | Out-Null

        $catalogDir = Join-Path $TestDrive 'app/catalog'
        New-Item -ItemType Directory -Force -Path $catalogDir | Out-Null
        Set-Content -LiteralPath (Join-Path $TestDrive 'app/autounattend.template.xml') -Value '<x/>'
        $script:catalog = [pscustomobject]@{
            Path  = Join-Path $catalogDir 'catalog.json'
            Items = @([pscustomobject]@{ id = 'hw'; category = 'hardware-bypass'; actions = @([pscustomobject]@{ type = 'registry' }) })
        }
        $script:resolved = @{ hw = [pscustomobject]@{ ItemId = 'hw'; EffectiveState = 'apply' } }

        function Invoke-Sim {
            param([hashtable]$With = @{})
            $p = @{
                Source = 'C:\w.iso'; ImageIndex = 6; ScratchDir = $script:scratch; OutputPath = $script:out; UnmountSource = $true
                Catalog = $script:catalog; ResolvedSelections = $script:resolved
                ProgressCallback = { param($m) $script:sim.markers.Add($m) }
            }
            foreach ($k in $With.Keys) { $p[$k] = $With[$k] }
            $script:sim.error = $null
            try { Invoke-Tiny11BuildPipeline @p -WarningAction SilentlyContinue -WarningVariable script:warnings | Out-Null } catch { $script:sim.error = $_.Exception.Message }
        }
        function Get-MountStates { @($script:sim.markers | Where-Object { $_.phase -eq 'mount-state' }) }
    }
    AfterAll { Remove-PSDrive -Name Q -Scope Global -Force }

    BeforeEach {
        $script:scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:scratch | Out-Null
        $script:tiny   = Join-Path $script:scratch 'tiny11'
        $script:mount  = Join-Path $script:scratch 'scratchdir'
        $script:out    = Join-Path $script:scratch 'out/tiny11.iso'
        $script:sim = @{
            markers = [System.Collections.Generic.List[object]]::new(); log = [System.Collections.Generic.List[string]]::new()
            mounted = $null; hives = $false; isoFiles = $null; error = $null
            failApply = $false; failHiveLoad = $false; failSaveOf = $null; failDiscard = $false; failOscdimg = $false; imageArchitecture = 'amd64'
        }

        Mock -ModuleName Tiny11.Worker Enter-Tiny11BuildLock { $script:sim.log.Add('lock'); 'the lock' }
        Mock -ModuleName Tiny11.Worker Exit-Tiny11BuildLock { $script:sim.log.Add('unlock') }
        Mock -ModuleName Tiny11.Worker Clear-Tiny11StaleHives { }
        Mock -ModuleName Tiny11.Worker Clear-WindowsCorruptMountPoint { }
        Mock -ModuleName Tiny11.Worker Mount-Tiny11Source { $script:sim.log.Add('mount-source'); [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $true; IsoPath = 'C:\w.iso' } }
        Mock -ModuleName Tiny11.Worker Dismount-Tiny11Source { $script:sim.log.Add('dismount-source') }
        Mock -ModuleName Tiny11.Worker Resolve-Tiny11Oscdimg { $script:sim.log.Add('oscdimg-resolve'); if ($script:sim.failOscdimg) { throw 'no internet' }; 'oscdimg.exe' }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Oscdimg {
            $script:sim.isoFiles = @(Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force | ForEach-Object Name)
            $script:sim.answer = Get-Content -LiteralPath (Join-Path $SourceDir 'autounattend.xml') -Raw
            $script:sim.outDirThere = Test-Path -LiteralPath (Split-Path -Parent $OutputPath)
        }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11HostTool {
            $script:sim.log.Add($Name)
            if ($Name -eq 'robocopy.exe') { $script:sim.copiedFrom = $Arguments[0]; Copy-Item -Path "$($script:iso)/*" -Destination $Arguments[1] -Recurse -Force }
            elseif ($Arguments -contains '/Export-Image') { Set-Content -LiteralPath (Join-Path $script:tiny 'sources/install2.wim') -Value 'exported' }
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }
        Mock -ModuleName Tiny11.Worker Mount-WindowsImage { if ($script:sim.mounted) { throw 'already mounted' }; $script:sim.mounted = Split-Path -Leaf ($ImagePath -replace '\\', '/') }
        Mock -ModuleName Tiny11.Worker Mount-Tiny11AllHives { $script:sim.hives = $true; if ($script:sim.failHiveLoad) { throw 'reg load refused' } }
        Mock -ModuleName Tiny11.Worker Dismount-Tiny11AllHives { $script:sim.hives = $false }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11ApplyActions { if ($script:sim.failApply) { throw 'an action failed' } }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Action { if ($script:sim.failApply) { throw 'an action failed' } }
        Mock -ModuleName Tiny11.Worker Install-Tiny11PostBootCleanup { }
        Mock -ModuleName Tiny11.Worker Assert-Tiny11WimIntegrity { }
        Mock -ModuleName Tiny11.Worker Get-Tiny11WimArchitecture { $script:sim.log.Add("architecture $ImagePath $Index"); $script:sim.imageArchitecture }
        Mock -ModuleName Tiny11.Wim Start-Sleep { }
        Mock -ModuleName Tiny11.Wim Get-WindowsImage { if ($script:sim.mounted) { [pscustomobject]@{ Path = $script:mount } } }
        Mock -ModuleName Tiny11.Wim Dismount-WindowsImage {
            # As DISM does: nothing can be unmounted while a hive inside it is loaded.
            if ($script:sim.hives) { throw 'the directory could not be completely unmounted' }
            if ($Save -and $script:sim.failSaveOf -eq $script:sim.mounted) { throw 'the file is in use' }
            if ($Discard -and $script:sim.failDiscard) { throw 'discard refused' }
            $script:sim.mounted = $null
        }
    }

    It 'builds, and leaves no mount, hive, work folder or lock' {
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.markers.phase | Should -Contain 'complete'
        $script:sim.mounted, $script:sim.hives | Should -Be @($null, $false)
        $script:tiny, $script:mount, "$($script:tiny).tiny11", "$($script:mount).tiny11" | Should -Not -Exist
        $script:sim.log[0], $script:sim.log[-1] | Should -Be @('lock', 'unlock')
    }
    It 'keeps its marker files out of the ISO' {
        Invoke-Sim
        $script:sim.isoFiles | Should -Contain 'boot.wim'
        $script:sim.isoFiles | Where-Object { $_ -like '*.tiny11' } | Should -BeNullOrEmpty
    }
    It 'refuses an output path that is another name for a place in "tiny11", also when that folder is not there yet' {
        # As with a drive made by subst: the names say nothing, and Windows says where it leads only once the folder is there.
        $alias = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $alias -Target $script:scratch | Out-Null
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Oscdimg { $script:sim.log.Add('oscdimg'); Set-Content -LiteralPath $OutputPath -Value 'the build' }
        Invoke-Sim -With @{ OutputPath = (Join-Path $alias 'tiny11/new.iso') }
        $script:sim.error | Should -Match "The output ISO '.*new\.iso' is inside '.*tiny11', a folder the build deletes"
        $script:sim.log | Should -Not -Contain 'mount-source'
        $script:sim.log | Should -Not -Contain 'oscdimg'
        $script:tiny, $script:mount, "$($script:tiny).tiny11", "$($script:mount).tiny11" | Should -Not -Exist
    }
    It 'leaves the user''s ISO alone when <Kind> leads to it in "tiny11" of an earlier build, as the <Role>' -ForEach @(
        @{ Kind = 'a folder link'; Role = 'source' }, @{ Kind = 'a folder link'; Role = 'output' }, @{ Kind = 'a mapped network drive'; Role = 'source' }, @{ Kind = 'a mapped network drive'; Role = 'output' }
    ) {
        $dir = Join-Path $script:scratch 'tiny11'
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath "$dir.tiny11" -Value 'of an earlier build'
        [System.IO.File]::WriteAllText((Join-Path $dir 'mine.iso'), 'the ISO of the user')
        $other = New-OtherFolderName -Kind $Kind -Folder $script:scratch
        try {
            $mine = [System.IO.Path]::Combine($other.Path, 'tiny11/mine.iso')
            $mine | Should -Exist
            $ask = if ($Role -eq 'source') { @{ Source = $mine } } else { @{ OutputPath = $mine } }
            Invoke-Sim -With $ask
        } finally { & $other.Undo }
        $script:sim.error | Should -Match "The $Role ISO '.*mine\.iso' is inside '.*tiny11', a folder the build deletes"
        [System.IO.File]::ReadAllText((Join-Path $dir 'mine.iso')) | Should -Be 'the ISO of the user'
    }
    It 'refuses a "<Folder>" folder that holds the user''s own files, before it touches anything' -ForEach @(@{ Folder = 'tiny11' }, @{ Folder = 'scratchdir' }) {
        $mine = Join-Path $script:scratch "$Folder/my.iso"
        New-Item -ItemType File -Force -Path $mine -Value 'user data' | Out-Null
        Invoke-Sim
        $script:sim.error | Should -Match 'not created by this version of tiny11options'
        Get-Content -LiteralPath $mine | Should -Be 'user data'
        @(Get-ChildItem -LiteralPath $script:scratch -Force).Name | Should -Be $Folder
        $script:sim.log | Should -Be @('lock', 'unlock')
    }
    It 'resolves oscdimg and creates the output folder before the source is copied' {
        Invoke-Sim
        $script:sim.log.IndexOf('oscdimg-resolve') | Should -BeLessThan $script:sim.log.IndexOf('mount-source')
        $script:sim.outDirThere | Should -BeTrue
    }
    It 'leaves an ISO that goes into the scratch folder itself' {
        # Where a headless build with -ScratchDir and no -OutputPath puts it.
        $iso = Join-Path $script:scratch 'tiny11.iso'
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Oscdimg { Set-Content -LiteralPath $OutputPath -Value 'the iso' }
        Invoke-Sim -With @{ OutputPath = $iso }
        $script:sim.error | Should -BeNullOrEmpty
        $script:tiny, $script:mount | Should -Not -Exist
        Get-Content -LiteralPath $iso | Should -Be 'the iso'
    }
    It 'refuses to write over the source ISO, before it mounts or copies anything' {
        $isos = New-Item -ItemType Directory -Path (Join-Path $script:scratch 'isos')
        $source = Join-Path $isos.FullName 'Win11.iso'
        [System.IO.File]::WriteAllText($source, 'the ISO of the user')
        New-Item -ItemType Directory -Path (Join-Path $isos.FullName 'x') | Out-Null
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Oscdimg { $script:sim.log.Add('oscdimg'); [System.IO.File]::WriteAllText($OutputPath, 'the build') }
        Invoke-Sim -With @{ Source = $source; OutputPath = (Join-Path (Join-Path (Join-Path $isos.FullName 'x') '..') 'Win11.iso') }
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
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Oscdimg { [System.IO.File]::WriteAllText($OutputPath, 'the build') }
        Invoke-Sim -With @{ Source = $source; OutputPath = $output }
        $script:sim.error | Should -BeNullOrEmpty
        [System.IO.File]::ReadAllText($output) | Should -Be 'the build'
        [System.IO.File]::ReadAllText($source) | Should -Be 'the ISO of the user'
    }
    It 'leaves the user''s ISO alone when it lies in a folder "<Folder>" of an earlier build, as the <Role>' -ForEach @(
        @{ Folder = 'tiny11'; Role = 'source' }, @{ Folder = 'tiny11'; Role = 'output' }, @{ Folder = 'scratchdir'; Role = 'source' }, @{ Folder = 'scratchdir'; Role = 'output' }
    ) {
        $dir = Join-Path $script:scratch $Folder
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath "$dir.tiny11" -Value 'of an earlier build'
        $mine = Join-Path $dir 'mine.iso'
        [System.IO.File]::WriteAllText($mine, 'the ISO of the user')
        $ask = if ($Role -eq 'source') { @{ Source = $mine } } else { @{ OutputPath = $mine } }
        Invoke-Sim -With $ask
        $mine | Should -Exist
        [System.IO.File]::ReadAllText($mine) | Should -Be 'the ISO of the user'
        $script:sim.error | Should -Match "The $Role ISO '.*mine\.iso' is inside '.*$Folder', a folder the build deletes"
        $script:sim.log | Should -Not -Contain 'mount-source'
    }
    It 'refuses an output path that is a folder, before anything is mounted or copied: <What>' -ForEach @(
        @{ What = 'it ends in a slash';   Output = 'new/'; Says = 'is a folder' }
        @{ What = 'the folder is there';  Output = 'isos'; Says = 'is a folder' }
        @{ What = 'a work folder, which is not there yet'; Output = 'tiny11'; Says = 'is itself a folder the build deletes' }
    ) {
        New-Item -ItemType Directory -Path (Join-Path $script:scratch 'isos') | Out-Null
        Invoke-Sim -With @{ OutputPath = "$($script:scratch)/$Output" }
        $script:sim.error | Should -Match "$($Output.TrimEnd('/'))[\\/]?' $Says.*add a file name, such as tiny11\.iso"
        $script:sim.log | Should -Not -Contain 'mount-source'
        $script:sim.log | Should -Not -Contain 'robocopy.exe'
        @(Get-ChildItem -LiteralPath (Join-Path $script:scratch 'isos')) | Should -BeNullOrEmpty
        Join-Path $script:scratch 'new' | Should -Not -Exist
    }
    It 'says before it starts that there is no room for both ISOs, and touches nothing' {
        $old = Join-Path $script:scratch 'tiny11/of-an-earlier-build.txt'
        New-Item -ItemType File -Force -Path $old -Value 'x' | Out-Null
        Set-Content -LiteralPath (Join-Path $script:scratch 'tiny11.tiny11') -Value 'ours'
        Mock -ModuleName Tiny11.Worker Assert-Tiny11OutputSpace { $script:sim.space = "$Source|$OutputPath|$TreeDir"; throw 'no room for both' }
        Invoke-Sim
        $script:sim.error | Should -Be 'no room for both'
        $script:sim.space | Should -Be "C:\w.iso|$($script:out)|$(Join-Path $script:scratch 'tiny11')"
        $script:sim.log | Should -Not -Contain 'mount-source'
        $old | Should -Exist
        Split-Path -Parent $script:out | Should -Not -Exist
    }
    It 'copies from the root of the source drive, and not from its current folder' {
        # "Q:" alone is the folder that somebody last looked into on that drive.
        Invoke-Sim
        $script:sim.copiedFrom | Should -Be 'Q:\'
    }
    It 'builds from a source whose answer file is read-only, and replaces it: <Place>' -ForEach @(@{ Place = 'in the image' }, @{ Place = 'at the root, as on every ISO of this app' }) {
        $script:readOnly = if ($Place -eq 'in the image') { Join-Path $script:mount 'Windows/System32/Sysprep/autounattend.xml' } else { Join-Path $script:tiny 'autounattend.xml' }
        Mock -ModuleName Tiny11.Worker Mount-WindowsImage {
            if ($script:sim.mounted) { throw 'already mounted' }
            $script:sim.mounted = Split-Path -Leaf ($ImagePath -replace '\\', '/')
            if ($script:sim.mounted -ne 'install.wim') { return }
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $script:readOnly) | Out-Null
            [System.IO.File]::WriteAllText($script:readOnly, '<the answers of the source/>')
            (Get-Item -LiteralPath $script:readOnly).IsReadOnly = $true
        }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11ApplyActions { $script:sim.answerInImage = [System.IO.File]::ReadAllText((Join-Path $script:mount 'Windows/System32/Sysprep/autounattend.xml')) }
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.answer, $script:sim.answerInImage | ForEach-Object { $_.Trim([char]0xFEFF).Trim() | Should -Be '<x/>' }
    }
    It 'refuses an output path inside a folder it is going to delete' {
        Invoke-Sim -With @{ OutputPath = (Join-Path $script:tiny 'my.iso') }
        $script:sim.error | Should -Match 'my\.iso.*a folder the build deletes'
        $script:sim.log | Should -Not -Contain 'robocopy.exe'
    }
    It 'fails before the long work, and cleans up, when oscdimg cannot be had' {
        $script:sim.failOscdimg = $true
        Invoke-Sim
        $script:sim.error | Should -Match 'no internet'
        $script:sim.log | Should -Not -Contain 'robocopy.exe'
        $script:tiny | Should -Not -Exist
    }
    It 'unloads the hives and discards the image when <What>' -ForEach @(
        @{ What = 'an action fails'; Switch = 'failApply'; Message = 'an action failed' }
        @{ What = 'a hive load fails half-way'; Switch = 'failHiveLoad'; Message = 'reg load refused' }
    ) {
        $script:sim[$Switch] = $true
        Invoke-Sim
        $script:sim.error | Should -Match $Message
        $script:sim.hives, $script:sim.mounted | Should -Be @($false, $null)
        (Get-MountStates)[-1].mountActive | Should -BeFalse
        $script:tiny | Should -Not -Exist
    }
    It 'unloads the hives and discards boot.wim when its tweaks fail' {
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Action { throw 'boot tweak failed' }
        Invoke-Sim
        $script:sim.error | Should -Match 'boot tweak failed'
        $script:sim.hives, $script:sim.mounted | Should -Be @($false, $null)
    }
    It 'fails when <Image> cannot be saved, and discards it' -ForEach @(@{ Image = 'install.wim' }, @{ Image = 'boot.wim' }) {
        $script:sim.failSaveOf = $Image
        Invoke-Sim
        $script:sim.error | Should -Match "$([regex]::Escape($Image)) could not be saved.*the file is in use"
        $script:sim.mounted | Should -BeNullOrEmpty
        (Get-MountStates)[-1].mountActive | Should -BeFalse
        $script:sim.markers.phase | Should -Not -Contain 'complete'
    }
    It 'says that <Image> is still mounted, and keeps the files its recovery needs, when DISM never lets go' -ForEach @(@{ Image = 'install.wim' }, @{ Image = 'boot.wim' }) {
        $script:sim.failSaveOf = $Image; $script:sim.failDiscard = $true
        Invoke-Sim
        $last = (Get-MountStates)[-1]
        $last.mountActive | Should -BeTrue
        $last.mountDir, $last.sourceDir | Should -Be @($script:mount, $script:tiny)
        Join-Path $script:tiny "sources/$Image" | Should -Exist
        "$($script:tiny).tiny11", "$($script:mount).tiny11" | Should -Exist
        $script:sim.log[-1] | Should -Be 'unlock'
    }
    It 'discards an image that DISM had on record although its mount failed (<Image>), before the image file goes' -ForEach @(@{ Image = 'install.wim' }, @{ Image = 'boot.wim' }) {
        Mock -ModuleName Tiny11.Worker Mount-WindowsImage {
            $script:sim.mounted = Split-Path -Leaf ($ImagePath -replace '\\', '/')
            if ($script:sim.mounted -eq $Image) { throw 'the disk is full' }
        }
        $script:wimThere = $null
        Mock -ModuleName Tiny11.Wim Dismount-WindowsImage {
            if ($Discard) { $script:wimThere = Test-Path -LiteralPath (Join-Path $script:tiny "sources/$Image") }
            $script:sim.mounted = $null
        }
        Invoke-Sim
        $script:sim.error | Should -Match 'the disk is full'
        $script:sim.mounted | Should -BeNullOrEmpty
        $script:wimThere | Should -BeTrue
        @(Get-MountStates)[-1].mountActive | Should -Be $false
        $script:tiny, $script:mount | Should -Not -Exist
    }
    It 'keeps both folders when DISM does not say what is mounted' {
        Mock -ModuleName Tiny11.Worker Mount-WindowsImage { throw 'the disk is full' }
        Mock -ModuleName Tiny11.Wim Get-WindowsImage { throw 'no DISM' }
        Mock -ModuleName Tiny11.Wim Dismount-WindowsImage { throw 'no DISM' }
        Invoke-Sim
        $script:sim.error | Should -Match 'the disk is full'
        Join-Path $script:tiny 'sources/install.wim' | Should -Exist
        "$($script:tiny).tiny11", "$($script:mount).tiny11" | Should -Exist
        @(Get-MountStates)[-1].mountActive | Should -Be $true
        $script:sim.log[-1] | Should -Be 'unlock'
    }
    It 'keeps the image file when the mount folder cannot be deleted' {
        Mock -ModuleName Tiny11.Worker Remove-Tiny11WorkDir { if ($Path -eq $script:mount) { throw "'$Path' could not be deleted: in use" }; throw 'must not be reached' }
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        Join-Path $script:tiny 'sources/install.wim' | Should -Exist
        @($script:sim.markers | Where-Object { $_.phase -eq 'cleanup-warn' }).step | Should -Match 'in use'
        @($script:sim.markers | Where-Object { $_.phase -eq 'cleanup-warn' }).step | Should -Not -Match 'must not be reached'
    }
    It 'stops at a link to this PC in place of the folder for the answer file' {
        $pc = Join-Path $script:scratch 'host'
        New-Item -ItemType Directory -Path $pc | Out-Null
        Mock -ModuleName Tiny11.Worker Mount-WindowsImage {
            $script:sim.mounted = Split-Path -Leaf ($ImagePath -replace '\\', '/')
            if ($script:sim.mounted -ne 'install.wim') { return }
            New-Item -ItemType Directory -Force -Path (Join-Path $script:mount 'Windows/System32') | Out-Null
            New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path (Join-Path $script:mount 'Windows/System32/Sysprep') -Target $pc | Out-Null
        }
        Invoke-Sim
        $script:sim.error | Should -Match 'is a link to'
        @(Get-ChildItem -LiteralPath $pc) | Should -BeNullOrEmpty
    }
    It 'recovers in the next build from a mount that was left behind' {
        $script:sim.failSaveOf = 'install.wim'; $script:sim.failDiscard = $true
        Invoke-Sim
        $script:sim.mounted | Should -Be 'install.wim'
        $script:sim.failSaveOf = $null; $script:sim.failDiscard = $false
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.mounted | Should -BeNullOrEmpty
    }
    It 'cleans up and releases the lock when the source cannot be dismounted' {
        Mock -ModuleName Tiny11.Worker Dismount-Tiny11Source { throw 'busy' }
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:tiny | Should -Not -Exist
        $script:sim.log[-1] | Should -Be 'unlock'
    }
    It 'builds in a scratch folder with [ ] in its name' {
        $script:scratch = Join-Path $script:scratch '[iso] work'
        $script:tiny  = Join-Path $script:scratch 'tiny11'
        $script:mount = Join-Path $script:scratch 'scratchdir'
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11HostTool {
            if ($Name -eq 'robocopy.exe') { Get-ChildItem -LiteralPath $script:iso | Copy-Item -Destination $Arguments[1] -Recurse -Force }
            elseif ($Arguments -contains '/Export-Image') { Set-Content -LiteralPath (Join-Path $script:tiny 'sources/install2.wim') -Value 'exported' }
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }
        Invoke-Sim
        $script:sim.error | Should -BeNullOrEmpty
        $script:tiny | Should -Not -Exist
    }
    It 'puts an answer file into the ISO that is written for the image: <Architecture>' -ForEach @(@{ Architecture = 'amd64' }, @{ Architecture = 'arm64' }) {
        # Without the bundled file the pipeline uses the module's own template, the shipped one.
        $script:sim.imageArchitecture = $Architecture
        Invoke-Sim -With @{ Catalog = [pscustomobject]@{ Path = (Join-Path $TestDrive 'no-file/catalog/catalog.json'); Items = $script:catalog.Items } }
        $script:sim.error | Should -BeNullOrEmpty
        [xml]$answer = $script:sim.answer
        $components = @($answer.GetElementsByTagName('component'))
        $components.Count | Should -BeGreaterThan 0
        $components | ForEach-Object { $_.processorArchitecture | Should -Be $Architecture }
        @($answer.GetElementsByTagName('FirstLogonCommands')).Count | Should -Be 1
    }
    It 'refuses a source with install.wim and <Other>, before anything is copied' -ForEach @(@{ Other = 'install.esd' }, @{ Other = 'install.swm' }) {
        $second = Join-Path $script:iso "sources/$Other"
        Set-Content -LiteralPath $second -Value 'another image'
        try { Invoke-Sim } finally { Remove-Item -LiteralPath $second }
        $script:sim.error | Should -Match "more than one Windows image.*install\.wim and $([regex]::Escape($Other))"
        $script:sim.log | Should -Not -Contain 'robocopy.exe'
        $script:tiny, $script:mount | Should -Not -Exist
        $script:sim.isoFiles | Should -BeNullOrEmpty
        $script:sim.log | Should -Contain 'dismount-source'
    }
    It 'stops before the copy when the image has another architecture' {
        Mock -ModuleName Tiny11.Worker Get-Tiny11WimArchitecture { throw "The image has the architecture '0'" }
        Invoke-Sim
        $script:sim.error | Should -Match "architecture '0'"
        $script:sim.log | Should -Not -Contain 'robocopy.exe'
    }
    It 'reads the architecture of the chosen edition from the source' {
        Invoke-Sim
        ($script:sim.log | Where-Object { $_ -like 'architecture *' }) -replace '\\+', '/' | Should -Be 'architecture Q:/sources/install.wim 6'
    }
    It 'builds with the answer file of the module when the bundled one is missing' {
        $elsewhere = Join-Path $TestDrive 'no-template/catalog'
        New-Item -ItemType Directory -Force -Path $elsewhere | Out-Null
        Invoke-Sim -With @{ Catalog = [pscustomobject]@{ Path = (Join-Path $elsewhere 'catalog.json'); Items = $script:catalog.Items } }
        $script:sim.error | Should -BeNullOrEmpty
    }
    It 'gives robocopy a small number of retries, so an unreadable file ends the build' {
        Invoke-Sim
        Should -Invoke -ModuleName Tiny11.Worker Invoke-Tiny11HostTool -Times 1 -Exactly -ParameterFilter { $Name -eq 'robocopy.exe' -and $Arguments -contains '/R:2' -and $Arguments -contains '/W:5' }
    }
    It 'unmounts an ISO the user had mounted before only when asked to (UnmountSource <Unmount>)' -ForEach @(@{ Unmount = $true }, @{ Unmount = $false }) {
        Mock -ModuleName Tiny11.Worker Mount-Tiny11Source { [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $false; IsoPath = 'C:\w.iso' } }
        Invoke-Sim -With @{ UnmountSource = $Unmount }
        ($script:sim.log -contains 'dismount-source') | Should -Be $Unmount
    }
    It 'never moves its progress backwards, with the real loop over the actions' {
        $script:realApply = Get-Command Invoke-Tiny11ApplyActions -Module Tiny11.Actions -CommandType Function
        Mock -ModuleName Tiny11.Actions Invoke-Tiny11Action { }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11ApplyActions { & $script:realApply @PesterBoundParameters }
        $items = @(foreach ($n in 1..3) { [pscustomobject]@{ id = "i$n"; category = 'other'; displayName = "Item $n"; actions = @([pscustomobject]@{ type = 'registry' }) } })
        $chosen = @{}; foreach ($i in $items) { $chosen[$i.id] = [pscustomobject]@{ ItemId = $i.id; EffectiveState = 'apply' } }
        Invoke-Sim -With @{ UnmountSource = $false; ResolvedSelections = $chosen; Catalog = [pscustomobject]@{ Path = $script:catalog.Path; Items = $items } }
        $script:sim.error | Should -BeNullOrEmpty
        $percents = @($script:sim.markers | ForEach-Object { $_.percent })
        @($script:sim.markers | Where-Object { $_.phase -eq 'apply' }).Count | Should -Be 3
        $percents | Should -Be @($percents | Sort-Object)
    }
    It 'stops with robocopy''s own words when the copy fails' {
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11HostTool { [pscustomobject]@{ ExitCode = 16; Output = @('ERROR 112 There is not enough space on the disk.') } }
        Invoke-Sim
        $script:sim.error | Should -Match 'robocopy failed \(exit 16\).*not enough space'
    }
}

# With the real loops over the actions, and a DISM that refuses to list the apps while a hive of
# the image is loaded: with that order, a real build of 1.0.31 removed no app and reported success.
Describe 'Invoke-Tiny11BuildPipeline and the apps of the image' {
    BeforeAll {
        $script:iso = Join-Path $TestDrive 'iso'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:iso 'sources') | Out-Null
        foreach ($n in 'install.wim', 'boot.wim') { Set-Content -LiteralPath (Join-Path $script:iso "sources/$n") -Value $n }
        New-PSDrive -Name Q -PSProvider FileSystem -Root $script:iso -Scope Global | Out-Null
        function New-CatalogItem { param($Id, $Action) [pscustomobject]@{ id = $Id; category = 'c'; displayName = "Item $Id"; actions = @($Action | ForEach-Object { [pscustomobject]$_ }) } }
        $script:items = @(
            New-CatalogItem 'news'  @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.BingNews' }
            New-CatalogItem 'tweak' @{ type = 'registry' }
            New-CatalogItem 'gone'  @{ type = 'provisioned-appx'; packagePrefix = 'Not.InThisEdition' }
            New-CatalogItem 'maps'  @{ type = 'registry' }, @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.WindowsMaps' }
            New-CatalogItem 'kept'  @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.WindowsStore' }
        )
        function Invoke-AppBuild {
            param([string[]]$Select = @('news', 'tweak', 'gone', 'maps'), $Token, $Items = $script:items)
            $resolved = @{}
            foreach ($i in $Items) { $resolved[$i.id] = [pscustomobject]@{ ItemId = $i.id; EffectiveState = $(if ($i.id -in $Select) { 'apply' } else { 'skip' }) } }
            $script:sim.error = $null
            try {
                Invoke-Tiny11BuildPipeline -Source 'C:\w.iso' -ImageIndex 6 -ScratchDir $script:scratch -OutputPath (Join-Path $script:scratch 'out/o.iso') -UnmountSource $false -FastBuild $true `
                    -Catalog ([pscustomobject]@{ Path = (Join-Path $TestDrive 'app/catalog/catalog.json'); Items = $Items }) -ResolvedSelections $resolved -CancellationToken $Token `
                    -ProgressCallback { param($m) $script:sim.markers.Add($m) } -WarningAction SilentlyContinue -WarningVariable said | Out-Null
            } catch { $script:sim.error = $_.Exception.Message }
            # What it says about apps. A PC can have warnings of its own, such as no place for the short links.
            $script:sim.absent = @($script:sim.markers | Where-Object { $_.phase -eq 'apps-absent' } | ForEach-Object { $_.step })
            $script:sim.renamed = @($said | ForEach-Object { "$_" } | Where-Object { $_ -match 'under a new name' } | Select-Object -Unique)
        }
    }
    AfterAll { Remove-PSDrive -Name Q -Scope Global -Force }
    BeforeEach {
        $script:scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:scratch | Out-Null
        $script:all = 'Microsoft.BingNews_4.5_x64__8w', 'Microsoft.WindowsMaps_5.1_x64__8w', 'Microsoft.WindowsStore_22.1_x64__8w'
        $script:sim = @{
            markers = [System.Collections.Generic.List[object]]::new(); log = [System.Collections.Generic.List[string]]::new(); error = $null
            apps = @($script:all); hives = $false; saved = $false; stuck = $null; failList = $false
            lists = 0; secondList = $null     # what DISM lists after the removal, when that is not the truth
            refuse = [System.Collections.Generic.Queue[int]]::new(); tries = 0     # exit codes for the removal of Maps
        }
        foreach ($c in 'Clear-Tiny11StaleHives', 'Clear-WindowsCorruptMountPoint', 'Exit-Tiny11BuildLock', 'Dismount-Tiny11Source', 'Install-Tiny11PostBootCleanup', 'Assert-Tiny11WimIntegrity') {
            Mock -ModuleName Tiny11.Worker $c { }
        }
        Mock -ModuleName Tiny11.Worker Enter-Tiny11BuildLock { 'the lock' }
        Mock -ModuleName Tiny11.Worker Get-Tiny11WimArchitecture { 'amd64' }
        Mock -ModuleName Tiny11.Worker Mount-Tiny11Source { [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $true; IsoPath = 'C:\w.iso' } }
        Mock -ModuleName Tiny11.Worker Resolve-Tiny11Oscdimg { 'oscdimg.exe' }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11Oscdimg { $script:sim.log.Add('iso') }
        Mock -ModuleName Tiny11.Worker Invoke-Tiny11HostTool {
            if ($Name -eq 'robocopy.exe') { Copy-Item -Path "$($script:iso)/*" -Destination $Arguments[1] -Recurse -Force }
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }
        Mock -ModuleName Tiny11.Worker Mount-WindowsImage { }
        Mock -ModuleName Tiny11.Worker Test-Tiny11ImageMounted { $false }
        Mock -ModuleName Tiny11.Wim Get-WindowsImage { }
        Mock -ModuleName Tiny11.Worker Dismount-Tiny11WimMount { if ($Save) { $script:sim.saved = $true }; [pscustomobject]@{ Saved = $Save; Released = $true; Message = $null } }
        Mock -ModuleName Tiny11.Worker Mount-Tiny11AllHives { $script:sim.hives = $true; $script:sim.log.Add('load') }
        Mock -ModuleName Tiny11.Worker Dismount-Tiny11AllHives { $script:sim.hives = $false; $script:sim.log.Add('unload') }
        Mock -ModuleName Tiny11.Actions Invoke-RegistryAction { $script:sim.log.Add("registry hives=$($script:sim.hives)") }
        Mock -ModuleName Tiny11.Actions.ProvisionedAppx Invoke-Tiny11HostTool {
            $what = "$($Arguments | Where-Object { $_ -match 'Appx' })"
            $script:sim.log.Add("$what hives=$($script:sim.hives)")
            if ($script:sim.hives -or $script:sim.failList) { return [pscustomobject]@{ ExitCode = 32; Output = @('Error: 32', 'An initialization error occurred.') } }     # measured
            $asked = "$($Arguments | Where-Object { $_ -like '/PackageName:*' })" -replace '^/PackageName:'
            if ($asked -like 'Microsoft.WindowsMaps_*') {
                $script:sim.tries++
                if ($script:sim.refuse.Count) { return [pscustomobject]@{ ExitCode = $script:sim.refuse.Dequeue(); Output = @('Access is denied.') } }
            }
            if ($asked -and $asked -ne $script:sim.stuck) { $script:sim.apps = @($script:sim.apps | Where-Object { $_ -ne $asked }) }
            $lists = if (-not $asked) { $script:sim.lists++; if ($script:sim.lists -eq 2 -and $script:sim.secondList) { & $script:sim.secondList } else { $script:sim.apps } }
            [pscustomobject]@{ ExitCode = 0; Output = @($lists | Where-Object { $_ } | ForEach-Object { 'DisplayName : x'; "PackageName : $_" }) }
        }
    }
    It 'removes the selected apps while no hive of the image is loaded, and changes the registry while they are' {
        Invoke-AppBuild
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.apps | Should -Be 'Microsoft.WindowsStore_22.1_x64__8w'
        @($script:sim.log | Where-Object { $_ -match 'Appx.*hives=True' }) | Should -BeNullOrEmpty
        @($script:sim.log | Where-Object { $_ -like 'registry*' }) | Should -Be @('registry hives=True', 'registry hives=True')
        $script:sim.saved | Should -BeTrue
    }
    It 'counts the items through both parts, and never moves its progress backwards' {
        Invoke-AppBuild
        $script:sim.error | Should -BeNullOrEmpty
        @($script:sim.markers | Where-Object { $_.phase -eq 'apply' } | ForEach-Object { $_.step }) | Should -Be @('1 of 5 : Item news', '2 of 5 : Item gone', '3 of 5 : Item maps', '4 of 5 : Item tweak', '5 of 5 : Item maps')
        $percents = @($script:sim.markers | ForEach-Object { $_.percent })
        $percents | Should -Be @($percents | Sort-Object)
    }
    It 'stops, and saves nothing, when <What>' -ForEach @(
        @{ What = 'DISM does not list the apps'; Set = @{ failList = $true }; Says = 'Get-ProvisionedAppxPackages failed \(exit 32\)' }
        @{ What = 'DISM lists no app at all'; Set = @{ apps = @() }; Says = 'DISM lists no app at all in this image' }
        @{ What = 'an app is still there although DISM reported its removal'; Set = @{ stuck = 'Microsoft.WindowsMaps_5.1_x64__8w' }; Says = 'still in the image.*: Microsoft\.WindowsMaps_5\.1_x64__8w\. Keep the app \(Step 2, or your profile\), or try the build again\.' }
        @{ What = 'DISM lists nothing after the removal, although an app was to stay'; Set = @{ secondList = { } }; Says = 'not whole.*\(1\): Microsoft\.WindowsStore_22\.1_x64__8w' }
        @{ What = 'DISM''s list after the removal is cut in the middle'; Says = 'not whole.*\(2\): Microsoft\.WindowsStore_22\.1_x64__8w, Microsoft\.YourPhone_1_x64__8w'
            Set = @{ apps = 'Microsoft.BingNews_4.5_x64__8w', 'Microsoft.GamingApp_2_x64__8w', 'Microsoft.WindowsMaps_5.1_x64__8w', 'Microsoft.WindowsStore_22.1_x64__8w', 'Microsoft.YourPhone_1_x64__8w'; secondList = { $script:sim.apps[0] } } }
    ) {
        foreach ($k in $Set.Keys) { $script:sim[$k] = $Set[$k] }
        Invoke-AppBuild
        $script:sim.error | Should -Match $Says
        $script:sim.error | Should -Not -Match 'BingNews|InThisEdition'
        $script:sim.saved | Should -BeFalse
        $script:sim.log | Should -Not -Contain 'iso'
        $script:sim.markers.phase | Should -Not -Contain 'complete'
    }
    It 'tries the removal of an app a second time when a file of the image is in use (exit 32)' {
        Mock -ModuleName Tiny11.Actions.ProvisionedAppx Start-Sleep { }
        $script:sim.refuse.Enqueue(32)
        Invoke-AppBuild
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.tries | Should -Be 2
        $script:sim.apps | Should -Be 'Microsoft.WindowsStore_22.1_x64__8w'
        Should -Invoke -ModuleName Tiny11.Actions.ProvisionedAppx Start-Sleep -Times 1 -Exactly
    }
    It 'stops, saves nothing, and says what to do, when DISM refuses to remove an app: exit <Codes>' -ForEach @(@{ Codes = @(32, 32); Tries = 2 }, @{ Codes = @(5); Tries = 1 }, @{ Codes = @(32, 5); Tries = 2 }) {
        Mock -ModuleName Tiny11.Actions.ProvisionedAppx Start-Sleep { }
        foreach ($c in $Codes) { $script:sim.refuse.Enqueue($c) }
        Invoke-AppBuild
        $script:sim.error | Should -BeLike "'Item maps' could not be removed from the image. Keep the app (Step 2, or your profile), or try the build again. DISM said: *Microsoft.WindowsMaps_5.1_x64__8w (exit $($Codes[-1])): Access is denied."
        $script:sim.tries | Should -Be $Tries
        $script:sim.saved | Should -BeFalse
        $script:sim.log | Should -Not -Contain 'iso'
    }
    It 'goes on with an empty list after the removal when every app was to go' {
        Invoke-AppBuild -Select 'news', 'maps', 'kept'
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.apps | Should -BeNullOrEmpty
        $script:sim.lists | Should -Be 2
        $script:sim.saved | Should -BeTrue
    }
    It 'takes a name in other letter case for the same app' {
        $script:sim.secondList = { $script:sim.apps | ForEach-Object { $_.ToUpperInvariant() } }
        Invoke-AppBuild
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.lists | Should -Be 2
        $script:sim.saved | Should -BeTrue
    }
    It 'puts the selected apps that today''s Windows does not have into the log, and warns about none of them' {
        # The apps of an untouched image from the Windows 11 ISO of build 26300, x64, and the real catalog with everything selected.
        $names = @(
            'Clipchamp.Clipchamp', 'Microsoft.ApplicationCompatibilityEnhancements', 'Microsoft.AV1VideoExtension', 'Microsoft.AVCEncoderVideoExtension',
            'Microsoft.BingNews', 'Microsoft.BingSearch', 'Microsoft.BingWeather', 'Microsoft.DesktopAppInstaller', 'Microsoft.GamingApp',
            'Microsoft.GetHelp', 'Microsoft.HEIFImageExtension', 'Microsoft.HEVCVideoExtension', 'Microsoft.MicrosoftOfficeHub',
            'Microsoft.MicrosoftSolitaireCollection', 'Microsoft.MicrosoftStickyNotes', 'Microsoft.MPEG2VideoExtension', 'Microsoft.OutlookForWindows',
            'Microsoft.Paint', 'Microsoft.PowerAutomateDesktop', 'Microsoft.RawImageExtension', 'Microsoft.ScreenSketch', 'Microsoft.SecHealthUI',
            'Microsoft.StorePurchaseApp', 'Microsoft.Todos', 'Microsoft.VP9VideoExtensions', 'Microsoft.WebMediaExtensions',
            'Microsoft.WebpImageExtension', 'Microsoft.Windows.DevHome', 'Microsoft.Windows.Photos', 'Microsoft.WindowsAlarms',
            'Microsoft.WindowsCalculator', 'Microsoft.WindowsCamera', 'Microsoft.WindowsFeedbackHub', 'Microsoft.WindowsNotepad',
            'Microsoft.WindowsSoundRecorder', 'Microsoft.WindowsStore', 'Microsoft.WindowsTerminal', 'Microsoft.Xbox.TCUI',
            'Microsoft.XboxGamingOverlay', 'Microsoft.XboxIdentityProvider', 'Microsoft.XboxSpeechToTextOverlay', 'Microsoft.YourPhone',
            'Microsoft.ZuneMusic', 'MicrosoftCorporationII.QuickAssist', 'MicrosoftWindows.Client.WebExperience', 'MicrosoftWindows.CrossDevice',
            'MSTeams'
        )
        $names.Count | Should -Be 47
        $script:sim.apps = @($names | ForEach-Object { "${_}_1.0_x64__8w" })
        $items = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot '../catalog/catalog.json') -Raw | ConvertFrom-Json).items | Where-Object { $_.actions.type -contains 'provisioned-appx' })
        $wanted = @($items.actions.packagePrefix)
        Invoke-AppBuild -Items $items -Select $items.id
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.renamed | Should -BeNullOrEmpty
        $absent = @($wanted | Where-Object { $_ -notin $names })
        $absent.Count | Should -BeGreaterThan 0
        $script:sim.absent | Should -Be "Selected, but not in this edition of Windows ($($absent.Count)): $($absent -join ', ')"
        @($script:sim.apps -replace '_.*') | Should -Be @($names | Where-Object { $_ -notin $wanted })
    }
    It 'warns, and names both, when a selected app seems to be there under a new name' {
        # It happened: 1.0.31 asked for the first name, and Windows has the second.
        $script:sim.apps += 'MicrosoftWindows.CrossDevice_1.0_x64__cw'
        $items = @(New-CatalogItem 'news' @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.BingNews' }; New-CatalogItem 'cross' @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.Windows.CrossDevice' })
        Invoke-AppBuild -Items $items -Select 'news', 'cross'
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.absent | Should -Be 'Selected, but not in this edition of Windows (1): Microsoft.Windows.CrossDevice'
        $script:sim.renamed | Should -Be "'Item cross' (Microsoft.Windows.CrossDevice) is not in this image, but MicrosoftWindows.CrossDevice is. It may be the same app under a new name, and it is not removed."
        $script:sim.apps | Should -Contain 'MicrosoftWindows.CrossDevice_1.0_x64__cw'
    }
    It 'does not warn when the catalog knows that name too, <How>' -ForEach @(@{ How = 'and it is selected'; Select = 'old', 'new'; Stays = $false }, @{ How = 'and it was to stay'; Select = 'old', 'news'; Stays = $true }) {
        $script:sim.apps += 'MicrosoftWindows.CrossDevice_1.0_x64__cw'
        $items = @(
            New-CatalogItem 'old' @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.Windows.CrossDevice' }
            New-CatalogItem 'new' @{ type = 'provisioned-appx'; packagePrefix = 'MicrosoftWindows.CrossDevice' }
            New-CatalogItem 'news' @{ type = 'provisioned-appx'; packagePrefix = 'Microsoft.BingNews' }
        )
        Invoke-AppBuild -Items $items -Select $Select
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.renamed | Should -BeNullOrEmpty
        ($script:sim.apps -contains 'MicrosoftWindows.CrossDevice_1.0_x64__cw') | Should -Be $Stays
    }
    It 'says nothing about absent apps when every selected one is there' {
        Invoke-AppBuild -Select 'news', 'maps'
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.absent | Should -BeNullOrEmpty
        $script:sim.renamed | Should -BeNullOrEmpty
    }
    It 'does not ask DISM about apps when none is selected' {
        $script:sim.failList = $true
        Invoke-AppBuild -Select 'tweak'
        $script:sim.error | Should -BeNullOrEmpty
        @($script:sim.log | Where-Object { $_ -match 'Appx' }) | Should -BeNullOrEmpty
    }
    It 'reads the list anew in a second build in the same window' {
        Invoke-AppBuild
        $script:sim.apps = @($script:all)
        Invoke-AppBuild
        $script:sim.error | Should -BeNullOrEmpty
        $script:sim.apps | Should -Be 'Microsoft.WindowsStore_22.1_x64__8w'
    }
    It 'can be canceled between the apps and the registry' {
        $token = [pscustomobject]@{}
        Add-Member -InputObject $token -MemberType ScriptProperty -Name IsCancellationRequested -Value { $script:sim.apps.Count -lt 3 }
        Invoke-AppBuild -Token $token
        $script:sim.error | Should -Match 'canceled by user'
        $script:sim.log | Should -Not -Contain 'load'
        $script:sim.saved | Should -BeFalse
    }
}

Describe 'Invoke-Tiny11BuildPipeline and the build lock' {
    It 'does nothing at all when another build is running' {
        Mock -ModuleName Tiny11.Worker Enter-Tiny11BuildLock { throw 'Another tiny11options build is already running on this PC.' }
        Mock -ModuleName Tiny11.Worker Clear-Tiny11StaleHives { }
        Mock -ModuleName Tiny11.Worker Mount-Tiny11Source { }
        $scratch = Join-Path $TestDrive 'locked-out'
        { Invoke-Tiny11BuildPipeline -Source 'C:\w.iso' -ImageIndex 1 -ScratchDir $scratch -OutputPath (Join-Path $scratch 'o.iso') -UnmountSource $true `
            -Catalog ([pscustomobject]@{ Items = @() }) -ResolvedSelections @{ x = 1 } -ProgressCallback { } } | Should -Throw -ExpectedMessage '*already running*'
        # The hives of the running build have the same names, so they must not be "recovered".
        Should -Invoke -ModuleName Tiny11.Worker Clear-Tiny11StaleHives -Times 0 -Exactly
        $scratch | Should -Not -Exist
    }
}

Describe 'Get-Sha256' {
    It 'gives the SHA-256 of a file, and lets go of the file' {
        $file = Join-Path $TestDrive '[1] abc.bin'
        [System.IO.File]::WriteAllText($file, 'abc')     # the example of the standard, FIPS 180-2
        & (Get-Module Tiny11.Worker) { param($Path) Get-Sha256 -Path $Path } $file | Should -Be 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'
        { [System.IO.File]::Delete($file) } | Should -Not -Throw
    }
}

Describe 'Resolve-Tiny11Oscdimg' {
    BeforeEach {
        $script:cache = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:cache | Out-Null
        $script:exe = Join-Path $script:cache 'oscdimg.exe'
        $script:good = 'the pinned tool'
        # The stand-in "pinned" hash is the hash of $good; every other content is a mismatch.
        Mock -ModuleName Tiny11.Worker Get-Sha256 {
            $text = [System.IO.File]::ReadAllText($Path)
            if ($text -eq 'the pinned tool') { 'F5129F313ED7EB46F2677CF522E64264A225F226307ED0DDB52BB14C46E7CFDD' } else { '00' }
        }
        Mock -ModuleName Tiny11.Worker Get-AdkOscdimgPath { }
        $script:served = $script:good
        Mock -ModuleName Tiny11.Worker Invoke-WebRequest { [System.IO.File]::WriteAllText($OutFile, $script:served) }
    }
    It 'downloads the file, checks it and only then gives it its name' {
        Resolve-Tiny11Oscdimg -CacheDir $script:cache | Should -Be $script:exe
        Should -Invoke -ModuleName Tiny11.Worker Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $OutFile -ne $script:exe -and $UseBasicParsing }
        @(Get-ChildItem -LiteralPath $script:cache -Force).Name | Should -Be 'oscdimg.exe'
    }
    It 'uses a cached copy that matches, without a download' {
        [System.IO.File]::WriteAllText($script:exe, $script:good)
        Resolve-Tiny11Oscdimg -CacheDir $script:cache | Should -Be $script:exe
        Should -Invoke -ModuleName Tiny11.Worker Invoke-WebRequest -Times 0 -Exactly
    }
    It 'replaces a cached copy that does not match (cut off, or put there by another program)' {
        [System.IO.File]::WriteAllText($script:exe, 'something else')
        Resolve-Tiny11Oscdimg -CacheDir $script:cache | Should -Be $script:exe
        [System.IO.File]::ReadAllText($script:exe) | Should -Be $script:good
    }
    It 'refuses a download that does not match, and leaves nothing to run' {
        $script:served = 'tampered'
        { Resolve-Tiny11Oscdimg -CacheDir $script:cache } | Should -Throw -ExpectedMessage '*oscdimg.exe*does not match*'
        Get-ChildItem -LiteralPath $script:cache -Force | Should -BeNullOrEmpty
    }
    It 'says what to do when there is no internet' {
        Mock -ModuleName Tiny11.Worker Invoke-WebRequest { throw 'The remote name could not be resolved' }
        { Resolve-Tiny11Oscdimg -CacheDir $script:cache } | Should -Throw -ExpectedMessage '*could not be downloaded*remote name*internet*Deployment*'
        Get-ChildItem -LiteralPath $script:cache -Force | Should -BeNullOrEmpty
    }
    It 'uses the copy of an installed ADK as it is' {
        Mock -ModuleName Tiny11.Worker Get-AdkOscdimgPath { 'K:\Windows Kits\oscdimg.exe' }
        Resolve-Tiny11Oscdimg -CacheDir $script:cache | Should -BeLike '*Windows Kits*oscdimg.exe'
        Should -Invoke -ModuleName Tiny11.Worker Invoke-WebRequest -Times 0 -Exactly
    }
}
