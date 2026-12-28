Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Iso'

Describe "Resolve-Tiny11Source" {
    It "treats single-letter input as drive letter"  { (Resolve-Tiny11Source -InputPath 'E').Kind | Should -Be 'DriveLetter' }
    It "treats E: as drive letter"                    { (Resolve-Tiny11Source -InputPath 'E:').DriveLetter | Should -Be 'E' }
    It "treats E:\\ as drive letter"                  { (Resolve-Tiny11Source -InputPath 'E:\').Kind | Should -Be 'DriveLetter' }
    It "treats path ending in .iso as iso file"       {
        $r = Resolve-Tiny11Source -InputPath 'C:\foo.iso'
        $r.Kind | Should -Be 'IsoFile'; $r.IsoPath | Should -Be 'C:\foo.iso'
    }
    It "throws on unrecognized input"                 { { Resolve-Tiny11Source -InputPath 'C:\not-an-iso.txt' } | Should -Throw }
    It "rejects non-.iso file paths like .img" {
        # COUPLED CONSTRAINT (d637289 review item): the C# DismountSourceIsoIfApplicable
        # in launcher/Gui/Handlers/BuildHandlers.cs filters _activeSource on
        # EndsWith(".iso"). That filter is functionally correct ONLY because this
        # upstream resolver rejects non-.iso file paths. If you loosen this to
        # accept .img (USB Setup media often arrives as .img), you MUST also
        # update DismountSourceIsoIfApplicable's filter -- otherwise post-cancel
        # the user's mounted source will stay attached. Both sides change together.
        { Resolve-Tiny11Source -InputPath 'C:\Win11.img' } | Should -Throw
    }
}

Describe "Mount-Tiny11Source / Get-Tiny11Editions" {
    BeforeEach {
        Mock -CommandName 'Mount-DiskImage' -MockWith { [pscustomobject]@{ ImagePath = $ImagePath; Attached = $true } } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Get-Tiny11VolumeForImage' -MockWith { [pscustomobject]@{ DriveLetter = 'F' } } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Get-DiskImage'   -MockWith { [pscustomobject]@{ Attached = $false } } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Get-WindowsImage' -MockWith {
            @(
                [pscustomobject]@{ ImageIndex=1; ImageName='Windows 11 Home'; Architecture='x64'; Languages=@('en-US') }
                [pscustomobject]@{ ImageIndex=6; ImageName='Windows 11 Pro';  Architecture='x64'; Languages=@('en-US') }
            )
        } -ModuleName 'Tiny11.Iso'
    }
    It "mounts an ISO file and returns drive letter + mountedByUs=true" {
        $r = Mount-Tiny11Source -InputPath 'C:\Win11.iso'
        $r.DriveLetter | Should -Be 'F'; $r.MountedByUs | Should -BeTrue
    }
    It "reports an ISO the user had already mounted as not ours, so no caller detaches it" {
        Mock -CommandName 'Get-DiskImage' -MockWith { [pscustomobject]@{ Attached = $true } } -ModuleName 'Tiny11.Iso'
        $r = Mount-Tiny11Source -InputPath 'C:\Win11.iso'
        $r.DriveLetter, $r.MountedByUs, $r.IsoPath | Should -Be @('F', $false, 'C:\Win11.iso')
    }
    It "detaches the ISO again when Windows gives it no drive letter (was attached before: <Before>)" -ForEach @(@{ Before = $false; Detached = 1 }, @{ Before = $true; Detached = 0 }) {
        $script:attached = $Before
        Mock -CommandName 'Get-DiskImage' -MockWith { [pscustomobject]@{ Attached = $script:attached } } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Mount-DiskImage' -MockWith { $script:attached = $true; [pscustomobject]@{ ImagePath = $ImagePath } } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Dismount-DiskImage' -MockWith { $script:attached = $false } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Get-Tiny11VolumeForImage' -MockWith { } -ModuleName 'Tiny11.Iso'
        $script:clock = [datetime]'2026-01-01'
        Mock -CommandName 'Get-Date' -MockWith { $script:clock = $script:clock.AddSeconds(3); $script:clock } -ModuleName 'Tiny11.Iso'
        Mock -CommandName 'Start-Sleep' -MockWith { } -ModuleName 'Tiny11.Iso'
        { Mount-Tiny11Source -InputPath 'C:\Win11.iso' } | Should -Throw -ExpectedMessage '*no drive letter*'
        Should -Invoke -CommandName 'Dismount-DiskImage' -ModuleName 'Tiny11.Iso' -Times $Detached -Exactly
    }
    It "accepts an image index the source has and refuses one it does not have, naming the editions" {
        $editions = @([pscustomobject]@{ ImageIndex=1; ImageName='Windows 11 Home' }, [pscustomobject]@{ ImageIndex=6; ImageName='Windows 11 Pro' })
        { Assert-Tiny11ImageIndex -Editions $editions -ImageIndex 6 } | Should -Not -Throw
        { Assert-Tiny11ImageIndex -Editions $editions -ImageIndex 5 } | Should -Throw -ExpectedMessage '*no edition with index 5*Windows 11 Home (index 1); Windows 11 Pro (index 6)*'
    }
    It "skips mount when input is a drive letter; mountedByUs=false" {
        $r = Mount-Tiny11Source -InputPath 'E:'
        $r.DriveLetter | Should -Be 'E'; $r.MountedByUs | Should -BeFalse
    }
    It "enumerates editions from install.wim" {
        Mock -CommandName 'Test-Path' -MockWith { "$LiteralPath$Path" -eq 'F:\sources\install.wim' } -ModuleName 'Tiny11.Iso'
        $editions = Get-Tiny11Editions -DriveLetter 'F'
        $editions.Count | Should -Be 2
        $editions[1].ImageIndex | Should -Be 6; $editions[1].ImageName | Should -Be 'Windows 11 Pro'
    }
    It "enumerates editions from install.esd when that is the only image" {
        Mock -CommandName 'Test-Path' -MockWith { "$LiteralPath$Path" -eq 'F:\sources\install.esd' } -ModuleName 'Tiny11.Iso'
        @(Get-Tiny11Editions -DriveLetter 'F').Count | Should -Be 2
        Should -Invoke -CommandName 'Get-WindowsImage' -ModuleName 'Tiny11.Iso' -Times 1 -Exactly -ParameterFilter { $ImagePath -eq 'F:\sources\install.esd' }
    }
    It "reads no edition, and says why, from a source with <Files>" -ForEach @(
        @{ Files = @('install.wim', 'install.esd'); Says = '*more than one Windows image*install.wim and install.esd*could still install the other*' }
        @{ Files = @('install.wim', 'install.swm'); Says = '*more than one Windows image*install.wim and install.swm*' }
        @{ Files = @('install.esd', 'install.swm'); Says = '*more than one Windows image*install.esd and install.swm*' }
        @{ Files = @('install.swm');                Says = '*split into parts*install.swm*' }
        @{ Files = @('boot.wim');                   Says = 'Drive F: does not contain sources\install.wim or install.esd' }
    ) {
        $script:there = @($Files | ForEach-Object { "F:\sources\$_" })
        Mock -CommandName 'Test-Path' -MockWith { "$LiteralPath$Path" -in $script:there } -ModuleName 'Tiny11.Iso'
        { Get-Tiny11Editions -DriveLetter 'F' } | Should -Throw -ExpectedMessage $Says
        Should -Invoke -CommandName 'Get-WindowsImage' -ModuleName 'Tiny11.Iso' -Times 0 -Exactly
    }
}

Describe 'The path of the ISO' {
    BeforeEach {
        $script:asked = [System.Collections.Generic.List[string]]::new()
        $script:attached = $false
        Mock -CommandName 'Get-DiskImage'      -ModuleName 'Tiny11.Iso' -MockWith { $script:asked.Add("get $ImagePath"); [pscustomobject]@{ Attached = $script:attached } }
        Mock -CommandName 'Mount-DiskImage'    -ModuleName 'Tiny11.Iso' -MockWith { $script:asked.Add("mount $ImagePath"); $script:attached = $true; [pscustomobject]@{ ImagePath = "$ImagePath" } }
        Mock -CommandName 'Dismount-DiskImage' -ModuleName 'Tiny11.Iso' -MockWith { $script:asked.Add("dismount $ImagePath") }
        Mock -CommandName 'Get-Tiny11VolumeForImage' -ModuleName 'Tiny11.Iso' -MockWith { [pscustomobject]@{ DriveLetter = 'F' } }
        function Invoke-MountAndDismount {
            # Mounts $Source from the folder $From, and dismounts from somewhere else.
            param([string]$Source, [string]$From)
            Push-Location -LiteralPath $From
            try { $mount = Mount-Tiny11Source -InputPath $Source } finally { Pop-Location }
            Dismount-Tiny11Source -IsoPath $mount.IsoPath -MountedByUs $mount.MountedByUs
            $mount.IsoPath
        }
    }
    It 'is made full, from the location of PowerShell, for the mount and for the dismount: <Source>' -ForEach @(
        @{ Source = 'Win11.iso' }
        @{ Source = 'Win11[x64].iso' }
        @{ Source = Join-Path '..' 'Win11[x64].iso' }
    ) {
        $work = Join-Path (Join-Path $TestDrive ([guid]::NewGuid().ToString())) 'where [the] user is'
        [System.IO.Directory]::CreateDirectory($work) | Out-Null
        # Read as a pattern, Win11[x64].iso is this neighbor.
        foreach ($d in $work, (Split-Path -Parent $work)) { [System.IO.File]::WriteAllText((Join-Path $d 'Win11x.iso'), 'another ISO') }
        Push-Location -LiteralPath $work
        $work = (Get-Location).ProviderPath
        Pop-Location
        $full = Join-Path $(if ($Source -like '..*') { Split-Path -Parent $work } else { $work }) (Split-Path -Leaf $Source)
        [Environment]::CurrentDirectory | Should -Not -Be $work     # a process and its PowerShell have a location each
        Invoke-MountAndDismount -Source $Source -From $work | Should -BeExactly $full
        $script:asked | Should -BeExactly @("get $full", "mount $full", "get $full", "dismount $full")
    }
    It 'stays as it is when it is full: <Source>' -ForEach @(
        @{ Source = 'C:\isos\Win11[x64].iso' }, @{ Source = 'c:/isos/Win11.iso' }, @{ Source = '\\server\share\Win11[x64].iso' }
    ) {
        Invoke-MountAndDismount -Source $Source -From $TestDrive | Should -BeExactly $Source
        $script:asked | Should -BeExactly @("get $Source", "mount $Source", "get $Source", "dismount $Source")
    }
    It 'is not made from a drive letter, also when a folder of that name is there: <Source>' -ForEach @(@{ Source = 'e' }, @{ Source = 'E:' }, @{ Source = 'E:\' }) {
        $work = New-Item -ItemType Directory -Path (Join-Path $TestDrive "$([guid]::NewGuid())/e")
        Push-Location -LiteralPath $work.Parent.FullName
        try { $r = Mount-Tiny11Source -InputPath $Source } finally { Pop-Location }
        $r.DriveLetter, $r.IsoPath | Should -BeExactly @('E', $null)
        $script:asked | Should -BeNullOrEmpty
    }
}

Describe 'An output ISO that is the source ISO' {
    BeforeAll {
        # Every way to write the name of one file. Each returns the other name, or throws when this PC does not offer it.
        function New-OtherName {
            param([string]$Kind, [string]$Iso)
            $dir = Split-Path -Parent $Iso; $leaf = Split-Path -Leaf $Iso
            switch ($Kind) {
                'the same path'            { $Iso }
                'other letter case'        { Join-Path $dir $leaf.ToUpperInvariant() }
                'a path with ..'           { Join-Path (Join-Path (Join-Path $dir 'x') '..') $leaf }
                'forward slashes'          { $Iso.Replace('\', '/') }
                'a relative path'          { $leaf }
                'a hard link'              { (New-Item -ItemType HardLink -Path (Join-Path $dir 'hard.iso') -Target $Iso).FullName }
                'a symbolic link'          { (New-Item -ItemType SymbolicLink -Path (Join-Path $dir 'soft.iso') -Target $Iso).FullName }
                'a folder that is a link'  {
                    $link = "$dir-link"
                    New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $link -Target $dir | Out-Null
                    $script:links.Add($link)
                    Join-Path $link $leaf
                }
                'a short 8.3 name'         {
                    $short = (New-Object -ComObject Scripting.FileSystemObject).GetFile($Iso).ShortPath
                    if ((Split-Path -Leaf $short) -notmatch '~') { throw "No short name was made for '$Iso', so this row proves nothing: '$short'." }
                    $short
                }
                'a drive made with subst'  { $drive = New-DriveLetter; Invoke-Tool subst $drive $dir; $script:undo.Add({ & subst.exe $drive /d }.GetNewClosure()); "$drive\$leaf" }
                'a network path'           { "\\localhost\$($Iso.Substring(0, 1))`$$($Iso.Substring(2))" }
                'a mapped network drive'   {
                    $drive = New-DriveLetter
                    Invoke-Tool net use $drive "\\localhost\$($Iso.Substring(0, 1))`$" '/persistent:no'
                    $script:undo.Add({ & net.exe use $drive /delete /y }.GetNewClosure())
                    "$drive$($Iso.Substring(2))"
                }
            }
        }
    }
    BeforeEach {
        $script:undo = [System.Collections.Generic.List[scriptblock]]::new(); $script:links = [System.Collections.Generic.List[string]]::new()
        $script:dir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "isos-$([guid]::NewGuid().ToString('N'))")).FullName
        $script:source = Join-Path $script:dir 'Win11 25H2 English x64.iso'
        Set-Content -LiteralPath $script:source -Value 'the ISO of the user'
    }
    AfterEach {
        foreach ($step in $script:undo) { & $step | Out-Null }
        foreach ($link in $script:links) { [System.IO.Directory]::Delete($link) }     # the link only
        Get-Content -LiteralPath $script:source | Should -Be 'the ISO of the user'
    }
    It 'is refused, and both paths are named: <Kind>' -ForEach @(
        'the same path', 'other letter case', 'a path with ..', 'forward slashes', 'a relative path', 'a hard link', 'a symbolic link', 'a folder that is a link',
        'a short 8.3 name', 'a drive made with subst', 'a network path', 'a mapped network drive' | ForEach-Object { @{ Kind = $_ } }
    ) {
        $output = New-OtherName -Kind $Kind -Iso $script:source
        if ($Kind -notin 'other letter case', 'a relative path') { $output | Should -Exist }
        $named = if ($Kind -eq 'a relative path') { $script:source } else { [System.IO.Path]::GetFullPath($output) }
        Push-Location -LiteralPath $script:dir
        try { { Assert-Tiny11OutputIsNotSource -Source $script:source -OutputPath $output } | Should -Throw -ExpectedMessage "The output ISO '$named' is the source ISO '$($script:source)', which the build would overwrite.*" }
        finally { Pop-Location }
    }
    It 'is refused when the source is the relative path' {
        Push-Location -LiteralPath $script:dir
        try { { Assert-Tiny11OutputIsNotSource -Source (Split-Path -Leaf $script:source) -OutputPath $script:source } | Should -Throw -ExpectedMessage 'The output ISO * is the source ISO *' }
        finally { Pop-Location }
    }
    It 'is refused while another program has the ISO open and shares it with nobody' {
        # More than Windows does with an ISO that is attached.
        $output = New-OtherName -Kind 'a hard link' -Iso $script:source
        $open = [System.IO.File]::Open($script:source, 'Open', 'Read', 'None')
        try { { Assert-Tiny11OutputIsNotSource -Source $script:source -OutputPath $output } | Should -Throw -ExpectedMessage 'The output ISO * is the source ISO *' }
        finally { $open.Dispose() }
    }
    It 'is told from another ISO, also one of the same size and date' {
        $other = Join-Path $script:dir 'tiny11.iso'
        Copy-Item -LiteralPath $script:source -Destination $other
        (Get-Item -LiteralPath $other).LastWriteTimeUtc | Should -Be (Get-Item -LiteralPath $script:source).LastWriteTimeUtc
        { Assert-Tiny11OutputIsNotSource -Source $script:source -OutputPath $other } | Should -Not -Throw
    }
    It 'is not looked for where there is no file: <What>' -ForEach @(
        @{ What = 'a new name beside the source'; Output = 'new.iso' }, @{ What = 'a folder that does not exist'; Output = 'no/such/new.iso' }, @{ What = 'a link that leads nowhere'; Output = 'dead.iso' }
    ) {
        if ($Output -eq 'dead.iso') { New-Item -ItemType SymbolicLink -Path (Join-Path $script:dir $Output) -Target (Join-Path $script:dir 'gone') | Out-Null }
        { Assert-Tiny11OutputIsNotSource -Source $script:source -OutputPath (Join-Path $script:dir $Output) } | Should -Not -Throw
    }
    It 'leaves a source that does not exist to the mount' {
        { Assert-Tiny11OutputIsNotSource -Source (Join-Path $script:dir 'gone.iso') -OutputPath $script:source } | Should -Not -Throw
    }
    Context 'when the source is a drive letter' {
        BeforeEach {
            $script:asked = 0
            $script:attached = { }
            Mock -ModuleName Tiny11.Iso Get-DiskImageOfDrive { $script:asked++; & $script:attached }
        }
        It 'is refused when it is the ISO that is attached there: <Drive>' -ForEach @(@{ Drive = 'E' }, @{ Drive = 'e:' }, @{ Drive = 'E:\' }) {
            $script:attached = { [pscustomobject]@{ ImagePath = $script:source; Attached = $true } }
            { Assert-Tiny11OutputIsNotSource -Source $Drive -OutputPath $script:source } | Should -Throw -ExpectedMessage "The output ISO '$($script:source)' is the source ISO '$($script:source)', which the build would overwrite.*"
            Should -Invoke -ModuleName Tiny11.Iso Get-DiskImageOfDrive -Times 1 -Exactly -ParameterFilter { $DriveLetter -ceq 'E' }
        }
        It 'goes on, without a word, when <What>' -ForEach @(
            @{ What = 'another ISO is attached there';     Attached = { [pscustomobject]@{ ImagePath = "$($script:source).other.iso"; Attached = $true } } }
            @{ What = 'it is a real DVD, or a USB stick';   Attached = { } }
            @{ What = 'Windows names no file';              Attached = { [pscustomobject]@{ ImagePath = $null; Attached = $true } } }
            @{ What = 'Windows does not answer';            Attached = { throw 'Invalid property' } }
        ) {
            Set-Content -LiteralPath "$($script:source).other.iso" -Value 'the attached ISO'
            $script:attached = $Attached
            $said = Assert-Tiny11OutputIsNotSource -Source 'E:' -OutputPath $script:source 2>&1 3>&1
            $said | Should -BeNullOrEmpty
            $script:asked | Should -Be 1
        }
        It 'asks Windows nothing when there is no output file yet' {
            Assert-Tiny11OutputIsNotSource -Source 'E:' -OutputPath (Join-Path $script:dir 'new.iso')
            $script:asked | Should -Be 0
        }
    }
    It 'goes on, by the real commands of Windows, when the source is a drive that is no ISO' {
        # An error of the commands themselves passes silently in the app, so a wrong parameter would not show there.
        $said = $null
        try { $said = & (Get-Module Tiny11.Iso) { Get-DiskImageOfDrive -DriveLetter 'C' } } catch { $_.FullyQualifiedErrorId | Should -Not -Match 'NotFoundException|ParameterNotFound|ParameterArgument|AmbiguousParameterSet|MissingMandatory' }
        $said | Should -BeNullOrEmpty
        (Get-Command Get-DiskImage).Parameters['Volume'].ParameterSets.Values.ValueFromPipeline | Should -Contain $true
        Assert-Tiny11OutputIsNotSource -Source 'C:' -OutputPath $script:source
    }
    It 'is refused in Windows PowerShell 5.1, which the app uses, and another ISO is not' {
        $hard = New-OtherName -Kind 'a hard link' -Iso $script:source
        $other = Join-Path $script:dir 'tiny11.iso'
        Set-Content -LiteralPath $other -Value 'an earlier build'
        $file = Join-Path $script:dir 'ask.ps1'
        Set-Content -LiteralPath $file -Value @"
Import-Module '$((Resolve-Path (Join-Path $PSScriptRoot '../src/Tiny11.Iso.psm1')).Path)'
foreach (`$output in '$other', '$hard') { try { Assert-Tiny11OutputIsNotSource -Source '$($script:source)' -OutputPath `$output; 'fine' } catch { `$_.Exception.Message } }
"@
        $said = @(& (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { "$_" })
        $said.Count | Should -Be 2 -Because "$said"
        $said[0] | Should -Be 'fine'
        # Not the whole paths: 5.1 writes out a short name such as RUNNER~1 in them.
        $said[1] | Should -BeLike "The output ISO '*\hard.iso' is the source ISO '*\$(Split-Path -Leaf $script:source)'*"
    }
}

Describe 'An ISO inside a folder that the build deletes' {
    BeforeEach {
        # Through GetFullPath, as in the message: it writes out a short name such as RUNNER~1.
        $script:scratch = [System.IO.Path]::GetFullPath((New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))).FullName)
        $script:work = Join-Path $script:scratch 'tiny11'
        $script:far = Join-Path $script:scratch 'isos'
        New-Item -ItemType Directory -Path $script:work, $script:far, (Join-Path $script:work 'deep') | Out-Null
        foreach ($d in $script:work, $script:far, (Join-Path $script:work 'deep')) { Set-Content -LiteralPath (Join-Path $d 'mine.iso') -Value 'the ISO of the user' }
        function Get-Refusal {
            param([string]$Source = (Join-Path $script:far 'mine.iso'), [string]$Output = (Join-Path $script:far 'new.iso'))
            try { Assert-Tiny11IsoOutsideWorkDir -Source $Source -OutputPath $Output -WorkDir (Join-Path $script:scratch 'scratchdir'), $script:work } catch { $_.Exception.Message }
        }
    }
    It 'is refused as the source, and the message names both and says what to do: <Where>' -ForEach @(@{ Where = 'mine.iso' }, @{ Where = 'deep/mine.iso' }, @{ Where = 'deep/../mine.iso' }) {
        $source = Join-Path $script:work $Where
        Get-Refusal -Source $source | Should -Be "The source ISO '$([System.IO.Path]::GetFullPath($source))' is inside '$($script:work)', a folder the build deletes. Move the ISO to another folder, or choose another scratch folder."
    }
    It 'is refused as the output, also when nothing is there yet' {
        $new = Join-Path $script:work 'new.iso'; $old = Join-Path $script:work 'mine.iso'
        Get-Refusal -Output $new | Should -Be "The output ISO '$new' is inside '$($script:work)', a folder the build deletes. Choose another output path, or another scratch folder."
        # With another output path, the next build would still delete this one.
        Get-Refusal -Output $old | Should -BeLike "The output ISO '$old' is inside '$($script:work)'*was left alone. Move it if you want to keep it*"
    }
    It 'is refused before the folder exists' {
        $new = Join-Path $script:scratch 'scratchdir/new.iso'
        Get-Refusal -Output $new | Should -BeLike '*is inside*scratchdir*'
    }
    It 'is refused when a link leads there: <What>' -ForEach @(@{ What = 'source'; File = 'mine.iso' }, @{ What = 'output'; File = 'mine.iso' }, @{ What = 'output'; File = 'new.iso' }) {
        $link = Join-Path $script:scratch 'link'
        New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $link -Target $script:work | Out-Null
        $ask = @{ $What = Join-Path $link $File }
        Get-Refusal @ask | Should -BeLike "The $What ISO '$(Join-Path $link $File)' is inside '$($script:work)'*"
    }
    It 'is not refused beside it, or in a folder whose name only begins the same, or as a drive letter' {
        New-Item -ItemType Directory -Path "$($script:work)-isos" | Out-Null
        Set-Content -LiteralPath "$($script:work)-isos/mine.iso" -Value 'the ISO of the user'
        Get-Refusal | Should -BeNullOrEmpty
        Get-Refusal -Source (Join-Path "$($script:work)-isos" 'mine.iso') -Output (Join-Path $script:scratch 'tiny11.iso') | Should -BeNullOrEmpty
        Get-Refusal -Source 'E:' | Should -BeNullOrEmpty
    }
    It 'only warns, and says what can happen, when Windows does not say where the folders are' {
        Mock -ModuleName Tiny11.Iso Get-FileIdentity { throw 'Access is denied' }
        Get-Refusal 3>&1 | ForEach-Object { "$_" } | Select-Object -First 1 | Should -BeLike "Windows does not say whether '*mine.iso' is inside '*tiny11' (Access is denied). The build deletes '*tiny11': if the ISO is in there, it is deleted too."
    }
    Context 'by <Kind>, which only Windows has' -ForEach @(@{ Kind = 'a drive made with subst' }, @{ Kind = 'a network path' }, @{ Kind = 'a mapped network drive' }) {
        BeforeEach { $script:other = New-OtherFolderName -Kind $Kind -Folder $script:scratch }
        AfterEach { if ($script:other) { & $script:other.Undo }; $script:other = $null }
        It 'has the same volume and number as by its own name' {
            $byName, $byOther = foreach ($p in $script:work, ([System.IO.Path]::Combine($script:other.Path, 'tiny11'))) { & (Get-Module Tiny11.Iso) { param($Path) Get-FileIdentity -Path $Path } $p }
            $byName.Serial, $byName.Index | Should -Not -Contain 0
            $byOther.Serial, $byOther.Index | Should -Be @($byName.Serial, $byName.Index)
        }
        It 'is refused: <Role> <File>' -ForEach @(@{ Role = 'source'; File = 'mine.iso' }, @{ Role = 'output'; File = 'mine.iso' }, @{ Role = 'output'; File = 'new.iso' }, @{ Role = 'output'; File = 'no/such/new.iso' }) {
            $iso = [System.IO.Path]::Combine($script:other.Path, "tiny11/$File")
            $ask = @{ $Role = $iso }
            Get-Refusal @ask | Should -BeLike "The $Role ISO '$([System.IO.Path]::GetFullPath($iso))' is inside '$($script:work)'*"
        }
        It 'is not refused beside it, and nothing is said' {
            Get-Refusal -Source ([System.IO.Path]::Combine($script:other.Path, 'isos/mine.iso')) -Output ([System.IO.Path]::Combine($script:other.Path, 'isos/new.iso')) 3>&1 | Should -BeNullOrEmpty
        }
    }
    It 'is refused when a mapped network drive starts below the work folder: <Role> <File>' -ForEach @(@{ Role = 'source'; File = 'mine.iso' }, @{ Role = 'output'; File = 'mine.iso' }, @{ Role = 'output'; File = 'new.iso' }) {
        $other = New-OtherFolderName -Kind 'a mapped network drive' -Folder (Join-Path $script:work 'deep')
        try {
            $ask = @{ $Role = [System.IO.Path]::Combine($other.Path, $File) }
            Get-Refusal @ask | Should -BeLike "The $Role ISO '*$File' is inside '$($script:work)'*"
        } finally { & $other.Undo }
    }
    It 'is not refused when a mapped network drive starts in a folder beside it, and nothing is said' {
        $other = New-OtherFolderName -Kind 'a mapped network drive' -Folder $script:far
        try { Get-Refusal -Source ([System.IO.Path]::Combine($other.Path, 'mine.iso')) -Output ([System.IO.Path]::Combine($other.Path, 'new.iso')) 3>&1 | Should -BeNullOrEmpty } finally { & $other.Undo }
    }
    It 'is refused when the drive is the work folder itself: <Kind>' -ForEach @(@{ Kind = 'a drive made with subst' }, @{ Kind = 'a mapped network drive' }) {
        $other = New-OtherFolderName -Kind $Kind -Folder $script:work
        try { Get-Refusal -Source ([System.IO.Path]::Combine($other.Path, 'mine.iso')) | Should -BeLike "The source ISO '*mine.iso' is inside '$($script:work)'*" } finally { & $other.Undo }
    }
}

# The walk from an ISO up through its folders, with what Windows says about each of them. The other name is <root>/z.
Describe 'An ISO under another name for the folder that the build deletes' {
    BeforeEach {
        $script:root = [System.IO.Path]::GetFullPath((New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))).FullName)
        New-Item -ItemType Directory -Path (Join-Path $script:root 'tiny11') | Out-Null
        # By default <root>/z is a share of this PC that leads to <root>: the same volume and numbers, and a path of its own.
        $local = @{ Serial = 7; Index = 42; IsLocal = $true; FinalPath = '\\?\C:\s\tiny11' }
        $share = @{ Serial = 7; Index = 42; IsLocal = $false; FinalPath = '\\?\UNC\pc\s\tiny11' }
        $script:says = @{
            'tiny11'   = $local
            'z'        = @{ Serial = 7; Index = 5; IsLocal = $false; FinalPath = '\\?\UNC\pc\s' }
            'z/tiny11' = $share
        }
        Mock -ModuleName Tiny11.Iso Get-FileIdentity {
            # <root>/z as 'z', and \\pc\s as 'pc/s'.
            $about = $script:says[$(if ("$Path".StartsWith($script:root)) { "$Path".Substring($script:root.Length) } else { "$Path" }).Replace('\', '/').Trim('/')]
            if ($about -is [string]) { throw $about }
            if ($about) { [pscustomobject]$about }
        }
        function Get-Answer {
            param([string]$Iso)
            $said = @(try { Assert-Tiny11IsoOutsideWorkDir -Source 'E:' -OutputPath (Join-Path $script:root $Iso) -WorkDir (Join-Path $script:root 'tiny11') 3>&1 | ForEach-Object { "$_" } } catch { $_.Exception.Message })
            if ($said.Count -gt 1) { throw "More than one answer: $said" }
            if (-not $said) { 'fine' } elseif ($said[0] -like 'The output ISO * is inside *') { 'refused' } else { $said[0] }
        }
    }
    It 'is <Answer>: <What>' -ForEach @(
        @{ Answer = 'refused'; What = 'a share of this PC';                                Iso = 'z/tiny11/w.iso';       Says = @{} }
        @{ Answer = 'refused'; What = 'folders in between that are not there yet';          Iso = 'z/tiny11/a/b/w.iso';   Says = @{} }
        @{ Answer = 'refused'; What = 'a drive of this PC, folders in between not there';   Iso = 'z/tiny11/a/w.iso';     Says = @{ 'z/tiny11' = @{ Serial = 0; Index = 0; IsLocal = $true; FinalPath = '\\?\C:\s\TINY11' } } }
        @{ Answer = 'refused'; What = 'the share is the work folder itself';                Iso = 'z/w.iso';              Says = @{ 'z' = @{ Serial = 7; Index = 42; IsLocal = $false; FinalPath = '\\?\UNC\pc\t' } } }
        @{ Answer = 'refused'; What = 'a folder in between that cannot be asked about';     Iso = 'z/tiny11/a/w.iso';     Says = @{ 'z/tiny11/a' = 'Access is denied' } }
        @{ Answer = 'refused'; What = 'the work folder has no path that Windows names';     Iso = 'z/tiny11/w.iso';       Says = @{ 'tiny11' = @{ Serial = 7; Index = 42; IsLocal = $false; FinalPath = $null } } }
        @{ Answer = 'refused'; What = 'a drive that starts below the work folder';          Iso = 'z/a/w.iso';            Says = @{ 'z' = @{ Serial = 7; Index = 61; IsLocal = $false; FinalPath = '//pc/s/tiny11/deep/isos' }; 'pc/s/tiny11/deep' = 'Access is denied'; 'pc/s/tiny11' = @{ Serial = 7; Index = 42; IsLocal = $false; FinalPath = '//pc/s/tiny11' } } }
        @{ Answer = 'fine';    What = 'a drive that starts beside the work folder';         Iso = 'z/w.iso';              Says = @{ 'z' = @{ Serial = 7; Index = 62; IsLocal = $false; FinalPath = '//pc/s/isos' }; 'pc/s' = @{ Serial = 7; Index = 5; IsLocal = $false; FinalPath = '//pc/s' } } }
        @{ Answer = 'fine';    What = 'a server whose folders above cannot be asked about'; Iso = 'z/w.iso';              Says = @{ 'z' = @{ Serial = 9; Index = 62; IsLocal = $false; FinalPath = '//nas/a/isos' }; 'nas/a' = 'Access is denied' } }
        @{ Answer = 'fine';    What = 'a folder beside the work folder';                    Iso = 'z/isos/w.iso';         Says = @{ 'z/isos' = @{ Serial = 7; Index = 43; IsLocal = $false; FinalPath = '\\?\UNC\pc\s\isos' } } }
        @{ Answer = 'fine';    What = 'the scratch folder is the root of a drive';          Iso = 'z/w.iso';              Says = @{ 'tiny11' = @{ Serial = 7; Index = 42; IsLocal = $true; FinalPath = '\\?\D:\tiny11' }; 'z' = @{ Serial = 7; Index = 5; IsLocal = $true; FinalPath = '\\?\D:\' } } }
        @{ Answer = 'fine';    What = 'a server that gives a folder the same number';       Iso = 'z/tiny11/w.iso';       Says = @{ 'z' = @{ Serial = 9; Index = 5; IsLocal = $false; FinalPath = '\\?\UNC\nas\s' }; 'z/tiny11' = @{ Serial = 9; Index = 42; IsLocal = $false; FinalPath = '\\?\UNC\nas\s\tiny11' } } }
    ) {
        foreach ($k in $Says.Keys) { $script:says[$k] = $Says[$k] }
        Get-Answer -Iso $Iso | Should -Be $Answer
    }
    It 'is let through with a warning that it can be deleted: <What>' -ForEach @(
        @{ What = 'a folder cannot be asked about, and no other is the work folder'; Reason = 'Access is denied'; Says = @{ 'z/tiny11' = 'Access is denied' } }
        @{ What = 'the same where a drive of this PC starts, on the volume of the work folder'; Reason = 'Access is denied'; Says = @{ 'z/tiny11' = $null; 'z' = @{ Serial = 7; Index = 62; IsLocal = $false; FinalPath = '//pc/s/isos' }; 'pc/s' = 'Access is denied' } }
        @{ What = 'a server that tells no numbers'; Reason = 'the drive does not tell its folders apart'; Says = @{ 'z' = @{ Serial = 0; Index = 0; IsLocal = $false; FinalPath = '\\?\UNC\pc\s' }; 'z/tiny11' = @{ Serial = 0; Index = 0; IsLocal = $false; FinalPath = '\\?\UNC\pc\s\tiny11' } } }
    ) {
        foreach ($k in $Says.Keys) { $script:says[$k] = $Says[$k] }
        Get-Answer -Iso 'z/tiny11/w.iso' | Should -BeLike "Windows does not say whether '*w.iso' is inside '*tiny11' ($Reason)*if the ISO is in there, it is deleted too."
    }
}

# What Windows says about two files that are open under two names. Over a network the numbers can differ for one
# file, or be missing, and that must never count as "another file" by itself.
Describe 'Two names of a file, by what Windows says about them' {
    BeforeEach {
        $script:one = Join-Path $TestDrive 'one.iso'; $script:two = Join-Path $TestDrive 'two.iso'
        foreach ($f in $script:one, $script:two) { Set-Content -LiteralPath $f -Value 'x' }
        function Get-Answer {
            # $Source and $Output: what differs from two names of one file on this PC.
            param([hashtable]$Source = @{}, [hashtable]$Output = @{})
            $script:said = @{}
            foreach ($pair in @($script:one, $Source), @($script:two, $Output)) {
                $id = @{ Serial = 7; Index = 42; Size = 5000; Written = 99; FinalPath = "\\?\C:\$(Split-Path -Leaf $pair[0])"; IsLocal = $true }
                foreach ($k in $pair[1].Keys) { $id[$k] = $pair[1][$k] }
                $script:said[$pair[0]] = [pscustomobject]$id
            }
            Mock -ModuleName Tiny11.Iso Get-FileIdentity { $script:said[$Path] }
            try { Assert-Tiny11OutputIsNotSource -Source $script:one -OutputPath $script:two; 'another file' }
            catch { if ($_.Exception.Message -like 'The output ISO * is the source ISO *') { 'the source' } else { $_.Exception.Message } }
        }
        $script:remote = @{ IsLocal = $false; FinalPath = '\\?\UNC\nas\isos\w.iso' }
    }
    It 'says <Answer> for <What>' -ForEach @(
        @{ What = 'the same volume and number';                                 Answer = 'the source';   Source = @{}; Output = @{} }
        @{ What = 'the same volume and another number';                         Answer = 'another file'; Source = @{}; Output = @{ Index = 43 } }
        @{ What = 'the same number on another volume of this PC';               Answer = 'another file'; Source = @{}; Output = @{ Serial = 8 } }
        @{ What = 'a share that tells the same volume and number';              Answer = 'the source';   Source = @{}; Output = @{ IsLocal = $false } }
        @{ What = 'one share, with two numbers';                                Answer = 'another file'; Source = @{ IsLocal = $false }; Output = @{ IsLocal = $false; Index = 43 } }
        @{ What = 'a share that tells no numbers, and one path in the end';     Answer = 'the source';   Source = @{ IsLocal = $false; Serial = 0; Index = 0; FinalPath = '\\?\UNC\nas\i\w.iso' }; Output = @{ IsLocal = $false; Serial = 0; Index = 0; FinalPath = '\\?\UNC\NAS\i\W.iso' } }
        @{ What = 'a share with other numbers, and another size';               Answer = 'another file'; Source = @{}; Output = @{ IsLocal = $false; Serial = 8; Size = 5001 } }
        @{ What = 'a share with other numbers, and another date';               Answer = 'another file'; Source = @{}; Output = @{ IsLocal = $false; Serial = 8; Written = 98 } }
    ) { Get-Answer -Source $Source -Output $Output | Should -Be $Answer }
    It 'refuses, and says why, when <What>' -ForEach @(
        @{ What = 'a share has other numbers, and size and date are the same'; Output = @{ IsLocal = $false; Serial = 8 } }
        @{ What = 'there are no numbers, and size and date are the same';      Output = @{ Serial = 0; Index = 0 } }
    ) { Get-Answer -Output $Output | Should -BeLike "Whether the output ISO '$($script:two)' is the source ISO '$($script:one)' could not be found out*same size and date*Choose the name of a file that does not exist yet*" }
    It 'refuses, and passes on what Windows said, when a file cannot be asked about' {
        Mock -ModuleName Tiny11.Iso Get-FileIdentity { throw 'Access is denied' }
        { Assert-Tiny11OutputIsNotSource -Source $script:one -OutputPath $script:two } | Should -Throw -ExpectedMessage '*could not be found out: Access is denied. Choose *'
    }
}

Describe 'Room for the new ISO beside the earlier one' {
    BeforeEach {
        $script:dir = [System.IO.Path]::GetFullPath((New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))).FullName)
        $script:out = Join-Path $script:dir 'tiny11.iso'
        [System.IO.File]::WriteAllText($script:out, 'the earlier ISO')
        $script:tree = Join-Path $script:dir 'scratch/tiny11'
        $script:same = $false; $script:free = 0
        Mock -ModuleName Tiny11.Iso Get-SourceSize { 5.5GB }
        Mock -ModuleName Tiny11.Iso Get-FreeSpace { $script:free }
        Mock -ModuleName Tiny11.Iso Test-SameVolume { $script:same }
        function Get-Refusal { try { Assert-Tiny11OutputSpace -Source 'C:\w.iso' -OutputPath $script:out -TreeDir $script:tree 3>&1 | ForEach-Object { "warning: $_" } } catch { $_.Exception.Message } }
    }
    It 'asks for the size of the source, and for twice that when the scratch folder is on the same drive (<Same>)' -ForEach @(@{ Same = $false; Need = 5.5GB; Says = '5.5' }, @{ Same = $true; Need = 11GB; Says = '11.0' }) {
        $script:same = $Same
        $script:free = $Need
        Get-Refusal | Should -BeNullOrEmpty
        $script:free = $Need - 1
        $said = Get-Refusal
        $said | Should -BeLike "There is not enough room for the new ISO beside the earlier one, '$($script:out)'*needs about $Says GB*in '$($script:dir)'*Nothing was changed."
        ($said -like '*the scratch folder is on the same drive*') | Should -Be $Same
        [System.IO.File]::ReadAllText($script:out) | Should -Be 'the earlier ISO'
    }
    It 'never says that there is as much as it needs when there is a little less' {
        $script:free = 5.5GB - 1
        Get-Refusal | Should -BeLike '*needs about 5.5 GB*there are 5.4 GB*'
    }
    It 'asks nothing when there is no earlier ISO' {
        Remove-Item -LiteralPath $script:out
        Get-Refusal | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Tiny11.Iso Get-FreeSpace -Times 0 -Exactly
    }
    It 'counts what the build clears first: the files of an earlier build, and a part of an ISO' {
        New-Item -ItemType Directory -Path (Join-Path $script:tree 'sources') | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $script:tree 'sources/install.wim'), 'x' * 600)
        [System.IO.File]::WriteAllText("$($script:out).partial", 'x' * 400)
        $script:same = $true
        $script:free = 11GB - 1000
        Get-Refusal | Should -BeNullOrEmpty
        $script:free = 11GB - 1001
        Get-Refusal | Should -BeLike 'There is not enough room*'
        # On another drive, the files of the earlier build make no room here.
        $script:same = $false
        $script:free = 5.5GB - 1000
        Get-Refusal | Should -BeLike 'There is not enough room*'
    }
    It 'lets the build go on, with a warning, when the free space cannot be read' {
        Mock -ModuleName Tiny11.Iso Get-FreeSpace { throw 'The network path was not found.' }
        Get-Refusal | Should -BeLike "warning: Whether there is room*'$($script:out)'*could not be found out: The network path was not found. The earlier one stays until the new one is finished."
    }
}

Describe 'What the check of the room asks this PC' {
    It 'takes the size of an ISO file' {
        $iso = Join-Path $TestDrive 'size.iso'
        [System.IO.File]::WriteAllText($iso, 'x' * 1234)
        & (Get-Module Tiny11.Iso) { param($Source) Get-SourceSize -Source $Source } $iso | Should -Be 1234
    }
    It 'takes what is on a drive, and what is free in a folder' {
        $drive = [System.IO.DriveInfo]'C'
        $used, $free, $same = & (Get-Module Tiny11.Iso) { param($Folder) Get-SourceSize -Source 'C:'; Get-FreeSpace -Folder $Folder; Test-SameVolume -Folder $Folder -Other (Join-Path $Folder 'not/there') } $env:SystemRoot
        [math]::Abs($used - ($drive.TotalSize - $drive.TotalFreeSpace)) | Should -BeLessThan 1GB     # other programs write too
        [math]::Abs([double]$free - $drive.AvailableFreeSpace) | Should -BeLessThan 1GB
        $same | Should -BeTrue
    }
    It 'puts one file in the place of another in one step, or leaves both' {
        $from = Join-Path $TestDrive 'from.iso'; $to = Join-Path $TestDrive 'to [1].iso'
        [System.IO.File]::WriteAllText($from, 'new'); [System.IO.File]::WriteAllText($to, 'old')
        $open = [System.IO.File]::Open($to, 'Open', 'Read', 'None')
        try { { Move-Tiny11FileOver -Path $from -Destination $to } | Should -Throw } finally { $open.Dispose() }
        [System.IO.File]::ReadAllText($from), [System.IO.File]::ReadAllText($to) | Should -Be @('new', 'old')
        Move-Tiny11FileOver -Path $from -Destination $to
        $from | Should -Not -Exist
        [System.IO.File]::ReadAllText($to) | Should -Be 'new'
    }
}

Describe "Resolve-Tiny11ImageIndex" {
    BeforeAll {
        $script:editions = @(
            [pscustomobject]@{ ImageIndex=1; ImageName='Windows 11 Home' }
            [pscustomobject]@{ ImageIndex=2; ImageName='Windows 11 Home N' }
            [pscustomobject]@{ ImageIndex=6; ImageName='Windows 11 Pro' }
        )
    }
    It "resolves an exact edition name to its index" {
        Resolve-Tiny11ImageIndex -Editions $script:editions -Edition 'Windows 11 Pro' | Should -Be 6
    }
    It "is case-insensitive" {
        Resolve-Tiny11ImageIndex -Editions $script:editions -Edition 'windows 11 pro' | Should -Be 6
    }
    It "throws with helpful message on unknown edition (lists known)" {
        { Resolve-Tiny11ImageIndex -Editions $script:editions -Edition 'Windows 11 Enterprise' } | Should -Throw -ExpectedMessage '*Available editions*Windows 11 Pro*'
    }
}
