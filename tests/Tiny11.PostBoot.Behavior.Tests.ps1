Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Runs the generated cleanup helpers against stand-ins for the Windows commands they call, so the
# tests check what a helper DOES, not what its source text looks like. The real registry, task and
# appx commands are covered by Tiny11.PostBoot.WindowsPowerShell.Tests.ps1 and the smoke scripts.

BeforeAll {
    $srcDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
    Import-Module (Join-Path $srcDir 'Tiny11.Actions.psm1')  -Force -DisableNameChecking
    Import-Module (Join-Path $srcDir 'Tiny11.PostBoot.psm1') -Force -DisableNameChecking
    $script:helpers = & (Get-Module Tiny11.PostBoot) { $script:helpersBlock }

    # Dot-source this inside an It: it defines the log stand-ins and then the real helpers.
    $script:loadHelpers = [scriptblock]::Create(@'
$script:log = @()
$script:cleanupFailures = 0
function Write-CleanupLog { param([string]$Message) $script:log += $Message }
function Write-CleanupFailure { param([string]$Message) $script:cleanupFailures++; $script:log += $Message }
'@ + "`n" + $script:helpers)

    # A registry in memory: $script:registry[<key path>][<value name>] = @{ Value; Kind }.
    # It answers like the provider: Get-ItemProperty and a plain GetValue() expand REG_EXPAND_SZ.
    $script:loadRegistry = {
        $script:registry = @{}
        $script:writes = @()
        function Test-Path { param($LiteralPath) $script:registry.ContainsKey($LiteralPath) }
        function New-Item { param($Path, [switch]$Force, $ErrorAction) $script:registry[$Path] = @{} }
        function Get-Item {
            param($LiteralPath, $ErrorAction)
            $values = $script:registry[$LiteralPath]
            $key = [pscustomobject]@{ Values = $values; Property = @($values.Keys) }
            $key | Add-Member ScriptMethod GetValueNames { @($this.Values.Keys) }
            $key | Add-Member ScriptMethod GetValueKind  { param($name) $this.Values[$name].Kind }
            $key | Add-Member ScriptMethod Close { }
            $key | Add-Member ScriptMethod GetValue {
                param($name, $default, $options)
                if (-not $this.Values.ContainsKey($name)) { return $default }
                $entry = $this.Values[$name]
                if ($entry.Kind -eq 'ExpandString' -and $options -ne 'DoNotExpandEnvironmentNames') { return 'C:\Windows\expanded' }
                , $entry.Value
            }
            $key
        }
        function Get-ItemProperty {
            param($LiteralPath, $Name, $ErrorAction)
            $entry = $script:registry[$LiteralPath][$Name]
            $value = if ($entry -and $entry.Kind -eq 'ExpandString') { 'C:\Windows\expanded' } elseif ($entry) { , $entry.Value } else { $null }
            [pscustomobject]@{ $Name = $value }
        }
        function Set-ItemProperty {
            param($LiteralPath, $Name, $Value, $Type, $ErrorAction)
            $script:writes += "$LiteralPath!$Name"
            $script:registry[$LiteralPath][$Name] = @{ Value = $Value; Kind = [string]$Type }
        }
        function Get-ChildItem { param($Path, $ErrorAction) $script:hiveNames | ForEach-Object { [pscustomobject]@{ PSChildName = $_ } } }
    }
}

Describe 'Set-RegistryValue' {
    BeforeEach {
        . $script:loadHelpers
        . $script:loadRegistry
        $script:registry['HKLM:\K'] = @{}
    }

    It 'writes a value once and then leaves it alone: <Kind>' -ForEach @(
        @{ Kind = 'DWord';        Value = 1 }
        @{ Kind = 'DWord';        Value = -1 }
        @{ Kind = 'QWord';        Value = [long]4294967296 }
        @{ Kind = 'String';       Value = 'hello' }
        @{ Kind = 'ExpandString'; Value = '%SystemRoot%\x' }
        @{ Kind = 'Binary';       Value = [byte[]](1, 2, 255) }
        @{ Kind = 'MultiString';  Value = [string[]]('a', 'b') }
    ) {
        Set-RegistryValue -KeyPath 'HKLM:\K' -Name 'V' -Type $Kind -Value $Value
        Set-RegistryValue -KeyPath 'HKLM:\K' -Name 'V' -Type $Kind -Value $Value
        $script:writes | Should -Be @('HKLM:\K!V')
        $script:log[-1] | Should -Match 'already$'
        $script:cleanupFailures | Should -Be 0
    }

    It 'corrects a value that has the right content but the wrong type' {
        $script:registry['HKLM:\K']['AllowTelemetry'] = @{ Value = '0'; Kind = 'String' }
        Set-RegistryValue -KeyPath 'HKLM:\K' -Name 'AllowTelemetry' -Type 'DWord' -Value 0
        $script:registry['HKLM:\K']['AllowTelemetry'].Kind | Should -Be 'DWord'
        $script:log[-1] | Should -Match 'CORRECTED'
    }

    It 'creates a missing key and value' {
        Set-RegistryValue -KeyPath 'HKLM:\New' -Name 'V' -Type 'DWord' -Value 4
        $script:registry['HKLM:\New']['V'].Value | Should -Be 4
    }

    It 'counts a refused write as a failure' {
        function Set-ItemProperty { throw 'Requested registry access is not allowed.' }
        Set-RegistryValue -KeyPath 'HKLM:\K' -Name 'V' -Type 'DWord' -Value 4
        $script:cleanupFailures | Should -Be 1
        $script:log[-1] | Should -Match 'FAILED: Requested registry access'
    }
}

Describe 'Per-user fan-out' {
    BeforeEach {
        . $script:loadHelpers
        . $script:loadRegistry
        $script:hiveNames = @(
            '.DEFAULT', 'S-1-5-18', 'S-1-5-19', 'S-1-5-20',
            'S-1-5-21-1-2-3-1001', 'S-1-5-21-1-2-3-1001_Classes',
            'S-1-12-1-1111111111-2222222222-3333333333-4444444444',
            'S-1-12-1-1111111111-2222222222-3333333333-4444444444_Classes'
        )
        $script:registry['HKU:\tiny11_default'] = @{}
        $script:wanted = @(
            'HKU:\S-1-5-21-1-2-3-1001\Software\X'
            'HKU:\S-1-12-1-1111111111-2222222222-3333333333-4444444444\Software\X'
            'HKU:\tiny11_default\Software\X'
        )
    }

    It 'Set-RegistryValueForAllUsers reaches local, domain and Entra ID users and the default hive, nothing else' {
        Set-RegistryValueForAllUsers -RelativeKeyPath 'Software\X' -Name 'V' -Type 'DWord' -Value 0
        $script:writes | Should -Be @($script:wanted | ForEach-Object { "$_!V" })
    }

    It 'Remove-RegistryKeyForAllUsers reaches the same hives' {
        foreach ($k in $script:wanted) { $script:registry[$k] = @{} }
        $script:removed = @()
        function Remove-Item { param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction) $script:removed += $LiteralPath }
        Remove-RegistryKeyForAllUsers -RelativeKeyPath 'Software\X'
        $script:removed | Should -Be $script:wanted
    }

    It 'Set-RegistryValuePatternToZeroForAllUsers reaches the same hives' {
        foreach ($k in $script:wanted) { $script:registry[$k] = @{ 'SubscribedContent-1Enabled' = @{ Value = 1; Kind = 'DWord' }; 'Other' = @{ Value = 1; Kind = 'DWord' } } }
        Set-RegistryValuePatternToZeroForAllUsers -RelativeKeyPath 'Software\X' -NamePattern 'SubscribedContent-*Enabled' -Type 'DWord'
        $script:writes | Should -Be @($script:wanted | ForEach-Object { "$_!SubscribedContent-1Enabled" })
    }
}

