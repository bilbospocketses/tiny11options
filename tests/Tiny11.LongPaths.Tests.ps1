Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Worker'
Import-Tiny11Module -Name 'Tiny11.Core'

# In build 26300, files in WinSxS have paths of up to 216 characters, and the default scratch folder adds
# up to 87. Windows PowerShell 5.1, takeown and icacls stop at 260.
Describe 'Use-Tiny11ShortPath' {
    BeforeEach {
        $script:savedData = $env:ProgramData
        $env:ProgramData = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:folder = Join-Path $env:ProgramData 'elsewhere/an [iso] image'
        $script:windows = Join-Path $script:folder 'Windows'
        New-Item -ItemType Directory -Force -Path $script:windows | Out-Null
        Set-Content -LiteralPath (Join-Path $script:windows 'keep.txt') -Value 'image data'
        # Linux has no junctions; a symbolic link is the same thing for these tests.
        if (-not $IsWindows) { Mock -ModuleName Tiny11.Hives New-FolderLink { New-Item -ItemType SymbolicLink -Path $Path -Target $Target -ErrorAction Stop | Out-Null } }
        function Get-Link { @(Get-ChildItem -LiteralPath $env:ProgramData -Force | Where-Object { $_.Name -like 't11-*' }).Name }
    }
    AfterEach { $env:ProgramData = $script:savedData }
    It 'gives the step a short path to the same folder, and removes only the link afterwards' {
        $given = Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $Short; $script:read = Get-Content -LiteralPath (Join-Path $Short 'keep.txt') }
        $given | Should -Match '[\\/]t11-[0-9a-f]{4}[\\/]Windows$'
        (Split-Path -Parent (Split-Path -Parent $given)) | Should -Be $env:ProgramData
        $script:read | Should -Be 'image data'
        Get-Link | Should -BeNullOrEmpty
        Get-Content -LiteralPath (Join-Path $script:windows 'keep.txt') | Should -Be 'image data'
    }
    It 'removes the link when the step fails, and names the real folder in the error' {
        { Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) throw "'$Short' is in use" } } | Should -Throw -ExpectedMessage "'$($script:windows -replace '\[', '`[' -replace '\]', '`]')' is in use"
        Get-Link | Should -BeNullOrEmpty
    }
    It 'lets the step delete the folder it was given, and nothing beside it' {
        New-Item -ItemType Directory -Path (Join-Path $script:folder 'beside') | Out-Null
        Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) Remove-Item -LiteralPath $Short -Recurse -Force }
        @(Get-ChildItem -LiteralPath $script:folder).Name | Should -Be 'beside'
        Get-Link | Should -BeNullOrEmpty
    }
    It 'works on the real path when no link can be made, and says so' {
        Mock -ModuleName Tiny11.Hives New-FolderLink { throw 'refused' }
        Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $Short } -WarningVariable w -WarningAction SilentlyContinue | Should -Be $script:windows
        "$w" | Should -Match 'No short link.*260'
    }
    It 'does not use a link that leads somewhere else' {
        $other = New-Item -ItemType Directory -Path (Join-Path $env:ProgramData 'other')
        Mock -ModuleName Tiny11.Hives New-FolderLink { New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $Path -Target $other.FullName | Out-Null }
        Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $Short } -WarningAction SilentlyContinue | Should -Be $script:windows
        Get-Link | Should -BeNullOrEmpty
        $other.FullName | Should -Exist
    }
    It 'gives the real path back for a message, during the step only' {
        $said = Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $script:short = $Short; Get-Tiny11RealPath -Text "takeown on '$Short' failed" }
        $said | Should -Be "takeown on '$($script:windows)' failed"
        Get-Tiny11RealPath -Text $script:short | Should -Be $script:short
    }
    It 'removes the links a killed build left, and no folder' {
        New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path (Join-Path $env:ProgramData 't11-0a1b') -Target $env:ProgramData | Out-Null
        $mine = New-Item -ItemType Directory -Path (Join-Path $env:ProgramData 't11-ffff')
        Set-Content -LiteralPath (Join-Path $mine 'a.txt') -Value 'x'
        Remove-Tiny11ShortLink
        Get-Link | Should -Be 't11-ffff'
        Join-Path $mine 'a.txt' | Should -Exist
        Test-Path -LiteralPath $script:windows | Should -BeTrue
    }
}


