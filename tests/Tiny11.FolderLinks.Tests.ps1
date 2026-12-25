Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Worker'
Import-Tiny11Module -Name 'Tiny11.Core'

# A Windows image holds folder links with absolute targets: in build 26300, all 11 editions,
# Users\All Users points to C:\ProgramData and Users\Default User to C:\Users\Default. On the
# build PC those are its own folders, so nothing recursive may run before every link is gone.
Describe 'Folder links: nothing recursive runs before the walk is complete' {
    BeforeAll {
        $script:realList = Get-Command Get-ChildItem -CommandType Cmdlet      # inside a mock, the name is the mock
        $script:linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        function New-Tree {
            # root/locked/deep/link -> outside, and root/plain
            $script:base    = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            $script:root    = Join-Path $script:base 'work'
            $script:locked  = Join-Path $script:root 'locked'
            $script:outside = Join-Path $script:base 'host'
            foreach ($d in (Join-Path $script:locked 'deep'), (Join-Path $script:root 'plain'), $script:outside) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
            Set-Content -LiteralPath (Join-Path $script:outside 'keep.txt') -Value 'host data'
            $script:link = Join-Path $script:locked 'deep/link'
            New-Item -ItemType $script:linkType -Path $script:link -Target $script:outside | Out-Null
        }
        function Test-Recursive { param($Line) $Line -match ' /R\b| /T\b' }
    }
    BeforeEach {
        New-Tree
        $script:calls = [System.Collections.Generic.List[string]]::new()
        $script:unlistable = @()        # folders that cannot be listed until someone owns them
        $script:neverListable = @()
        # These tests compare paths; tests/Tiny11.LongPaths.Tests.ps1 is about the short ones.
        foreach ($m in 'Tiny11.Actions.Filesystem', 'Tiny11.Core', 'Tiny11.Wim') { Mock -ModuleName $m Use-Tiny11ShortPath { & $Script $Path } }
        Mock -ModuleName Tiny11.Actions.Filesystem Get-Tiny11TakeownYes { 'Y' }
        Mock -ModuleName Tiny11.Actions.Filesystem Invoke-Tiny11HostTool {
            $line = "$Name $($Arguments -join ' ')"
            $script:calls.Add($line)
            # The guard this file is about: a recursive call may never see a link.
            if ($line -match ' /R\b| /T\b' -and (Test-Path -LiteralPath $script:link)) { $script:calls.Add('RECURSED WITH A LINK IN THE TREE') }
            $target = ConvertTo-PlainPath $(if ($Name -eq 'takeown.exe') { $Arguments[1] } else { $Arguments[0] })
            $script:unlistable = @($script:unlistable | Where-Object { $_ -ne $target })
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }
        Mock -ModuleName Tiny11.Actions.Filesystem Get-ChildItem {
            $plain = ConvertTo-PlainPath $LiteralPath
            if ($plain -in $script:unlistable -or $plain -in $script:neverListable) { throw [System.UnauthorizedAccessException]::new("Access to the path '$LiteralPath' is denied.") }
            & $script:realList -LiteralPath $LiteralPath -Force
        }
    }
    AfterEach { Get-Content -LiteralPath (Join-Path $script:outside 'keep.txt') | Should -Be 'host data' }

    It 'has a stand-in for the listing that refuses a folder in the \\?\ form of its path too' {
        # On Windows the walk tries that form second. Read as another folder, it would be listed for real.
        $script:neverListable = @('C:\s\locked')
        { & (Get-Module Tiny11.Actions.Filesystem) { Get-ChildItem -LiteralPath '\\?\C:\s\locked' -Force -ErrorAction Stop } } | Should -Throw -ExpectedMessage '*is denied*'
    }

    Context 'Remove-Tiny11FolderLink' {
        It 'removes the link and leaves its target, and touches no permissions when it can list everything' {
            Remove-Tiny11FolderLink -Path $script:root
            Test-Path -LiteralPath $script:link | Should -BeFalse
            Join-Path $script:root 'plain' | Should -Exist
            $script:calls | Should -BeNullOrEmpty
        }
        It 'takes over exactly the one folder it cannot list, without recursion, and then finds the link in it' {
            $script:unlistable = @($script:locked)
            Remove-Tiny11FolderLink -Path $script:root
            Test-Path -LiteralPath $script:link | Should -BeFalse
            $script:calls | Should -Be @("takeown.exe /F $($script:locked) /A", "icacls.exe $($script:locked) /grant *S-1-5-32-544:(F) /C")
        }
        It 'stops with an error when a folder still cannot be listed' {
            $script:neverListable = @($script:locked)
            { Remove-Tiny11FolderLink -Path $script:root } | Should -Throw -ExpectedMessage "*'$($script:locked)' cannot be listed*denied*"
            $script:calls | Where-Object { Test-Recursive $_ } | Should -BeNullOrEmpty
        }
        It 'lists a folder whose path is too long for Windows PowerShell in the long form, before it takes anything over' {
            $long = 'C:\s\mount\' + ('d' * 250)
            Mock -ModuleName Tiny11.Actions.Filesystem Get-ChildItem {
                $script:calls.Add("list $LiteralPath")
                if ($LiteralPath -eq $long) { throw 'Could not find a part of the path' }
                [pscustomobject]@{ FullName = "$LiteralPath\x" }
            }
            $items = & (Get-Module Tiny11.Actions.Filesystem) { param($Path) Get-FolderItem -Path $Path } $long
            $items.FullName | Should -Be "\\?\$long\x"
            $script:calls | Should -Be @("list $long", "list \\?\$long")
        }
        It 'reports the first error when the long form does not help either' {
            Mock -ModuleName Tiny11.Actions.Filesystem Get-ChildItem { if ($LiteralPath -like '\\[?]\*') { throw 'second' }; throw 'first: access denied' }
            { & (Get-Module Tiny11.Actions.Filesystem) { Get-FolderItem -Path 'C:\s' } } | Should -Throw -ExpectedMessage 'first: access denied'
        }
        It 'removes a symbolic link to a file and leaves the file' {
            $fileLink = Join-Path $script:root 'plain/file-link'
            New-Item -ItemType SymbolicLink -Path $fileLink -Target (Join-Path $script:outside 'keep.txt') | Out-Null
            Remove-Tiny11FolderLink -Path $script:root
            @([System.IO.Directory]::GetFileSystemEntries((Join-Path $script:root 'plain'))) | Should -BeNullOrEmpty
        }
        It 'leaves ordinary files alone' {
            Set-Content -LiteralPath (Join-Path $script:root 'plain/a.txt') -Value 'x'
            Remove-Tiny11FolderLink -Path $script:root
            Join-Path $script:root 'plain/a.txt' | Should -Exist
        }
        It 'removes only the link when the folder itself is one' {
            $asLink = Join-Path $script:base 'as-link'
            New-Item -ItemType $script:linkType -Path $asLink -Target $script:outside | Out-Null
            Remove-Tiny11FolderLink -Path $asLink
            Test-Path -LiteralPath $asLink | Should -BeFalse
        }
        It 'takes over the parent of a link that does not go at first, and tries again' {
            $script:tries = 0
            Mock -ModuleName Tiny11.Actions.Filesystem Remove-LinkItem { if (++$script:tries -eq 1) { throw 'denied' }; $Item.Delete() }
            Remove-Tiny11FolderLink -Path $script:root
            Test-Path -LiteralPath $script:link | Should -BeFalse
            $script:calls[0] | Should -Be "takeown.exe /F $(Join-Path $script:locked 'deep') /A"
            $script:calls | Where-Object { Test-Recursive $_ } | Should -BeNullOrEmpty
        }
        It 'stops with an error, naming the link, when it stays' {
            Mock -ModuleName Tiny11.Actions.Filesystem Remove-LinkItem { throw 'denied' }
            { Remove-Tiny11FolderLink -Path $script:root } | Should -Throw -ExpectedMessage "*link*$(Split-Path -Leaf $script:link)' cannot be removed*denied*"
        }
    }

    Context 'every caller with a recursive step' {
        BeforeEach { $script:unlistable = @($script:locked) }
        It 'Remove-Tiny11WorkDir: also on its second pass' {
            Set-Content -LiteralPath "$($script:root).tiny11" -Value 'ours'
            Mock -ModuleName Tiny11.Wim Remove-Item { }     # files that refuse to go
            # What a listing with -ErrorAction SilentlyContinue made of such a folder: nothing.
            Mock -ModuleName Tiny11.Wim Get-ChildItem { if ((ConvertTo-PlainPath $LiteralPath) -notin $script:unlistable) { & $script:realList -LiteralPath $LiteralPath -Force -Directory } }
            { Remove-Tiny11WorkDir -Path $script:root } | Should -Throw -ExpectedMessage '*could not be deleted*'
            $script:calls | Where-Object { Test-Recursive $_ } | Should -Not -BeNullOrEmpty
            $script:calls | Should -Not -Contain 'RECURSED WITH A LINK IN THE TREE'
        }
        It 'Remove-Tiny11WorkDir: runs nothing recursive when the walk cannot be completed' {
            Set-Content -LiteralPath "$($script:root).tiny11" -Value 'ours'
            $script:neverListable = @($script:locked)
            Mock -ModuleName Tiny11.Wim Remove-Item { $script:calls.Add('delete') }
            { Remove-Tiny11WorkDir -Path $script:root } | Should -Throw -ExpectedMessage '*cannot be listed*'
            $script:calls | Where-Object { (Test-Recursive $_) -or $_ -eq 'delete' } | Should -BeNullOrEmpty
            "$($script:root).tiny11" | Should -Exist
        }
        It 'Invoke-FilesystemAction (takeown-and-remove)' {
            Invoke-FilesystemAction -Action @{ type='filesystem'; op='takeown-and-remove'; path='work'; recurse=$true } -ScratchDir $script:base
            $script:calls | Where-Object { Test-Recursive $_ } | Should -Not -BeNullOrEmpty
            $script:calls | Should -Not -Contain 'RECURSED WITH A LINK IN THE TREE'
            $script:root | Should -Not -Exist
        }
        It 'Invoke-FilesystemAction (<Op>): ends with an error that names the folder when the walk cannot be completed' -ForEach @(@{ Op = 'remove' }, @{ Op = 'takeown-and-remove' }) {
            $script:neverListable = @($script:locked)
            { Invoke-FilesystemAction -Action @{ type='filesystem'; op=$Op; path='work'; recurse=$true } -ScratchDir $script:base } | Should -Throw -ExpectedMessage "*'$($script:locked)' cannot be listed*"
            $script:calls | Where-Object { Test-Recursive $_ } | Should -BeNullOrEmpty
            Join-Path $script:root 'plain' | Should -Exist
        }
        It 'Invoke-ScheduledTaskAction' {
            Mock -ModuleName Tiny11.Actions.ScheduledTask Invoke-Tiny11RegExe { [pscustomobject]@{ ExitCode = 1; Output = @() } }
            $image = Join-Path $script:base 'image'
            New-Item -ItemType Directory -Force -Path (Join-Path $image 'Windows/System32/Tasks') | Out-Null
            Move-Item -LiteralPath $script:root -Destination (Join-Path $image 'Windows/System32/Tasks/work')
            Mock -ModuleName Tiny11.Actions.ScheduledTask Remove-Item { $script:linkAtDelete = Test-Path -LiteralPath (Join-Path $LiteralPath 'locked/deep/link') }
            Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='work'; recurse=$true } -ScratchDir $image
            $script:linkAtDelete | Should -BeFalse
        }
        It 'Invoke-ScheduledTaskAction: ends with an error that names the link when it stays, and deletes nothing' {
            Mock -ModuleName Tiny11.Actions.ScheduledTask Invoke-Tiny11RegExe { [pscustomobject]@{ ExitCode = 1; Output = @() } }
            Mock -ModuleName Tiny11.Actions.ScheduledTask Remove-Item { $script:calls.Add('delete') }
            Mock -ModuleName Tiny11.Actions.Filesystem Remove-LinkItem { throw 'denied' }
            $image = Join-Path $script:base 'image'
            New-Item -ItemType Directory -Force -Path (Join-Path $image 'Windows/System32/Tasks') | Out-Null
            Move-Item -LiteralPath $script:root -Destination (Join-Path $image 'Windows/System32/Tasks/work')
            { Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='work'; recurse=$true } -ScratchDir $image } | Should -Throw -ExpectedMessage "*link' cannot be removed*denied*"
            $script:calls | Should -Not -Contain 'delete'
        }
        It 'Remove-CoreImageItem (take ownership: <Own>): ends with an error that names the link when it stays, and deletes nothing' -ForEach @(@{ Own = $true }, @{ Own = $false }) {
            Mock -ModuleName Tiny11.Actions.Filesystem Remove-LinkItem { throw 'denied' }
            Mock -ModuleName Tiny11.Core Remove-Item { $script:calls.Add('delete') }
            Mock -ModuleName Tiny11.Core Start-CoreProcess { $script:calls.Add("$FileName $($Arguments -join ' ')"); [pscustomobject]@{ ExitCode = 0; Output = '' } }
            { & (Get-Module Tiny11.Core) { param($Path, $Own) Remove-CoreImageItem -Path $Path -Name 'work' -Recurse $true -TakeOwnership $Own } $script:root $Own } | Should -Throw -ExpectedMessage "*link' cannot be removed*denied*"
            $script:calls | Where-Object { (Test-Recursive $_) -or $_ -eq 'delete' } | Should -BeNullOrEmpty
        }
        It 'Invoke-Tiny11CoreWinSxsWipe' {
            $sxs = Join-Path $script:base 'image/Windows/WinSxS'
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $sxs) | Out-Null
            Move-Item -LiteralPath $script:root -Destination $sxs
            New-Item -ItemType Directory -Path (Join-Path $sxs 'amd64_microsoft-windows-servicingstack_31bf3856ad364e35_1') | Out-Null
            $script:link = Join-Path $sxs 'locked/deep/link'
            $script:unlistable = @(Join-Path $sxs 'locked')
            Mock -ModuleName Tiny11.Core Start-CoreProcess {
                if ($FileName -eq 'robocopy.exe') { return (Invoke-RobocopyStandIn -Arguments $Arguments) }
                $script:calls.Add("$FileName $($Arguments -join ' ')")
                if ($Arguments -match '^/[RT]$' -and (Test-Path -LiteralPath $script:link)) { $script:calls.Add('RECURSED WITH A LINK IN THE TREE') }
                [pscustomobject]@{ ExitCode = 0; Output = '' }
            }
            Invoke-Tiny11CoreWinSxsWipe -ScratchDir (Join-Path $script:base 'image') -Architecture 'amd64'
            $script:calls | Where-Object { Test-Recursive $_ } | Should -Not -BeNullOrEmpty
            $script:calls | Should -Not -Contain 'RECURSED WITH A LINK IN THE TREE'
        }
    }

    Context 'the switches, as a second line of defense' {
        It 'takeown gets /SKIPSL and icacls gets /L, on every recursive call and on no other' {
            [System.IO.Directory]::Delete($script:link)     # no tree here, only the arguments
            Invoke-Takeown -Path 'P' -Recurse $true
            Invoke-Icacls  -Path 'P' -Recurse $true
            Invoke-Takeown -Path 'P' -Recurse $false
            Invoke-Icacls  -Path 'P' -Recurse $false
            $script:calls | Should -Be @('takeown.exe /F P /A /R /SKIPSL /D Y', 'icacls.exe P /grant *S-1-5-32-544:(F) /T /L /C', 'takeown.exe /F P /A', 'icacls.exe P /grant *S-1-5-32-544:(F) /C')
        }
        It 'the Core wrappers do the same' {
            Mock -ModuleName Tiny11.Core Get-Tiny11TakeownYes { 'Y' }
            Mock -ModuleName Tiny11.Core Start-CoreProcess { $script:calls.Add("$FileName $($Arguments -join ' ')"); [pscustomobject]@{ ExitCode = 0; Output = '' } }
            & (Get-Module Tiny11.Core) { foreach ($r in $true, $false) { $null = Invoke-CoreTakeown -Path 'P' -Recurse:$r; $null = Invoke-CoreIcacls -Path 'P' -Recurse:$r } }
            $script:calls | Should -Be @('takeown.exe /F P /A /R /SKIPSL /D Y', 'icacls.exe P /grant *S-1-5-32-544:F /T /L /C', 'takeown.exe /F P /A', 'icacls.exe P /grant *S-1-5-32-544:F')
        }
    }
}

Describe 'No recursive ownership or permission call outside the guarded wrappers' {
    It 'finds takeown and icacls only in Tiny11.Actions.Filesystem.psm1 and in the Core wrappers' {
        # The scripts that run on the installed PC (PostBoot) are a separate matter.
        $repo = Split-Path -Parent $PSScriptRoot
        $files = @(Get-ChildItem -LiteralPath (Join-Path $repo 'src') -Filter '*.psm1' | Where-Object Name -NotIn 'Tiny11.PostBoot.psm1', 'Tiny11.Actions.Filesystem.psm1') +
                 @(Get-ChildItem -LiteralPath $repo -Filter 'tiny11*.ps1' | Where-Object Name -NE 'tiny11Coremaker.ps1')
        $hits = @($files | Select-String -Pattern "^[^#]*'(takeown|icacls)\.exe'" | ForEach-Object { "$($_.Filename): $($_.Line.Trim())" })
        $hits.Count | Should -Be 2
        $hits | ForEach-Object { $_ | Should -BeLike 'Tiny11.Core.psm1: $result = Start-CoreProcess*' }
    }
}