Describe 'Default-user hive' {
    BeforeEach {
        . $script:loadHelpers
        $script:regCalls = @()
        $script:hiveMounted = $false
        $script:unloadFailures = 0
        $script:sleeps = 0
        function Test-Path { param($LiteralPath) if ($LiteralPath -eq 'HKU:\tiny11_default') { $script:hiveMounted } else { $true } }
        function Start-Sleep { param($Seconds, $Milliseconds) $script:sleeps++ }
        function reg.exe {
            $script:regCalls += $args[0]
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'load') { $script:hiveMounted = $true }
            elseif ($script:unloadFailures -gt 0) { $script:unloadFailures--; $global:LASTEXITCODE = 5 }
            else { $script:hiveMounted = $false }
        }
    }

    It 'is loaded, then unloaded' {
        Mount-DefaultUserHive
        Dismount-DefaultUserHive
        $script:regCalls | Should -Be @('load', 'unload')
        $script:hiveMounted | Should -BeFalse
    }

    It 'left mounted by a run that died is used and then unloaded' {
        $script:hiveMounted = $true
        Mount-DefaultUserHive
        Dismount-DefaultUserHive
        $script:regCalls | Should -Be @('unload')
        $script:hiveMounted | Should -BeFalse
    }

    It 'is unloaded on a later attempt when the first ones fail' {
        Mount-DefaultUserHive
        $script:unloadFailures = 3
        Dismount-DefaultUserHive
        $script:hiveMounted | Should -BeFalse
        $script:cleanupFailures | Should -Be 0
    }

    It 'gives up after 10 attempts and counts a failure' {
        Mount-DefaultUserHive
        $script:unloadFailures = 1000
        Dismount-DefaultUserHive
        @($script:regCalls | Where-Object { $_ -eq 'unload' }).Count | Should -Be 10
        $script:cleanupFailures | Should -Be 1
    }

    It 'is not touched by a second dismount' {
        Mount-DefaultUserHive
        Dismount-DefaultUserHive
        Dismount-DefaultUserHive
        $script:regCalls | Should -Be @('load', 'unload')
    }
}

