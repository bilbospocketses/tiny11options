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
        $script:linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $script:foreign = @()     # folders that somebody else made
        if (-not $IsWindows) {
            # Linux has no junctions and no Windows permissions; the rest is the real code.
            Mock -ModuleName Tiny11.Hives New-FolderLink { New-Item -ItemType SymbolicLink -Path $Path -Target $Target -ErrorAction Stop | Out-Null }
            Mock -ModuleName Tiny11.Hives New-AdminFolder { New-Item -ItemType Directory -Path $Path | Out-Null }
            Mock -ModuleName Tiny11.Hives Test-AdminFolder { $Path -notin $script:foreign }
        }
        function Get-Link { @(Get-ChildItem -LiteralPath $env:ProgramData -Force | Where-Object { $_.Name -like 't11-*' }).Name }
        function New-Leftover {
            param([string]$Name, [string]$Target)
            $dir = Join-Path $env:ProgramData $Name
            & (Get-Module Tiny11.Hives) { param($Path) New-AdminFolder -Path $Path } $dir
            New-Item -ItemType $script:linkType -Path (Join-Path $dir 'l') -Target $Target | Out-Null
        }
    }
    AfterEach { $env:ProgramData = $script:savedData }
    It 'gives the step a short path to the same folder, and removes only the link afterwards' {
        $given = Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $Short; $script:read = Get-Content -LiteralPath (Join-Path $Short 'keep.txt') }
        $given.Substring($env:ProgramData.Length) | Should -Match '^[\\/]t11-[0-9a-f]{8}[\\/]l[\\/]Windows$'
        $script:read | Should -Be 'image data'
        Get-Link | Should -BeNullOrEmpty
        Get-Content -LiteralPath (Join-Path $script:windows 'keep.txt') | Should -Be 'image data'
    }
    It 'removes the link when the step fails, and names the real folder in the error' {
        $failed = $null
        try { Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) throw "'$Short' is in use" } } catch { $failed = $_.Exception.Message }
        $failed | Should -Be "'$($script:windows)' is in use"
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
        "$w" | Should -Match 'No short link.*: refused\. .*260'
        Get-Link | Should -BeNullOrEmpty
    }
    It 'does not use a folder that others can change' {
        Mock -ModuleName Tiny11.Hives Test-AdminFolder { $false }
        Mock -ModuleName Tiny11.Hives New-FolderLink { throw 'must not be called' }
        Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $Short } -WarningVariable w -WarningAction SilentlyContinue | Should -Be $script:windows
        "$w" | Should -Match 'does not have the owner and rights'
        Get-Link | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Tiny11.Hives New-FolderLink -Times 0 -Exactly
    }
    It 'does not use a link that leads somewhere else, also when a folder of the same name is there' {
        $other = New-Item -ItemType Directory -Path (Join-Path $env:ProgramData 'other')
        New-Item -ItemType Directory -Path (Join-Path $other 'Windows') | Out-Null
        Mock -ModuleName Tiny11.Hives New-FolderLink { New-Item -ItemType $script:linkType -Path $Path -Target $other.FullName | Out-Null }
        Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $Short } -WarningVariable w -WarningAction SilentlyContinue | Should -Be $script:windows
        "$w" | Should -Match "the link leads to '.*other' and not to '.*image'"
        Get-Link | Should -BeNullOrEmpty
        Join-Path $other 'Windows' | Should -Exist
    }
    It 'gets the right folder where New-Item reads [ ] in a target as a wildcard' {
        # Windows PowerShell 5.1 can: "an [iso] image" also stands for "an i image", and that one is the user's.
        $neighbor = Join-Path $env:ProgramData 'elsewhere/an i image'
        New-Item -ItemType Directory -Path (Join-Path $neighbor 'Windows') | Out-Null
        Set-Content -LiteralPath (Join-Path $neighbor 'Windows/keep.txt') -Value 'data of the user'
        Mock -ModuleName Tiny11.Hives New-FolderLink {
            $found = @(Get-ChildItem -LiteralPath (Join-Path $env:ProgramData 'elsewhere') -Directory | Where-Object { $_.FullName -like $Target })
            [System.IO.Directory]::CreateSymbolicLink($Path, $found[0].FullName) | Out-Null
        }
        Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) Remove-Item -LiteralPath $Short -Recurse -Force }
        $script:windows | ForEach-Object { Test-Path -LiteralPath $_ } | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $neighbor 'Windows/keep.txt') | Should -Be 'data of the user'
        Get-Link | Should -BeNullOrEmpty
    }
    It 'takes a link to the root of a drive for what it is' {
        # Trimmed before GetFullPath, "C:\" becomes "C:", which is the current folder of the drive.
        & (Get-Module Tiny11.Hives) {
            $root = [System.IO.Path]::GetPathRoot((Get-Location).ProviderPath)
            Test-SameFolder $root $root
            Test-SameFolder $root (Get-Location).ProviderPath
            Test-SameFolder '' ''
        } | Should -Be @($true, $false, $false)
    }
    It 'gives the real path back for a message, during the step only' {
        $said = Use-Tiny11ShortPath -Path $script:windows -Script { param($Short) $script:short = $Short; Get-Tiny11RealPath -Text "takeown on '$Short' failed" }
        $said | Should -Be "takeown on '$($script:windows)' failed"
        Get-Tiny11RealPath -Text $script:short | Should -Be $script:short
    }
    It 'removes the links a killed build left into a work folder, or to the scratch folder around one, and nothing else' {
        $scratch = Join-Path $env:ProgramData 'scratch'
        New-Item -ItemType Directory -Force -Path (Join-Path $scratch 'mount/Windows') | Out-Null
        Set-Content -LiteralPath (Join-Path $scratch 'mount.tiny11') -Value 'ours'
        New-Leftover -Name 't11-00000001' -Target (Join-Path $scratch 'mount/Windows')
        New-Leftover -Name 't11-00000002' -Target $scratch
        New-Leftover -Name 't11-00000003' -Target $script:folder                          # leads to no work folder
        New-Item -ItemType Directory -Path (Join-Path $env:ProgramData 't11-00000004') | Out-Null    # made by somebody else
        $script:foreign = @(Join-Path $env:ProgramData 't11-00000004')
        New-Item -ItemType $script:linkType -Path (Join-Path $env:ProgramData 't11-00000004/l') -Target $scratch | Out-Null
        New-Leftover -Name 't11-mine' -Target $scratch                                    # not our kind of name
        Remove-Tiny11ShortLink
        Get-Link | Sort-Object | Should -Be @('t11-00000003', 't11-00000004', 't11-mine')
        Join-Path $scratch 'mount/Windows' | Should -Exist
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
        Mock -ModuleName Tiny11.Wim Get-WindowsImage { }     # DISM has nothing mounted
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

# A whole image has files with 254 characters below the mount folder. With a link of 29 in front that is more
# than 259 again, so the folders in it that are too deep go first, each through a link of its own.
Describe 'Remove-Tiny11WorkDir on a folder too deep for one link' {
    BeforeEach {
        Mock -ModuleName Tiny11.Wim Get-WindowsImage { }     # DISM has nothing mounted
        $script:dir = Join-Path $TestDrive "$([guid]::NewGuid())/mount"
        $script:deep = Join-Path $script:dir 'Program Files/WindowsApps/package'
        New-Item -ItemType Directory -Force -Path $script:deep, (Join-Path $script:dir 'Windows') | Out-Null
        foreach ($f in 'a.txt', 'Windows/b.txt', 'Program Files/WindowsApps/package/c.txt') { Set-Content -LiteralPath (Join-Path $script:dir $f) -Value 'x' }
        Set-Content -LiteralPath "$($script:dir).tiny11" -Value 'ours'
        $script:seen = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Tiny11.Wim Use-Tiny11ShortPath { $script:seen.Add($Path.Substring($script:dir.Length).Replace('\', '/')); & $Script $Path }
        # Too long is what has the package in it, seen from the mount folder or from Program Files.
        Mock -ModuleName Tiny11.Wim Get-Tiny11LongestPath { if ((Test-Path -LiteralPath $script:deep) -and $Path -match 'mount$|Program Files$') { 283 } else { 100 } }
    }
    It 'takes the deep folders first, each by itself, and leaves nothing' {
        Remove-Tiny11WorkDir -Path $script:dir
        $script:dir, "$($script:dir).tiny11" | Should -Not -Exist
        $script:seen[0] | Should -Be ''
        $script:seen | Should -Contain '/Program Files/WindowsApps'
        $script:seen | Should -Not -Contain '/Program Files/WindowsApps/package'     # short enough by then
        $script:seen[-1] | Should -Be ''
    }
    It 'stops with an error when a deep file stays, and keeps the marker' {
        Mock -ModuleName Tiny11.Wim Remove-Item { }
        Mock -ModuleName Tiny11.Wim Invoke-Takeown { }
        Mock -ModuleName Tiny11.Wim Invoke-Icacls { }
        { Remove-Tiny11WorkDir -Path $script:dir } | Should -Throw -ExpectedMessage "*mount' could not be deleted*"
        "$($script:dir).tiny11" | Should -Exist
    }
}

Describe 'Get-Tiny11LongestPath' {
    It 'finds the longest file, and counts 12 more for a folder, as Windows does' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'sub') | Out-Null
        Get-Tiny11LongestPath -Path $dir | Should -Be ("$dir/sub".Length + 12)
        Set-Content -LiteralPath (Join-Path $dir 'sub/a-file-with-a-long-name.txt') -Value 'x'
        Get-Tiny11LongestPath -Path $dir | Should -Be "$dir/sub/a-file-with-a-long-name.txt".Length
    }
}

# The real programs. This Describe needs Windows: on Linux it fails at its first line.
Describe 'Deep folders under Windows PowerShell 5.1, with the real links, robocopy, takeown and icacls' {
    BeforeAll {
        $script:powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $script:powershell | Should -Exist
        $script:src = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src')).Path
        $script:out = Join-Path $TestDrive 'host'
        New-Item -ItemType Directory -Path $script:out | Out-Null
        Set-Content -LiteralPath (Join-Path $script:out 'keep.txt') -Value 'host data'
        $script:roots = @()
        function New-MountPath {
            param([string]$In)
            # As long as the mount path of a user name of 20 characters in the default scratch folder: 87.
            $root = (New-Item -ItemType Directory -Path (Join-Path $In "t11 [$(Get-Random)]")).FullName
            $script:roots += $root
            $mount = (Join-Path $root 'mount').PadRight(87, 'm')
            New-Item -ItemType Directory -Path $mount | Out-Null
            $mount
        }
        function Get-RightsText {
            param([string]$Path, [switch]$Link)
            # The rights of one item as icacls prints them, one text for each entry. -Link: of a link itself.
            $say = @($Path) + $(if ($Link) { '/L' })
            $said = @(& (Join-Path $env:SystemRoot 'System32\icacls.exe') @say 2>&1 | ForEach-Object { "$_" })
            $code = $LASTEXITCODE
            # The first entry stands on the line of the path, the others below it.
            $entries = @($said | ForEach-Object { if ($_.StartsWith($Path, [System.StringComparison]::OrdinalIgnoreCase)) { $_.Substring($Path.Length) } else { $_ } } |
                Where-Object { $_ -match ':(\([A-Z,]+\))+\s*$' } | ForEach-Object { $_.Trim() })
            if ($code -ne 0 -or -not $entries) { throw "icacls did not show the rights of '$Path' (exit $code): $said" }
            $entries
        }
        function Get-LockReport {
            param([string]$File)
            # For the message when the control deletes a locked file: what could have let it.
            $try = { param($Script) try { "$(& $Script)" } catch { "unknown, $($_.Exception.Message)" } }
            $drive = (Split-Path -Qualifier $File) + '\'
            @(
                "File still there: $([System.IO.File]::Exists($File))."
                "Its rights: $(& $try { (Get-RightsText -Path $File) -join ', ' })."
                "Rights of its folder: $(& $try { (Get-RightsText -Path (Split-Path -Parent $File)) -join ', ' })."
                "$drive is $(& $try { [System.IO.DriveInfo]::new($drive).DriveFormat }), $(& $try { [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.DirectoryInfo]::new($drive), 'Owner, Access').GetSecurityDescriptorSddlForm('Owner, Access') })."
                # A child process gets the privileges as they are in this process now. One that was on for a moment only does not show.
                "Privileges: $(& $try { @(& (Join-Path $env:SystemRoot 'System32\whoami.exe') '/priv' '/fo' 'csv' '/nh') -match 'SeRestore|SeBackup|SeTakeOwnership' -join ' ' })."
            ) -join ' '
        }
        function New-LockedTree {
            param([string]$At, [int]$FileLength, [string]$LinkTo)
            # Puts a folder at $At with a read-only file whose whole path has $FileLength characters, in
            # folders of up to 40 less. As in a real image, another account owns it all, and
            # Administrators may only read. It is made and locked at a short path, where icacls works,
            # and moved to its place as a whole.
            $stage = (Split-Path -Qualifier $At) + '\t'
            $stage | Should -Not -Exist
            $folder = $stage
            while ($folder.Length -lt $stage.Length + $FileLength - $At.Length - 41) { $folder += '\' + ('d' * [Math]::Min(60, $stage.Length + $FileLength - $At.Length - 41 - $folder.Length)) }
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $file = Join-Path $folder ('g' * ($stage.Length + $FileLength - $At.Length - $folder.Length - 1))
            $file.Length | Should -BeLessThan 260
            Set-Content -LiteralPath $file -Value 'x'
            Set-ItemProperty -LiteralPath $file -Name IsReadOnly -Value $true
            if ($LinkTo) { New-Item -ItemType Junction -Path (Join-Path $stage 'link') -Target $LinkTo | Out-Null }

            $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
            $system, $admins = foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') { [System.Security.Principal.SecurityIdentifier]::new($sid).Translate([System.Security.Principal.NTAccount]).Value }
            $items = @(Get-ChildItem -LiteralPath $stage -Recurse -Force | Sort-Object { $_.FullName.Length } -Descending) + (Get-Item -LiteralPath $stage -Force)
            # The top folder, the folders in it, the file and the link. One that is not listed would not be locked.
            $items.Count | Should -Be ($file.Substring($stage.Length).Split('\').Count + [int][bool]$LinkTo) -Because "all of '$stage' must be locked, and these were found: $($items.FullName -join ', ')"

            # What a new item gets from its folder is not always marked as inherited: that depends on the drive
            # (actions/runner-images#15256). /inheritance:r leaves entries without the mark, and /grant:r replaces
            # only those of the two accounts it names, so "Authenticated Users: modify" could stay and let the
            # control delete the file. /reset takes such entries away, from the top down. The line in the log
            # tells that this drive was such a case.
            $extra = @(Get-RightsText -Path $file | Where-Object { $_ -notmatch '\(I\)' -and $_ -notlike "$($system):*" -and $_ -notlike "$($admins):*" })
            if ($extra) { Write-Host "New-LockedTree: /inheritance:r alone would have left these rights on a file on $(Split-Path -Qualifier $At): $($extra -join ', ')" }
            for ($i = $items.Count - 1; $i -ge 0; $i--) {
                $said = @(& $icacls $items[$i].FullName '/reset' '/L' 2>&1)
                $LASTEXITCODE | Should -Be 0 -Because "$said"
            }

            $said = @(& $icacls $stage '/setowner' '*S-1-5-18' '/T' '/L' '/C' 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because "$said"
            $ownerSaid = "$said"
            # Each item by itself, the deepest first: icacls does not pass the rights of a folder on to what is in it.
            $lockSaid = @{}
            foreach ($item in $items) {
                $said = @(& $icacls $item.FullName '/inheritance:r' '/grant:r' '*S-1-5-18:F' '*S-1-5-32-544:RX' '/L' 2>&1)
                $LASTEXITCODE | Should -Be 0 -Because "$said"
                $lockSaid[$item.FullName] = "$said"
            }
            # An exit code of 0 is no proof, so every item is read back: these two entries and no other.
            foreach ($item in $items) {
                $isLink = [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
                $rights = (Get-RightsText -Path $item.FullName -Link:$isLink | Sort-Object) -join ', '
                $rights | Should -Be ((@("$($system):(F)", "$($admins):(RX)") | Sort-Object) -join ', ') -Because "'$($item.FullName)' was locked and has '$rights', and icacls said: $($lockSaid[$item.FullName])"
                # Not for the link: this could read the owner of the folder it leads to.
                if (-not $isLink) {
                    [System.IO.FileSystemAclExtensions]::GetAccessControl($item, 'Owner').GetOwner([System.Security.Principal.SecurityIdentifier]).Value |
                        Should -Be 'S-1-5-18' -Because "SYSTEM was made the owner of '$($item.FullName)', and icacls said: $ownerSaid"
                }
            }

            # The control: without taking it over, it does not go, and the reason is the missing right.
            $refused = $null
            try { Remove-Item -LiteralPath $file -Force -ErrorAction Stop } catch { $refused = $_ }
            if (-not $refused) { throw "The control: '$file' was locked, and an ordinary delete of it raised no error. $(Get-LockReport -File $file)" }
            "$($refused.CategoryInfo.Category)" | Should -Be 'PermissionDenied' -Because "the delete failed with: $refused"
            $file | Should -Exist

            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $At) | Out-Null
            [System.IO.Directory]::Move($stage, $At)
            $moved = $At + $file.Substring($stage.Length)
            $moved.Length | Should -Be $FileLength
            [System.IO.File]::Exists("\\?\$moved") | Should -BeTrue
            $moved
        }
        function Invoke-Ps51 {
            param([string]$Body)
            $file = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
            Set-Content -LiteralPath $file -Value ("`$ErrorActionPreference = 'Stop'`r`nforeach (`$m in 'Tiny11.Worker', 'Tiny11.Core') { Import-Module (Join-Path '$($script:src)' `"`$m.psm1`") -Force -Global -DisableNameChecking }`r`n" + $Body)
            @(& $script:powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { "$_" })
        }
        function Invoke-Ps51Below7 {
            param([string]$Body)
            # As when Windows PowerShell is started from a program that runs in a PowerShell 7 window: it
            # gets the module folder of PowerShell 7, first. (PowerShell 7 itself takes it out, so not `&`.)
            $file = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
            Set-Content -LiteralPath $file -Value ("`$ErrorActionPreference = 'Stop'`r`nforeach (`$m in 'Tiny11.Worker', 'Tiny11.Core') { Import-Module (Join-Path '$($script:src)' `"`$m.psm1`") -Force -Global -DisableNameChecking }`r`n" + $Body)
            $start = [System.Diagnostics.ProcessStartInfo]::new($script:powershell, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`"")
            $start.UseShellExecute = $false; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
            $start.Environment['PSModulePath'] = "$(Join-Path $PSHOME 'Modules');$env:PSModulePath"
            $process = [System.Diagnostics.Process]::Start($start)
            $errors = $process.StandardError.ReadToEndAsync()
            $text = $process.StandardOutput.ReadToEnd()
            $process.WaitForExit()
            @("$text`n$($errors.Result)" -split '\r?\n' | Where-Object { $_ })
        }
        function Get-LeftLink { @(Get-ChildItem -LiteralPath $env:ProgramData -Force | Where-Object { $_.Name -match '^t11-' }).Name }
    }
    AfterEach { Get-LeftLink | Should -BeNullOrEmpty }
    AfterAll {
        foreach ($root in $script:roots) {
            try {
                if (-not [System.IO.Directory]::Exists("\\?\$root")) { continue }
                Get-ChildItem -LiteralPath "\\?\$root" -Recurse -File -Force | ForEach-Object { $_.IsReadOnly = $false }
                [System.IO.Directory]::Delete("\\?\$root", $true)
            }
            catch { Write-Host "Left behind: '$root': $($_.Exception.Message)" }
        }
    }
    It 'runs with the limit of 260 characters in force, or the tests below prove nothing' {
        (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem').LongPathsEnabled | Should -Be 0
    }
    It 'makes its links where only administrators can change them' {
        $mount = New-MountPath -In $env:TEMP
        $sddl = @(Invoke-Ps51 "Use-Tiny11ShortPath -Path '$mount' -Script { param(`$Short) (Get-Acl -LiteralPath (Split-Path -Parent (Split-Path -Parent `$Short))).Sddl }")
        $sddl.Count | Should -Be 1
        $sddl[0] | Should -Match '^O:BA.*D:P'     # P: nothing is inherited
        @([regex]::Matches($sddl[0], ';;;([^)]+)\)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique) | Should -Be @('BA', 'SY')
    }
    Context 'started with the module folder of PowerShell 7 in front' {
        It 'is the case that breaks Get-Acl, or the tests below prove nothing' {
            Invoke-Ps51Below7 "try { `$null = Get-Acl -LiteralPath 'C:\'; 'works' } catch { 'fails' }" | Should -Be 'fails'
        }
        It 'makes the link, checks its rights and hashes a file' {
            $mount = New-MountPath -In $env:TEMP
            $abc = Join-Path $TestDrive 'abc.bin'
            [System.IO.File]::WriteAllText($abc, 'abc')
            $said = @(Invoke-Ps51Below7 "Use-Tiny11ShortPath -Path '$mount' -Script { param(`$Short) `$Short }; & (Get-Module Tiny11.Worker | Select-Object -First 1) { param(`$Path) Get-Sha256 -Path `$Path } '$abc'")
            $said.Count | Should -Be 2 -Because "$said"
            $said[0] | Should -Match '\\t11-[0-9a-f]{8}\\l\\mount'
            $said[1] | Should -Be 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'
        }
        It 'finds every command that our scripts call' {
            $own = @{}; $calls = @{}
            $root = Split-Path -Parent $script:src
            foreach ($f in @(Get-ChildItem -Path "$($script:src)\*.psm1") + @(Get-ChildItem -Path "$root\tiny11*.ps1" -Exclude 'tiny11Coremaker.ps1')) {
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
                foreach ($d in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $own[$d.Name] = 1 }
                foreach ($c in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) { if ($c.GetCommandName()) { $calls[$c.GetCommandName()] = 1 } }
            }
            # Tiny11.Hives.psm1 calls Get-CimInstance only when it runs under PowerShell 7 itself.
            $names = @($calls.Keys | Where-Object { -not $own[$_] -and $_ -ne 'Get-CimInstance' } | Sort-Object)
            $names | Should -Contain 'Mount-WindowsImage'
            # A parameter that does not exist: the command is looked up and loaded, and then nothing runs.
            $list = "'" + ($names -join "','") + "'"
            $said = Invoke-Ps51Below7 "foreach (`$n in $list) { try { `$null = & `$n -NoSuchParameter11 } catch [System.Management.Automation.CommandNotFoundException] { `$n } catch { } }; 'end'"
            $said | Should -Be 'end'
        }
    }
    It 'refuses a folder that somebody prepared: <What>' -ForEach @(
        @{ What = 'the rights that %ProgramData% passes on'; Sddl = $null; Owner = $null; Ours = $false }
        @{ What = 'users may write'; Sddl = 'O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;0x100116;;;BU)'; Owner = $null; Ours = $false }
        @{ What = 'another owner, who can change the rights'; Sddl = 'O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)'; Owner = '*S-1-5-32-545'; Ours = $false }
        @{ What = 'the control, with our rights'; Sddl = 'O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)'; Owner = $null; Ours = $true }
    ) {
        $dir = Join-Path $env:ProgramData "t11-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            if ($Sddl) {
                $acl = [System.Security.AccessControl.DirectorySecurity]::new()
                $acl.SetSecurityDescriptorSddlForm($Sddl)
                Set-Acl -LiteralPath $dir -AclObject $acl
            }
            if ($Owner) { $null = & (Join-Path $env:SystemRoot 'System32\icacls.exe') $dir '/setowner' $Owner; $LASTEXITCODE | Should -Be 0 }
            $said = Invoke-Ps51 "& (Get-Module Tiny11.Hives | Select-Object -First 1) { param(`$Path) Test-AdminFolder -Path `$Path } '$dir'"
            $said | Should -Be "$Ours"
            # A link in it, into a work folder: it goes only when the folder is ours.
            $mount = Join-Path $TestDrive "$([guid]::NewGuid())\mount"
            New-Item -ItemType Directory -Force -Path $mount | Out-Null
            Set-Content -LiteralPath "$mount.tiny11" -Value 'ours'
            New-Item -ItemType Junction -Path (Join-Path $dir 'l') -Target $mount | Out-Null
            Join-Path $dir 'l' | Should -Exist
            Invoke-Ps51 'Remove-Tiny11ShortLink' | Should -BeNullOrEmpty
            Test-Path -LiteralPath $dir | Should -Be (-not $Ours)
            Test-Path -LiteralPath $mount | Should -BeTrue
        } finally {
            if (Test-Path -LiteralPath $dir) {
                foreach ($link in Get-ChildItem -LiteralPath $dir -Force) { $link.Delete() }
                [System.IO.Directory]::Delete($dir)
            }
        }
    }
    It 'removes a folder of the image with a file at 303 characters, and leaves the target of a link in it' {
        $mount = New-MountPath -In $env:TEMP
        $null = New-LockedTree -At "$mount\Program Files (x86)\Microsoft\Edge" -FileLength 303 -LinkTo $script:out
        $owner = (Get-Acl -LiteralPath $script:out).Owner
        $said = Invoke-Ps51 "Invoke-FilesystemAction -Action @{ type='filesystem'; op='takeown-and-remove'; path='Program Files (x86)\Microsoft\Edge'; recurse=`$true } -ScratchDir '$mount'; 'end'"
        $said | Should -Be 'end'
        [System.IO.Directory]::Exists("$mount\Program Files (x86)\Microsoft\Edge") | Should -BeFalse
        Get-Content -LiteralPath (Join-Path $script:out 'keep.txt') | Should -Be 'host data'
        (Get-Acl -LiteralPath $script:out).Owner | Should -Be $owner
    }
    It 'goes on at a path that is not there, below <Folder>' -ForEach @(@{ Folder = 'image' }, @{ Folder = 'image [1]' }) {
        # With [ ] above it, Get-Item gives nothing and no error there: what it said is in the message of a red row.
        $mount = [System.IO.Directory]::CreateDirectory((Join-Path $TestDrive "$([guid]::NewGuid())\$Folder")).FullName
        $null = [System.IO.Directory]::CreateDirectory("$mount\Windows")
        $said = Invoke-Ps51 "try { `$i = Get-Item -LiteralPath '$mount\gone' -Force -ErrorAction Stop; `"Get-Item: nothing=`$(`$null -eq `$i)`" } catch { `"Get-Item: `$(`$_.CategoryInfo.Category)`" }
            foreach (`$p in 'gone', 'gone\file.txt', 'Windows\gone', 'Windows') { Assert-Tiny11InsideImage -ImageRoot '$mount' -Path (Join-Path '$mount' `$p) -IncludeTarget }; 'end'"
        Write-Host "  below '$Folder': $($said[0])"
        $said[-1] | Should -Be 'end' -Because ($said -join ' / ')
    }
    It 'never takes a folder beyond 260 characters for an empty one, below <Folder>' -ForEach @(@{ Folder = 'image' }, @{ Folder = 'image [1]' }) {
        # The walk that looks for links believes a listing without an error. One that gives nothing for a folder
        # that it cannot read would hide a link.
        $top = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $deep = Join-Path $top $Folder
        while ($deep.Length -lt 270) { $deep += '\' + ('d' * 50) }
        $null = [System.IO.Directory]::CreateDirectory("\\?\$deep")
        [System.IO.File]::WriteAllText("\\?\$deep\kept.txt", 'x')
        try {
            $said = Invoke-Ps51 "try { `"Get-ChildItem: `$(@(Get-ChildItem -LiteralPath '$deep' -Force -ErrorAction Stop).Count)`" } catch { `"Get-ChildItem: `$(`$_.CategoryInfo.Category)`" }
                try { `"names: `$(@(& (Get-Module Tiny11.Actions.Filesystem | Select-Object -First 1) { param(`$Path) Get-FolderItem -Path `$Path } '$deep').Name -join ',')`" } catch { `"error: `$_`" }"
            Write-Host "  below '$Folder', $($deep.Length) characters: $($said -join ' / ')"
            $said[1] | Should -Match '^(names: kept\.txt|error: .+)$' -Because ($said -join ' / ')
        } finally { [System.IO.Directory]::Delete("\\?\$top", $true) }
    }
    It 'wipes a WinSxS with a file at 303 characters, and keeps the files of the folders it keeps' {
        $mount = New-MountPath -In $env:TEMP
        $gone = New-LockedTree -At "$mount\Windows\WinSxS\amd64_junk_1" -FileLength 303
        $kept = New-LockedTree -At "$mount\Windows\WinSxS\amd64_microsoft-windows-servicingstack_31bf3856ad364e35_1" -FileLength 303
        $said = Invoke-Ps51 "Invoke-Tiny11CoreWinSxsWipe -ScratchDir '$mount' -Architecture 'amd64'; 'end'"
        $said | Should -Be 'end'
        [System.IO.File]::Exists("\\?\$gone") | Should -BeFalse
        [System.IO.File]::Exists("\\?\$kept") | Should -BeTrue
        @(Get-ChildItem -LiteralPath "$mount\Windows").Name | Should -Be 'WinSxS'
    }
    It 'deletes a work folder that holds a whole image, with a file 254 characters below it, on drive <Name>' -ForEach @(@{ Name = 'TEMP' }, @{ Name = 'RUNNER_TEMP' }) {
        # RUNNER_TEMP is on D: on GitHub, while ProgramData is on C:. Elsewhere it is not set, and TEMP is used twice.
        $in = if ($Name -eq 'RUNNER_TEMP' -and $env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
        $mount = New-MountPath -In $in
        $null = New-LockedTree -At "$mount\Program Files" -FileLength ($mount.Length + 254)
        $null = New-LockedTree -At "$mount\Windows" -FileLength ($mount.Length + 224)
        Set-Content -LiteralPath "$mount.tiny11" -Value 'ours'
        $said = Invoke-Ps51 "Remove-Tiny11WorkDir -Path '$mount'; 'end'"
        $said | Should -Be 'end'
        [System.IO.Directory]::Exists($mount) | Should -BeFalse
        Test-Path -LiteralPath "$mount.tiny11" | Should -BeFalse
    }
}
