Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Wim'

Describe 'Get-Tiny11WimArchitecture' {
    It 'reads <Reported> as <Expected>' -ForEach @(
        @{ Reported = 9; Expected = 'amd64' }, @{ Reported = 'x64'; Expected = 'amd64' }
        @{ Reported = 12; Expected = 'arm64' }, @{ Reported = 'ARM64'; Expected = 'arm64' }
    ) {
        $script:reported = $Reported
        Mock -CommandName Get-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { [pscustomobject]@{ Architecture = $script:reported } }
        Get-Tiny11WimArchitecture -ImagePath 'X:\install.wim' -Index 6 | Should -BeExactly $Expected
        Should -Invoke -CommandName Get-WindowsImage -ModuleName 'Tiny11.Wim' -Times 1 -Exactly -ParameterFilter { $Index -eq 6 -and $ImagePath -eq 'X:\install.wim' }
    }
    It 'stops on anything else: <Reported>' -ForEach @(@{ Reported = 0 }, @{ Reported = 'x86' }, @{ Reported = $null }) {
        # Setup skips every answer-file component of another architecture, so a guess would ship
        # an ISO that installs without its settings.
        $script:reported = $Reported
        Mock -CommandName Get-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { [pscustomobject]@{ Architecture = $script:reported } }
        { Get-Tiny11WimArchitecture -ImagePath 'X:\install.wim' -Index 1 } | Should -Throw -ExpectedMessage "*architecture '$Reported'*x64 and arm64*"
    }
}

Describe 'Assert-Tiny11WimIntegrity' {
    It 'passes -ImagePath and -Index to Get-WindowsImage and does not throw on success' {
        Mock -CommandName Get-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { [pscustomobject]@{ ImageIndex = 2 } }
        { Assert-Tiny11WimIntegrity -ImagePath 'X:\install.wim' -Index 2 } | Should -Not -Throw
        Should -Invoke -CommandName Get-WindowsImage -ModuleName 'Tiny11.Wim' -Times 1 `
            -ParameterFilter { $Index -eq 2 -and $ImagePath -eq 'X:\install.wim' }
    }

    It 'throws an actionable error when Get-WindowsImage fails' {
        Mock -CommandName Get-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { throw 'cannot read WIM resource table' }
        { Assert-Tiny11WimIntegrity -ImagePath 'X:\install.wim' -Index 1 } |
            Should -Throw -ExpectedMessage '*failed its post-save integrity check*'
    }
}

Describe 'Invoke-Tiny11WimDismountSave' {
    It 'succeeds on the first attempt and calls Dismount-WindowsImage once' {
        Mock -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { }
        { Invoke-Tiny11WimDismountSave -MountPath 'C:\scratch' -DelaySeconds 0 } | Should -Not -Throw
        Should -Invoke -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -Times 1 `
            -ParameterFilter { $Save -eq $true -and $Path -eq 'C:\scratch' }
    }

    It 'retries after a transient failure and then succeeds' {
        $script:n = 0
        Mock -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith {
            $script:n++
            if ($script:n -lt 2) { throw 'the process cannot access the file because it is being used by another process' }
        }
        { Invoke-Tiny11WimDismountSave -MountPath 'C:\scratch' -Attempts 3 -DelaySeconds 0 } | Should -Not -Throw
        Should -Invoke -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -Times 2
    }

    It 'gives up after N attempts and throws with the path and attempt count' {
        Mock -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { throw 'sharing violation' }
        { Invoke-Tiny11WimDismountSave -MountPath 'C:\scratch' -Attempts 3 -DelaySeconds 0 } |
            Should -Throw -ExpectedMessage "*failed for 'C:\scratch' after 3 attempt(s)*"
        Should -Invoke -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -Times 3
    }

    It 'does not sleep when DelaySeconds is 0' {
        Mock -CommandName Dismount-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { throw 'x' }
        Mock -CommandName Start-Sleep -ModuleName 'Tiny11.Wim' -MockWith { }
        { Invoke-Tiny11WimDismountSave -MountPath 'C:\s' -Attempts 2 -DelaySeconds 0 } | Should -Throw
        Should -Invoke -CommandName Start-Sleep -ModuleName 'Tiny11.Wim' -Times 0
    }
}

Describe 'Convert-Tiny11InstallEsd' {
    BeforeEach {
        $script:sources = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:sources | Out-Null
        # The export is mocked; like the real one, it leaves the new install.wim behind.
        Mock -CommandName Export-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { Set-Content -LiteralPath $DestinationImagePath -Value 'wim' }
    }

    It 'leaves an install.wim alone and keeps the source index' {
        Set-Content -LiteralPath (Join-Path $script:sources 'install.wim') -Value 'wim'
        Convert-Tiny11InstallEsd -SourcesDir $script:sources -ImageIndex 6 | Should -Be 6
        Should -Invoke -CommandName Export-WindowsImage -ModuleName 'Tiny11.Wim' -Times 0 -Exactly
    }

    It 'exports the selected edition out of an install.esd and returns index 1' {
        # The exported WIM holds one image. Returning the ESD index made the build mount an
        # index that does not exist, for every edition but the first.
        Set-Content -LiteralPath (Join-Path $script:sources 'install.esd') -Value 'esd'
        Convert-Tiny11InstallEsd -SourcesDir $script:sources -ImageIndex 6 | Should -Be 1
        Should -Invoke -CommandName Export-WindowsImage -ModuleName 'Tiny11.Wim' -Times 1 -Exactly -ParameterFilter { $SourceIndex -eq 6 }
        Join-Path $script:sources 'install.wim' | Should -Exist
        Join-Path $script:sources 'install.esd' | Should -Not -Exist
    }

    It 'keeps the install.esd and throws when the export fails' {
        Mock -CommandName Export-WindowsImage -ModuleName 'Tiny11.Wim' -MockWith { throw 'export failed' }
        Set-Content -LiteralPath (Join-Path $script:sources 'install.esd') -Value 'esd'
        { Convert-Tiny11InstallEsd -SourcesDir $script:sources -ImageIndex 6 } | Should -Throw -ExpectedMessage '*export failed*'
        Join-Path $script:sources 'install.esd' | Should -Exist
    }

    It 'throws when the source holds neither file' {
        { Convert-Tiny11InstallEsd -SourcesDir $script:sources -ImageIndex 1 } | Should -Throw -ExpectedMessage '*No install.wim or install.esd*'
    }
}