Describe 'Remove-AppxByPackagePrefix' {
    BeforeEach {
        . $script:loadHelpers
        $script:removed = @()
        function Import-Module { }
        function Get-AppxProvisionedPackage {
            [CmdletBinding()] param([switch]$Online)
            foreach ($n in 'Microsoft.WindowsTerminal', 'Microsoft.WindowsTerminalPreview') { [pscustomobject]@{ DisplayName = $n; PackageName = "${n}_1.0" } }
        }
        function Get-AppxPackage {
            [CmdletBinding()] param([switch]$AllUsers, $Name)
            foreach ($n in 'Microsoft.WindowsTerminal', 'Microsoft.WindowsTerminalPreview') { if ($n -like $Name) { [pscustomobject]@{ Name = $n; PackageFullName = "${n}_1.0" } } }
        }
        function Remove-AppxProvisionedPackage { [CmdletBinding()] param([switch]$Online, $PackageName) $script:removed += "prov $PackageName" }
        function Remove-AppxPackage { [CmdletBinding()] param([switch]$AllUsers, $Package) $script:removed += "user $Package" }
    }

    It 'removes the named app and leaves a different app whose name only starts the same' {
        Remove-AppxByPackagePrefix -Prefix 'Microsoft.WindowsTerminal'
        $script:removed | Should -Be @('prov Microsoft.WindowsTerminal_1.0', 'user Microsoft.WindowsTerminal_1.0')
    }

    It 'reports an absent app as absent, with no failure' {
        Remove-AppxByPackagePrefix -Prefix 'Microsoft.BingNews'
        $script:removed | Should -BeNullOrEmpty
        @($script:log -match 'absent \(no-op\)').Count | Should -Be 2
        $script:cleanupFailures | Should -Be 0
    }

    It 'reports a failed query as a failure, never as absent' {
        function Get-AppxProvisionedPackage { [CmdletBinding()] param([switch]$Online) Write-Error 'another servicing operation is pending (0x800f082f)' }
        function Get-AppxPackage { [CmdletBinding()] param([switch]$AllUsers, $Name) Write-Error 'Access is denied' }
        Remove-AppxByPackagePrefix -Prefix 'Microsoft.BingNews'
        $script:log -match 'absent' | Should -BeNullOrEmpty
        $script:cleanupFailures | Should -Be 2
        $script:log[0] | Should -Match 'query FAILED: .*0x800f082f'
        $script:log[1] | Should -Match 'query FAILED: .*Access is denied'
    }

    It 'still removes the installed app when the provisioned query fails' {
        function Get-AppxProvisionedPackage { [CmdletBinding()] param([switch]$Online) Write-Error 'pending' }
        Remove-AppxByPackagePrefix -Prefix 'Microsoft.WindowsTerminal'
        $script:removed | Should -Be @('user Microsoft.WindowsTerminal_1.0')
    }
}