Describe 'Every step that walks or deletes a deep folder of the image uses the short path' {
    BeforeEach {
        $script:base = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:seen = [System.Collections.Generic.List[string]]::new()
        foreach ($m in 'Tiny11.Actions.Filesystem', 'Tiny11.Core', 'Tiny11.Wim') {
            Mock -ModuleName $m Use-Tiny11ShortPath { $script:seen.Add("short $Path"); & $Script $Path; $script:seen.Add('end') }
            Mock -ModuleName $m Remove-Tiny11FolderLink { $script:seen.Add('links') }
        }
        Mock -ModuleName Tiny11.Core Start-CoreProcess {
            $script:seen.Add($FileName)
            if ($FileName -eq 'robocopy.exe') { Invoke-RobocopyStandIn -Arguments $Arguments } else { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        }
        Mock -ModuleName Tiny11.Actions.Filesystem Invoke-Takeown { $script:seen.Add('takeown') }
        Mock -ModuleName Tiny11.Actions.Filesystem Invoke-Icacls { $script:seen.Add('icacls') }
        $script:item = Join-Path $script:base 'mount/Windows/WinSxS'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:item 'amd64_microsoft-windows-servicingstack_31bf3856ad364e35_1') | Out-Null
    }
    It 'Invoke-FilesystemAction' {
        Invoke-FilesystemAction -Action @{ type='filesystem'; op='takeown-and-remove'; path='Windows/WinSxS'; recurse=$true } -ScratchDir (Join-Path $script:base 'mount')
        $script:seen | Should -Be @("short $($script:item)", 'links', 'takeown', 'icacls', 'end')
        $script:item | Should -Not -Exist
    }
    It 'Remove-CoreImageItem' {
        & (Get-Module Tiny11.Core) { param($Path) Remove-CoreImageItem -Path $Path -Name 'x' -Recurse $true -TakeOwnership $true } $script:item
        $script:seen | Should -Be @("short $($script:item)", 'links', 'takeown.exe', 'icacls.exe', 'end')
        $script:item | Should -Not -Exist
    }
    It 'Invoke-Tiny11CoreWinSxsWipe, with the new folder too' {
        Invoke-Tiny11CoreWinSxsWipe -ScratchDir (Join-Path $script:base 'mount') -Architecture 'amd64'
        $script:seen | Should -Be @("short $($script:item)", 'links', 'takeown.exe', 'icacls.exe', 'robocopy.exe', 'end')
        @(Get-ChildItem -LiteralPath (Join-Path $script:base 'mount/Windows')).Name | Should -Be 'WinSxS'
    }
    It 'Remove-Tiny11WorkDir' {
        $dir = Join-Path $script:base 'mount'
        Set-Content -LiteralPath "$dir.tiny11" -Value 'ours'
        Remove-Tiny11WorkDir -Path $dir
        $script:seen | Should -Be @("short $dir", 'links', 'end')
        $dir, "$dir.tiny11" | Should -Not -Exist
    }
}

