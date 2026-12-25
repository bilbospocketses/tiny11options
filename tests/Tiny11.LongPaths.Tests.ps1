Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Worker'
Import-Tiny11Module -Name 'Tiny11.Core'

# In build 26300, files in WinSxS have paths of up to 216 characters, and the default scratch folder adds
# up to 87. Windows PowerShell 5.1, takeown and icacls stop at 260.
Describe 'Use-Tiny11ShortPath' {
    BeforeAll {
        $script:folder = Join-Path $TestDrive 'a folder/image'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:folder 'Windows') | Out-Null
        $script:realTest = Get-Command Test-Path -CommandType Cmdlet
    }
    BeforeEach {
        # subst.exe for the test: which letter stands for which folder.
        $script:subst = @{}; $script:calls = [System.Collections.Generic.List[string]]::new(); $script:refuse = 0
        Mock -ModuleName Tiny11.Hives Invoke-Tiny11HostTool {
            $script:calls.Add("$Name $($Arguments -join ' ')".Trim())
            if (-not $Arguments) { return [pscustomobject]@{ ExitCode = 0; Output = @($script:subst.Keys | ForEach-Object { "$_\: => $($script:subst[$_])" }) } }
            if ($Arguments[1] -eq '/D') { $script:subst.Remove($Arguments[0]) }
            elseif ($script:refuse-- -gt 0) { return [pscustomobject]@{ ExitCode = 1; Output = @('refused') } }
            else { $script:subst[$Arguments[0]] = $Arguments[1] }
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }
        Mock -ModuleName Tiny11.Hives Test-Path { if ($LiteralPath -match '^[A-Z]:\\$') { $script:subst.ContainsKey($LiteralPath.TrimEnd('\')) } else { & $script:realTest @PesterBoundParameters } }
    }
    It 'gives the step a path of a drive letter and the name, and frees the letter afterwards' {
        $given = Use-Tiny11ShortPath -Path (Join-Path $script:folder 'Windows') -Script { param($Short) $Short; $script:during = $script:subst.Clone() }
        $given | Should -Match '^[G-Z]:\\Windows$'
        $script:during[$given.Substring(0, 2)] | Should -Be $script:folder
        $script:subst.Count | Should -Be 0
    }
    It 'frees the letter when the step fails, and names the real folder in the error' {
        { Use-Tiny11ShortPath -Path (Join-Path $script:folder 'Windows') -Script { param($Short) throw "The link '$Short\x' cannot be removed" } } |
            Should -Throw -ExpectedMessage "The link '$($script:folder)\Windows\x' cannot be removed"
        $script:subst.Count | Should -Be 0
    }
    It 'tries another letter when one is refused' {
        $script:refuse = 1
        Use-Tiny11ShortPath -Path (Join-Path $script:folder 'Windows') -Script { param($Short) $Short } | Should -Match '^[G-Z]:\\Windows$'
        @($script:calls | Where-Object { $_ -notlike '*/D' }).Count | Should -Be 2
    }
    It 'works on the real path when no letter can be had, and says so' {
        $script:refuse = 99
        $path = Join-Path $script:folder 'Windows'
        Use-Tiny11ShortPath -Path $path -Script { param($Short) $Short } -WarningVariable w -WarningAction SilentlyContinue | Should -Be $path
        "$w" | Should -Match 'no free drive letter.*260'
    }
    It 'gives the real path back for a message, during the step only' {
        $path = Join-Path $script:folder 'Windows'
        $said = Use-Tiny11ShortPath -Path $path -Script { param($Short) Get-Tiny11RealPath -Text "takeown on '$Short\WinSxS' failed" }
        $said | Should -Be "takeown on '$($script:folder)\Windows\WinSxS' failed"
        Get-Tiny11RealPath -Text 'Z:\Windows' | Should -Be 'Z:\Windows'
    }
    It 'removes the letters a killed build left for folders inside a work folder, and no others' {
        $script:subst = @{ 'Z:' = 'C:\s\mount\Windows'; 'Y:' = 'C:\s\mount'; 'X:' = 'C:\s\mount2'; 'W:' = 'C:\s' }
        Remove-Tiny11ShortPath -Under 'C:\s\mount'
        @($script:subst.Keys | Sort-Object) | Should -Be @('W:', 'X:')
    }
}

Describe 'Every step that walks or deletes a deep folder of the image uses the short path' {
    BeforeEach {
        $script:base = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $script:seen = [System.Collections.Generic.List[string]]::new()
        # The same folder under another name, as a drive letter is.
        $script:alias = Join-Path $script:base 'Z'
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
        $script:seen | Should -Be @("short $(Join-Path $script:base 'mount/Windows')", 'links', 'takeown.exe', 'icacls.exe', 'robocopy.exe', 'end')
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
Describe 'Deep folders under Windows PowerShell 5.1, with the real subst, takeown and icacls' {
    BeforeAll {
        $script:powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $script:powershell | Should -Exist
        $script:src = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src')).Path
        # The mount path of a user name of 20 characters, in the default scratch folder: 87.
        $script:mount = Join-Path (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "t11-$(Get-Random)")).FullName 'mount'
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
            Get-ChildItem -LiteralPath "\\?\$root" -Recurse -File -Force | ForEach-Object { $_.IsReadOnly = $false }
            [System.IO.Directory]::Delete("\\?\$root", $true)
        }
        # For the log: with long paths switched on, a plain path would have passed as well.
        Write-Host "LongPathsEnabled on this PC: $((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem').LongPathsEnabled)"
    }
    It 'removes a folder of the image with a file at 303 characters, and leaves the target of a link in it' {
        (New-DeepFolder -Below 'Program Files (x86)\Microsoft\Edge').Length | Should -Be 303
        New-Item -ItemType Junction -Path (Join-Path $script:mount 'Program Files (x86)\Microsoft\Edge\link') -Target $script:out | Out-Null
        $said = Invoke-Ps51 "Invoke-FilesystemAction -Action @{ type='filesystem'; op='takeown-and-remove'; path='Program Files (x86)\Microsoft\Edge'; recurse=`$true } -ScratchDir '$($script:mount)'; 'end'"
        $said | Should -Be 'end'
        [System.IO.Directory]::Exists("\\?\$($script:mount)\Program Files (x86)\Microsoft\Edge") | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $script:out 'keep.txt') | Should -Be 'host data'
    }
    It 'wipes a WinSxS with a file at 303 characters, and keeps the deep files of the folders it keeps' {
        $gone = New-DeepFolder -Below 'Windows\WinSxS\amd64_junk_1'
        $kept = New-DeepFolder -Below 'Windows\WinSxS\amd64_microsoft-windows-servicingstack_31bf3856ad364e35_1'
        $said = Invoke-Ps51 "Invoke-Tiny11CoreWinSxsWipe -ScratchDir '$($script:mount)' -Architecture 'amd64'; 'end'"
        $said | Should -Be 'end'
        [System.IO.File]::Exists("\\?\$gone") | Should -BeFalse
        [System.IO.File]::Exists("\\?\$kept") | Should -BeTrue
    }
    It 'deletes a work folder with a file at 303 characters, and leaves no drive letter behind' {
        $null = New-DeepFolder -Below 'left'
        Set-Content -LiteralPath "$($script:mount).tiny11" -Value 'ours'
        $before = @(& (Join-Path $env:SystemRoot 'System32\subst.exe'))
        $said = Invoke-Ps51 "Remove-Tiny11WorkDir -Path '$($script:mount)'; 'end'"
        $said | Should -Be 'end'
        [System.IO.Directory]::Exists("\\?\$($script:mount)") | Should -BeFalse
        @(& (Join-Path $env:SystemRoot 'System32\subst.exe')) | Should -Be $before
    }
}