Describe 'Scheduled-task helpers' {
    BeforeEach {
        . $script:loadHelpers
        $script:unregistered = @()
        function Unregister-ScheduledTask { [CmdletBinding(SupportsShouldProcess)] param($TaskPath, $TaskName) $script:unregistered += "$TaskPath$TaskName" }
    }

    It 'treats a not-found error as absent: <Name>' -ForEach @(
        @{ Name = 'one task'; Call = { Unregister-ScheduledTaskIfPresent -TaskPath '\X\' -TaskName 'Y' } }
        @{ Name = 'folder';   Call = { Unregister-ScheduledTaskFolder -TaskPathPrefix '\X\' } }
    ) {
        function Get-ScheduledTask { [CmdletBinding()] param($TaskPath, $TaskName) Write-Error -Category ObjectNotFound 'No MSFT_ScheduledTask objects found' }
        . $Call
        $script:cleanupFailures | Should -Be 0
        $script:log[-1] | Should -Match '\(no-op\)'
    }

    It 'treats any other query error as a failure: <Name>' -ForEach @(
        @{ Name = 'one task'; Call = { Unregister-ScheduledTaskIfPresent -TaskPath '\X\' -TaskName 'Y' } }
        @{ Name = 'folder';   Call = { Unregister-ScheduledTaskFolder -TaskPathPrefix '\X\' } }
    ) {
        function Get-ScheduledTask { [CmdletBinding()] param($TaskPath, $TaskName) Write-Error -Category ResourceUnavailable 'The Task Scheduler service is not available' }
        . $Call
        $script:cleanupFailures | Should -Be 1
        $script:log[-1] | Should -Match 'query FAILED: .*not available'
    }

    It 'treats a missing Get-ScheduledTask command as a failure, though it has the category of a missing task: <Name>' -ForEach @(
        @{ Name = 'one task'; Call = { Unregister-ScheduledTaskIfPresent -TaskPath '\X\' -TaskName 'Y' } }
        @{ Name = 'folder';   Call = { Unregister-ScheduledTaskFolder -TaskPathPrefix '\X\' } }
    ) {
        # The error is the real one, from a command that no system has.
        function Get-ScheduledTask { [CmdletBinding()] param($TaskPath, $TaskName) Get-ScheduledTaskThatDoesNotExist }
        . $Call
        $script:cleanupFailures | Should -Be 1
        $script:log[-1] | Should -Match 'query FAILED: .*Get-ScheduledTaskThatDoesNotExist'
    }

    It 'unregisters what it finds' {
        function Get-ScheduledTask { [CmdletBinding()] param($TaskPath, $TaskName) [pscustomobject]@{ TaskPath = '\X\'; TaskName = 'Y' } }
        Unregister-ScheduledTaskIfPresent -TaskPath '\X\' -TaskName 'Y'
        Unregister-ScheduledTaskFolder -TaskPathPrefix '\X\'
        $script:unregistered | Should -Be @('\X\Y', '\X\Y')
    }
}

Describe 'Remove-PathWithOwnership' {
    BeforeEach {
        . $script:loadHelpers
        $script:native = @()
        $script:nativeExit = 0
        function Test-Path { param($LiteralPath) $true }
        function Remove-Item { param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction) }
        function Get-TakeownYesLetter { 'J' }
        function takeown.exe { $script:native += "takeown $($args -join ' ')"; $global:LASTEXITCODE = $script:nativeExit }
        function icacls.exe  { $script:native += "icacls $($args -join ' ')";  $global:LASTEXITCODE = $script:nativeExit }
    }

    It 'goes through a folder without following links, with the yes-letter of this Windows language, and grants by SID' {
        Remove-PathWithOwnership -Path 'C:\W\Webview' -Recurse $true
        $script:native | Should -Be @(
            'takeown /f C:\W\Webview /a /r /skipsl /d J'
            'icacls C:\W\Webview /grant *S-1-5-32-544:(F) /T /L /C'
        )
    }

    It 'touches only the file itself when the item is a single file' {
        # With /T, icacls changes every file of that name in the folders below, here all of C:\W.
        Remove-PathWithOwnership -Path 'C:\W\x.exe' -Recurse $false
        $script:native | Should -Be @(
            'takeown /f C:\W\x.exe /a'
            'icacls C:\W\x.exe /grant *S-1-5-32-544:(F) /C'
        )
    }

    It 'logs the exit code of a takeown or icacls that failed' {
        $script:nativeExit = 5
        Remove-PathWithOwnership -Path 'C:\W\Webview' -Recurse $true
        @($script:log -match 'takeown rc=5').Count | Should -Be 1
        @($script:log -match 'icacls rc=5').Count | Should -Be 1
    }
}

Describe 'Remove-PathWithOwnership when Windows refuses to delete something' {
    # The folders, files and links are real, in a folder of this test. Only the refusal is a stand-in: Remove-Item
    # deletes what $script:delete deletes, and then gives $script:refusal the way the real one gives its errors.
    BeforeAll {
        $script:inUse = 'The process cannot access the file because it is being used by another process.'
        $script:sharingViolation = 0x80070020     # Windows' error 32
        $script:deleteFiles = {
            param($Folder)
            [System.IO.Directory]::GetFiles($Folder, '*', [System.IO.SearchOption]::AllDirectories) | ForEach-Object { [System.IO.File]::Delete($_) }
        }
        function New-FolderLink {
            param($Path, $Target)
            New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $Path -Target $Target | Out-Null
        }
        # Nobody can list the folder until it is readable again. Works for an administrator too, but not for root.
        function Set-FolderReadable {
            param($Path, [bool]$Readable)
            if (-not $IsWindows) {
                [System.IO.File]::SetUnixFileMode($Path, $(if ($Readable) { 'UserRead, UserWrite, UserExecute' } else { 'None' }))
                return
            }
            $change = if ($Readable) { '/remove:d', '*S-1-1-0' } else { '/deny', '*S-1-1-0:(RD)' }
            & "$env:SystemRoot\System32\icacls.exe" $Path @change | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "icacls ended with $LASTEXITCODE" }
        }
    }
    BeforeEach {
        . $script:loadHelpers
        $script:base   = Join-Path ([System.IO.Path]::GetTempPath()) "t11-held-$([guid]::NewGuid())"
        $script:folder = Join-Path $script:base 'Webview'
        $script:sub    = Join-Path $script:folder 'sub'
        New-Item -ItemType Directory -Path $script:sub -Force | Out-Null
        foreach ($file in (Join-Path $script:folder 'a.exe'), (Join-Path $script:sub 'b.dll')) { Set-Content -LiteralPath $file -Value 'x' }
        $script:emptiedLine = "  $script:folder emptied (with takeown); the empty folder is in use and goes at a cleanup after the next restart"

        $script:delete  = $script:deleteFiles
        $script:refusal = [System.IO.IOException]::new($script:inUse, $script:sharingViolation)
        function Remove-Item {
            [CmdletBinding()] param($LiteralPath, [switch]$Recurse, [switch]$Force)
            & $script:delete $LiteralPath
            if ($script:refusal) { $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new($script:refusal, 'Refused', 'WriteError', $LiteralPath)) }
        }
        function Get-TakeownYesLetter { 'J' }
        function takeown.exe { $global:LASTEXITCODE = 0 }
        function icacls.exe  { $global:LASTEXITCODE = 0 }
    }
    AfterEach { [System.IO.Directory]::Delete($script:base, $true) }

    It 'says REMOVED when nothing holds the folder' {
        $script:delete  = { param($Folder) [System.IO.Directory]::Delete($Folder, $true) }
        $script:refusal = $null
        Remove-PathWithOwnership -Path $script:folder -Recurse $true
        $script:log | Should -Be @("  $script:folder REMOVED (with takeown)")
        $script:cleanupFailures | Should -Be 0
        $script:folder | Should -Not -Exist
    }

    It 'says that a folder in use is emptied, and counts no failure, when only empty folders are left' {
        Remove-PathWithOwnership -Path $script:folder -Recurse $true
        $script:log | Should -Be @($script:emptiedLine)
        $script:log[0] | Should -Not -Match 'REMOVED|FAILED'
        $script:cleanupFailures | Should -Be 0
        $script:sub | Should -Exist
    }

    It 'knows the error by its code: a message in another language says the same' {
        $script:refusal = [System.IO.IOException]::new('Der Prozess kann nicht auf die Datei zugreifen, da sie von einem anderen Prozess verwendet wird.', $script:sharingViolation)
        Remove-PathWithOwnership -Path $script:folder -Recurse $true
        $script:log | Should -Be @($script:emptiedLine)
        $script:cleanupFailures | Should -Be 0
    }

    It 'fails on every other error, also with an empty folder and the same message: <Name>' -ForEach @(
        @{ Name = '145, directory not empty';    Refusal = [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.', 0x80070091) }
        @{ Name = '33, lock violation';          Refusal = [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.', 0x80070021) }
        @{ Name = 'an I/O error without a code'; Refusal = [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.') }
        @{ Name = '5, access denied';            Refusal = [System.UnauthorizedAccessException]::new('The process cannot access the file because it is being used by another process.') }
    ) {
        $script:refusal = $Refusal
        Remove-PathWithOwnership -Path $script:folder -Recurse $true
        $script:log | Should -Be @("  $script:folder takeown-remove FAILED: $script:inUse")
        $script:cleanupFailures | Should -Be 1
    }

    It 'fails when a file is left: <Name>' -ForEach @(
        @{ Name = 'in the folder';                         Left = 'left.dll' }
        @{ Name = 'in a subfolder';                        Left = 'sub/left.dll' }
        @{ Name = 'a hidden and system one';               Left = '.left' }
        @{ Name = 'a hidden and system one in a subfolder'; Left = 'sub/.left' }
    ) {
        $script:left = Join-Path $script:folder $Left
        $script:delete = {
            param($Folder)
            & $script:deleteFiles $Folder
            Set-Content -LiteralPath $script:left -Value 'x'
            # Elsewhere the dot in front of the name hides a file.
            if ($IsWindows -and (Split-Path -Leaf $script:left) -eq '.left') { [System.IO.File]::SetAttributes($script:left, 'Hidden, System') }
        }
        Remove-PathWithOwnership -Path $script:folder -Recurse $true
        $script:log | Should -Be @("  $script:folder takeown-remove FAILED: $script:inUse")
        $script:cleanupFailures | Should -Be 1
        $script:left | Should -Exist
    }

    It 'fails when a link to a folder is left, though that folder is empty: <Name>' -ForEach @(
        @{ Name = 'in the folder';  At = 'link' }
        @{ Name = 'in a subfolder'; At = 'sub/link' }
    ) {
        $target = Join-Path $script:base 'elsewhere'
        New-Item -ItemType Directory -Path $target | Out-Null
        $link = Join-Path $script:folder $At
        try {
            New-FolderLink -Path $link -Target $target
            Remove-PathWithOwnership -Path $script:folder -Recurse $true
            $script:log | Should -Be @("  $script:folder takeown-remove FAILED: $script:inUse")
            $script:cleanupFailures | Should -Be 1
        } finally {
            # The recursive delete in AfterEach fails on a junction, so the link goes first. An error here must not hide a failed check.
            try { [System.IO.Directory]::Delete($link) } catch { }
        }
    }

    It 'fails when a subfolder cannot be read, though all that can be read is empty' {
        $script:delete = { param($Folder) & $script:deleteFiles $Folder; Set-FolderReadable -Path $script:sub -Readable $false }
        try {
            Remove-PathWithOwnership -Path $script:folder -Recurse $true
            { [System.IO.Directory]::GetFileSystemEntries($script:sub) } | Should -Throw -Because 'this test needs a folder that cannot be read'
        } finally { Set-FolderReadable -Path $script:sub -Readable $true }
        $script:log | Should -Be @("  $script:folder takeown-remove FAILED: $script:inUse")
        $script:cleanupFailures | Should -Be 1
    }

    It 'fails when the folder is not there any more: <Name>' -ForEach @(
        @{ Name = 'Get-Item gives an error';             Silent = $false }
        @{ Name = 'Get-Item gives no item and no error'; Silent = $true }
    ) {
        $script:delete = { param($Folder) [System.IO.Directory]::Delete($Folder, $true) }
        if ($Silent) { function Get-Item { [CmdletBinding()] param($LiteralPath, [switch]$Force) } }
        Remove-PathWithOwnership -Path $script:folder -Recurse $true
        $script:log | Should -Be @("  $script:folder takeown-remove FAILED: $script:inUse")
        $script:cleanupFailures | Should -Be 1
    }

    It 'fails as before for an item that is not removed with everything in it: <Name>' -ForEach @(
        @{ Name = 'a file in use';          Item = 'Webview/a.exe' }
        @{ Name = 'an empty folder in use'; Item = 'Webview/empty' }
    ) {
        New-Item -ItemType Directory -Path (Join-Path $script:folder 'empty') | Out-Null
        $script:delete = { }
        $path = Join-Path $script:base $Item
        Remove-PathWithOwnership -Path $path -Recurse $false
        $script:log | Should -Be @("  $path takeown-remove FAILED: $script:inUse")
        $script:cleanupFailures | Should -Be 1
        $path | Should -Exist
    }
}

Describe 'The whole generated script, run in its own process' {
    BeforeAll {
        # Everything Windows-only is replaced; the file system and the run lock are real.
        $script:standIns = @'
function New-PSDrive { }
function Get-PSDrive { }
function Get-ChildItem { }
function Import-Module { }
function Get-AppxPackage { [CmdletBinding()] param([switch]$AllUsers, $Name) }
function Get-AppxProvisionedPackage { [CmdletBinding()] param([switch]$Online) if ($env:T11_FAIL) { throw 'servicing is busy' } }
function reg.exe { [IO.File]::AppendAllText($env:T11_REG, "$($args[0])`n"); $global:LASTEXITCODE = 0 }
'@
        $script:runLog = 'Windows/Logs/tiny11-cleanup.log'

        function New-RunFolder {
            param([object[]]$Items, [string]$MoreStandIns)
            $root = Join-Path ([System.IO.Path]::GetTempPath()) "t11-run-$([guid]::NewGuid())"
            New-Item -ItemType Directory -Path (Join-Path $root 'Users/Default') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $root 'Users/Default/NTUSER.DAT') -Value 'x'
            $resolved = @{}
            foreach ($i in $Items) { $resolved[$i.id] = [pscustomobject]@{ EffectiveState = 'apply' } }
            $text = New-Tiny11PostBootCleanupScript -Catalog ([pscustomobject]@{ Items = $Items }) -ResolvedSelections $resolved
            Set-Content -LiteralPath (Join-Path $root 'run.ps1') -Value ($script:standIns + "`n" + $MoreStandIns + "`n" + $text)
            $root
        }
        function Invoke-Run {
            param([string]$Root, [switch]$Fail)
            $old = $env:SystemDrive
            try {
                $env:SystemDrive = $Root
                $env:T11_REG = Join-Path $Root 'reg.txt'
                $env:T11_FAIL = if ($Fail) { '1' } else { $null }
                & (Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })) -NoProfile -NonInteractive -File (Join-Path $Root 'run.ps1') | Out-Null
                $LASTEXITCODE
            } finally {
                $env:SystemDrive = $old
                $env:T11_REG = $null
                $env:T11_FAIL = $null
            }
        }
        $script:appx = [pscustomobject]@{ id = 'a'; displayName = 'A'; actions = @([pscustomobject]@{ type = 'provisioned-appx'; packagePrefix = 'A.Pkg' }) }
        $script:user = [pscustomobject]@{ id = 'u'; displayName = 'U'; actions = @([pscustomobject]@{ type = 'registry'; hive = 'NTUSER'; key = 'Software\X'; op = 'remove' }) }
        $script:roots = @()
    }
    AfterAll { $script:roots | ForEach-Object { Remove-Item -LiteralPath $_ -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'exits 0 and logs both banners when every step worked' {
        $script:roots += $root = New-RunFolder -Items @($script:appx, $script:user)
        Invoke-Run -Root $root | Should -Be 0
        $log = Get-Content -LiteralPath (Join-Path $root $script:runLog) -Raw
        $log | Should -Match '==== tiny11-cleanup triggered ===='
        $log | Should -Match '==== tiny11-cleanup done ===='
        Get-Content -LiteralPath (Join-Path $root 'reg.txt') | Should -Be @('load', 'unload')
    }

    It 'exits 1 and names the count when a step failed' {
        $script:roots += $root = New-RunFolder -Items @($script:appx, $script:user)
        Invoke-Run -Root $root -Fail | Should -Be 1
        $log = Get-Content -LiteralPath (Join-Path $root $script:runLog) -Raw
        $log | Should -Match '1 step\(s\) FAILED'
        $log | Should -Match '==== tiny11-cleanup done ===='
    }

    It 'exits <Code> when a folder in use cannot be deleted and <Name>' -ForEach @(
        @{ Name = 'is empty';           Left = $null;      Code = 0; Line = 'emptied \(with takeown\); the empty folder is in use' }
        @{ Name = 'still has a file'; Left = 'left.dll'; Code = 1; Line = 'takeown-remove FAILED: in use' }
    ) {
        $held = [pscustomobject]@{ id = 'h'; displayName = 'H'; actions = @([pscustomobject]@{ type = 'filesystem'; op = 'takeown-and-remove'; path = 'Windows\Held'; recurse = $true }) }
        $script:roots += $root = New-RunFolder -Items @($held) -MoreStandIns @'
function takeown.exe { $global:LASTEXITCODE = 0 }
function icacls.exe  { $global:LASTEXITCODE = 0 }
function Remove-Item {
    [CmdletBinding()] param($LiteralPath, [switch]$Recurse, [switch]$Force)
    $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new([System.IO.IOException]::new('in use', 0x80070020), 'Refused', 'WriteError', $LiteralPath))
}
'@
        $folder = Join-Path $root 'Windows/Held'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        if ($Left) { Set-Content -LiteralPath (Join-Path $folder $Left) -Value 'x' }
        Invoke-Run -Root $root | Should -Be $Code
        $log = Get-Content -LiteralPath (Join-Path $root $script:runLog) -Raw
        $log | Should -Match $Line
        $log -match 'step\(s\) FAILED' | Should -Be ($Code -eq 1)
        $log | Should -Match '==== tiny11-cleanup done ===='
    }

    It 'never loads the default-user hive when no item writes per-user settings' {
        $script:roots += $root = New-RunFolder -Items @($script:appx)
        Invoke-Run -Root $root | Should -Be 0
        Test-Path -LiteralPath (Join-Path $root 'reg.txt') | Should -BeFalse
    }

    It 'does nothing while another run holds the lock, and works again after it is released' {
        $script:roots += $root = New-RunFolder -Items @($script:appx, $script:user)
        $mutex = New-Object System.Threading.Mutex($false, 'Global\tiny11-cleanup')
        $mutex.WaitOne(0) | Should -BeTrue
        try {
            Invoke-Run -Root $root | Should -Be 0
            $log = Get-Content -LiteralPath (Join-Path $root $script:runLog) -Raw
            $log | Should -Match 'another run is in progress'
            $log | Should -Not -Match 'triggered'
            Test-Path -LiteralPath (Join-Path $root 'reg.txt') | Should -BeFalse
        } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
        Invoke-Run -Root $root | Should -Be 0
        Get-Content -LiteralPath (Join-Path $root $script:runLog) -Raw | Should -Match 'tiny11-cleanup done'
    }

    It 'takes over the lock of a run that died holding it' {
        $script:roots += $root = New-RunFolder -Items @($script:appx)
        # Keeping a handle open here keeps the lock object alive after its owner has exited.
        $mutex = New-Object System.Threading.Mutex($false, 'Global\tiny11-cleanup')
        try {
            Set-Content -LiteralPath (Join-Path $root 'die.ps1') -Value @'
$m = New-Object System.Threading.Mutex($false, 'Global\tiny11-cleanup')
if (-not $m.WaitOne(0)) { [Environment]::Exit(9) }
[Environment]::Exit(3)
'@
            & (Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })) -NoProfile -NonInteractive -File (Join-Path $root 'die.ps1')
            $LASTEXITCODE | Should -Be 3
            Invoke-Run -Root $root | Should -Be 0
            Get-Content -LiteralPath (Join-Path $root $script:runLog) -Raw | Should -Match 'tiny11-cleanup done'
        } finally { $mutex.Dispose() }
    }
}

Describe 'A step that would ask a question' {
    It 'is a failure in the log, started with the arguments of the scheduled task' {
        # Remove-Item without -Recurse asks before it deletes a folder that is not empty.
        $root = Join-Path ([System.IO.Path]::GetTempPath()) "t11-ask-$([guid]::NewGuid())"
        try {
            $kept = Join-Path $root 'folder/kept.txt'
            New-Item -ItemType File -Path $kept -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $root 'ask.ps1') -Value (@'
function Write-CleanupLog { param([string]$Message) "log: $Message" }
function Write-CleanupFailure { param([string]$Message) "failure: $Message" }
'@ + "`n" + $script:helpers + "`nRemove-PathIfPresent -Path '$(Join-Path $root 'folder')' -Recurse `$false")
            $arguments = ([xml](New-Tiny11PostBootTaskXml)).Task.Actions.Exec.Arguments -replace '-WindowStyle Hidden ', '' -replace '-File ".*"$', "-File `"$(Join-Path $root 'ask.ps1')`""
            $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })), $arguments)
            $start.UseShellExecute = $false; $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true
            $process = [System.Diagnostics.Process]::Start($start)
            $process.StandardInput.Close()     # so that a question ends here at once instead of waiting
            $said = $process.StandardOutput.ReadToEnd()
            $process.WaitForExit()
            $said | Should -Match 'failure: .*folder remove FAILED: .*[Nn]on-?[Ii]nteractive' -Because "it said: $said"
            $kept | Should -Exist
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'When the default-user hive is held' {
    It 'loads it right before the first per-user command and unloads it right after the last' {
        $items = @(
            [pscustomobject]@{ id = 'a'; displayName = 'A'; actions = @([pscustomobject]@{ type = 'provisioned-appx'; packagePrefix = 'A.Pkg' }) }
            [pscustomobject]@{ id = 'm'; displayName = 'M'; actions = @(
                [pscustomobject]@{ type = 'registry'; hive = 'SOFTWARE'; key = 'X'; op = 'remove' }
                [pscustomobject]@{ type = 'registry'; hive = 'NTUSER'; key = 'X'; op = 'remove' }) }
            [pscustomobject]@{ id = 'n'; displayName = 'N'; actions = @(
                [pscustomobject]@{ type = 'registry-pattern-zero'; hive = 'NTUSER'; key = 'X'; namePattern = 'S-*'; valueType = 'REG_DWORD' }
                [pscustomobject]@{ type = 'registry'; hive = 'SOFTWARE'; key = 'X'; op = 'remove' }) }
            [pscustomobject]@{ id = 'b'; displayName = 'B'; actions = @([pscustomobject]@{ type = 'provisioned-appx'; packagePrefix = 'B.Pkg' }) }
        )
        $resolved = @{}
        foreach ($i in $items) { $resolved[$i.id] = [pscustomobject]@{ EffectiveState = 'apply' } }
        $text = New-Tiny11PostBootCleanupScript -Catalog ([pscustomobject]@{ Items = $items }) -ResolvedSelections $resolved
        $calls = @($text -split "`r?`n" | Where-Object { $_ -match '^(Mount|Dismount|Remove|Set)-\w+( -|$)' } | ForEach-Object { ($_ -split ' ')[0] })
        $calls | Should -Be @(
            'Remove-AppxByPackagePrefix', 'Remove-RegistryKey',
            'Mount-DefaultUserHive', 'Remove-RegistryKeyForAllUsers', 'Set-RegistryValuePatternToZeroForAllUsers', 'Dismount-DefaultUserHive',
            'Remove-RegistryKey', 'Remove-AppxByPackagePrefix',
            'Dismount-DefaultUserHive'   # the footer's safety net: does nothing when the hive is already unloaded
        )
    }
}
