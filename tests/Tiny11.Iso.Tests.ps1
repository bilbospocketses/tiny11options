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
        Mock -CommandName 'Test-Path' -MockWith { $true } -ModuleName 'Tiny11.Iso'
        $editions = Get-Tiny11Editions -DriveLetter 'F'
        $editions.Count | Should -Be 2
        $editions[1].ImageIndex | Should -Be 6; $editions[1].ImageName | Should -Be 'Windows 11 Pro'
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