# The real programs. This Describe needs Windows: on Linux it fails at its first line.
Describe 'Deep folders under Windows PowerShell 5.1, with the real links, robocopy, takeown and icacls' {
    BeforeAll {
        $script:powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $script:powershell | Should -Exist
        $script:src = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src')).Path
        # The mount path of a user name of 20 characters, in the default scratch folder: 87.
        $script:mount = Join-Path (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "t11 [$(Get-Random)]")).FullName 'mount'
        $script:mount = $script:mount.PadRight(87, 'm')
        $script:out = Join-Path $TestDrive 'host'
        New-Item -ItemType Directory -Path $script:out | Out-Null
        Set-Content -LiteralPath (Join-Path $script:out 'keep.txt') -Value 'host data'
        function New-DeepFolder {
            param([string]$Below)
            # The deepest folder of WinSxS ends at 263 there, its longest file at 303.
            $deep = Join-Path $script:mount $Below
            while ($deep.Length -lt 262) { $deep += '\' + ('d' * [Math]::Min(60, 262 - $deep.Length)) }
            [System.IO.Directory]::CreateDirectory("\\?\$deep") | Out-Null
            $file = Join-Path $deep ('g' * (302 - $deep.Length))
            [System.IO.File]::WriteAllText("\\?\$file", 'x')
            [System.IO.File]::SetAttributes("\\?\$file", 'ReadOnly')
            $file
        }
        function Lock-Folder {
            param([string]$Path)
            # As in a real image: another account owns everything, and Administrators may only read.
            $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
            $said = @(& $icacls $Path '/setowner' '*S-1-5-18' '/T' '/L' '/C' 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because "$said"
            $said = @(& $icacls $Path '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)RX' 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because "$said"
            # The control: without taking it over, it does not go.
            { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } | Should -Throw
        }
        function Invoke-Ps51 {
            param([string]$Body)
            $file = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
            Set-Content -LiteralPath $file -Value ("`$ErrorActionPreference = 'Stop'`r`nforeach (`$m in 'Tiny11.Worker', 'Tiny11.Core') { Import-Module (Join-Path '$($script:src)' `"`$m.psm1`") -Force -Global -DisableNameChecking }`r`n" + $Body)
            @(& $script:powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { "$_" })
        }
    }
    AfterAll {
        if (-not $script:mount) { return }     # BeforeAll did not get that far
        $root = Split-Path -Parent $script:mount
        if ([System.IO.Directory]::Exists("\\?\$root")) {
            try {
                Get-ChildItem -LiteralPath "\\?\$root" -Recurse -File -Force | ForEach-Object { $_.IsReadOnly = $false }
                [System.IO.Directory]::Delete("\\?\$root", $true)
            } catch { Write-Host "A failed test left '$root': $($_.Exception.Message)" }
        }
        # For the log: with long paths switched on, a plain path would have passed as well.
        Write-Host "LongPathsEnabled on this PC: $((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem').LongPathsEnabled)"
    }
    It 'removes a folder of the image with a file at 303 characters, and leaves the target of a link in it' {
        (New-DeepFolder -Below 'Program Files (x86)\Microsoft\Edge').Length | Should -Be 303
        New-Item -ItemType Junction -Path (Join-Path $script:mount 'Program Files (x86)\Microsoft\Edge\link') -Target $script:out | Out-Null
        Lock-Folder (Join-Path $script:mount 'Program Files (x86)\Microsoft\Edge')
        $owner = (Get-Acl -LiteralPath $script:out).Owner
        $said = Invoke-Ps51 "Invoke-FilesystemAction -Action @{ type='filesystem'; op='takeown-and-remove'; path='Program Files (x86)\Microsoft\Edge'; recurse=`$true } -ScratchDir '$($script:mount)'; 'end'"
        $said | Should -Be 'end'
        [System.IO.Directory]::Exists("\\?\$($script:mount)\Program Files (x86)\Microsoft\Edge") | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $script:out 'keep.txt') | Should -Be 'host data'
        (Get-Acl -LiteralPath $script:out).Owner | Should -Be $owner
    }
    It 'wipes a WinSxS with a file at 303 characters, and keeps the deep files of the folders it keeps' {
        $gone = New-DeepFolder -Below 'Windows\WinSxS\amd64_junk_1'
        $kept = New-DeepFolder -Below 'Windows\WinSxS\amd64_microsoft-windows-servicingstack_31bf3856ad364e35_1'
        Lock-Folder (Join-Path $script:mount 'Windows\WinSxS')
        $said = Invoke-Ps51 "Invoke-Tiny11CoreWinSxsWipe -ScratchDir '$($script:mount)' -Architecture 'amd64'; 'end'"
        $said | Should -Be 'end'
        [System.IO.File]::Exists("\\?\$gone") | Should -BeFalse
        [System.IO.File]::Exists("\\?\$kept") | Should -BeTrue
    }
    It 'deletes a work folder with a file at 303 characters, and leaves no link behind' {
        $null = New-DeepFolder -Below 'left'
        Lock-Folder (Join-Path $script:mount 'left')
        Set-Content -LiteralPath "$($script:mount).tiny11" -Value 'ours'
        $links = { @(Get-ChildItem -LiteralPath $env:ProgramData -Force | Where-Object { $_.Name -match '^t11-' }).Name }
        $before = & $links
        $said = Invoke-Ps51 "Remove-Tiny11WorkDir -Path '$($script:mount)'; 'end'"
        $said | Should -Be 'end'
        [System.IO.Directory]::Exists("\\?\$($script:mount)") | Should -BeFalse
        & $links | Should -Be $before
    }
}
