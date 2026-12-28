Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Hives'

Describe 'Invoke-Tiny11HostTool' {
    BeforeEach {
        # A .ps1 stands in for the exe: `exit` sets $LASTEXITCODE as a native exe does.
        $script:savedRoot = $env:SystemRoot
        $env:SystemRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Force -Path (Join-Path $env:SystemRoot 'System32') | Out-Null
        $script:tool = Join-Path $env:SystemRoot 'System32/fake.ps1'
    }
    AfterEach { $env:SystemRoot = $script:savedRoot }
    It 'runs the tool from System32 and returns its exit code and output lines' {
        Set-Content -LiteralPath $script:tool -Value '"one $($args -join "+")"; "two"; exit 7'
        $r = Invoke-Tiny11HostTool -Name 'fake.ps1' -Arguments @('/a', 'b c')
        $r.ExitCode | Should -Be 7
        $r.Output   | Should -Be @('one /a+b c', 'two')
    }
    It 'throws when the tool cannot be started, instead of returning a stale exit code' {
        { Invoke-Tiny11HostTool -Name 'missing.exe' } | Should -Throw -ExpectedMessage '*missing.exe*'
    }
    It 'runs the tool with ErrorActionPreference Continue even under a caller that uses Stop' {
        # Windows PowerShell 5.1 turns the first stderr line of a redirected native command
        # into a terminating error under Stop, which would hide the tool's exit code.
        Set-Content -LiteralPath $script:tool -Value '"$ErrorActionPreference"; exit 0'
        $saved = $global:ErrorActionPreference
        try {
            $global:ErrorActionPreference = 'Stop'
            (Invoke-Tiny11HostTool -Name 'fake.ps1').Output | Should -Be 'Continue'
        } finally { $global:ErrorActionPreference = $saved }
    }
}

Describe 'reg.exe wrappers under a caller that uses ErrorActionPreference Stop' {
    BeforeEach {
        $script:fakeReg = Join-Path $TestDrive 'reg.ps1'
        Mock -CommandName 'Get-Tiny11RegExePath' -ModuleName 'Tiny11.Hives' -MockWith { Join-Path $TestDrive 'reg.ps1' }
        $script:saved = $global:ErrorActionPreference
        $global:ErrorActionPreference = 'Stop'
    }
    AfterEach { $global:ErrorActionPreference = $script:saved }
    It 'Invoke-Tiny11RegExe runs reg.exe with Continue, so an absent key is an exit code and not an exception' {
        Set-Content -LiteralPath $script:fakeReg -Value '"$ErrorActionPreference"; exit 1'
        $r = Invoke-Tiny11RegExe 'query' 'HKLM\zSOFTWARE\Absent'
        $r.ExitCode | Should -Be 1
        $r.Output   | Should -Be 'Continue'
    }
    It 'Invoke-RegCommand runs reg.exe with Continue and throws with the exit code and the command' {
        Set-Content -LiteralPath $script:fakeReg -Value '"eap=$ErrorActionPreference"; exit 5'
        { Invoke-RegCommand 'add' 'HKLM\zSOFTWARE\K' } | Should -Throw -ExpectedMessage '*(exit 5): add HKLM\zSOFTWARE\K*eap=Continue*'
    }
}

Describe 'Get-Tiny11TakeownYes' {
    BeforeEach { InModuleScope 'Tiny11.Hives' { $script:Tiny11TakeownYes = $null } }
    AfterAll   { InModuleScope 'Tiny11.Hives' { $script:Tiny11TakeownYes = $null } }
    It 'takes the yes letter from the choice.exe prompt: <Prompt> gives <Letter>' -ForEach @(
        @{ Prompt = '[Y,N]?'; Letter = 'Y' }
        @{ Prompt = '[J,N]?'; Letter = 'J' }
        @{ Prompt = '[S,N]?'; Letter = 'S' }
    ) {
        $script:prompt = $Prompt
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Hives' -MockWith { [pscustomobject]@{ ExitCode = 255; Output = @($script:prompt) } }
        Get-Tiny11TakeownYes | Should -BeExactly $Letter
    }
    It 'falls back to Y when choice.exe prints nothing usable' {
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Hives' -MockWith { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        Get-Tiny11TakeownYes | Should -BeExactly 'Y'
    }
    It 'falls back to Y when it cannot be started' {
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Hives' -MockWith { throw 'no cmd.exe' }
        Get-Tiny11TakeownYes | Should -BeExactly 'Y'
    }
}

Describe 'Dismount-Tiny11AllHives' {
    BeforeEach { Mock -CommandName 'Start-Sleep' -ModuleName 'Tiny11.Hives' -MockWith { } }
    It 'unloads only the hives that are loaded, so a half-finished load leaves nothing and warns about nothing' {
        Mock -CommandName 'Test-Tiny11HiveLoaded' -ModuleName 'Tiny11.Hives' -MockWith { $Hive -in 'COMPONENTS', 'NTUSER' }
        Mock -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -MockWith { }
        Dismount-Tiny11AllHives -WarningVariable warnings -WarningAction SilentlyContinue
        Should -Invoke -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -Times 2 -Exactly -ParameterFilter { $RegArgs -contains 'unload' }
        $warnings | Should -BeNullOrEmpty
    }
    It 'warns, and still tries the others, when a loaded hive does not unload' {
        Mock -CommandName 'Test-Tiny11HiveLoaded' -ModuleName 'Tiny11.Hives' -MockWith { $true }
        Mock -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -MockWith { if ($RegArgs -contains 'HKLM\zSYSTEM') { throw 'in use' } }
        Dismount-Tiny11AllHives -WarningVariable warnings -WarningAction SilentlyContinue
        Should -Invoke -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -Times 7 -Exactly     # four hives, and three tries for SYSTEM
        "$warnings" | Should -Match 'SYSTEM.*in use'
        @($warnings).Count | Should -Be 1
    }
    It 'tries again when a hive is in use for a moment, and then warns about nothing' {
        $script:tries = 0
        Mock -CommandName 'Test-Tiny11HiveLoaded' -ModuleName 'Tiny11.Hives' -MockWith { $Hive -eq 'SOFTWARE' }
        Mock -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -MockWith { if (++$script:tries -lt 3) { throw 'in use' } }
        Dismount-Tiny11AllHives -WarningVariable warnings -WarningAction SilentlyContinue
        $script:tries | Should -Be 3
        $warnings | Should -BeNullOrEmpty
    }
    It 'unloads the other hives when one cannot even be asked about' {
        # It runs in finally blocks: a throw would leave the rest loaded and hide the error that ended the build.
        Mock -CommandName 'Test-Tiny11HiveLoaded' -ModuleName 'Tiny11.Hives' -MockWith { if ($Hive -eq 'DEFAULT') { throw 'reg.exe could not be started' }; $true }
        Mock -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -MockWith { }
        { Dismount-Tiny11AllHives -WarningVariable script:said -WarningAction SilentlyContinue } | Should -Not -Throw
        Should -Invoke -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -Times 4 -Exactly -ParameterFilter { $RegArgs -contains 'unload' }
        "$($script:said)" | Should -Match 'DEFAULT.*could not be started'
    }
}

Describe 'Remove-Tiny11ShortLink' {
    It 'passes over a folder of that name whose rights cannot be read' {
        # Any user can make one in ProgramData, and without this it would stop every build and every cleanup.
        $saved = $env:ProgramData
        try {
            $env:ProgramData = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            $folder = Join-Path $env:ProgramData 't11-0a1b2c3d'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            # Linux has no Windows permissions, so there the real call fails.
            if ($IsWindows) { Mock -CommandName 'Get-FolderAcl' -ModuleName 'Tiny11.Hives' -MockWith { throw [System.UnauthorizedAccessException]::new('Access is denied.') } }
            { Remove-Tiny11ShortLink } | Should -Not -Throw
            $folder | Should -Exist
        } finally { $env:ProgramData = $saved }
    }
}

Describe 'Enter-/Exit-Tiny11BuildLock' {
    BeforeAll {
        $script:hivesPath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Hives.psm1')).Path
        # The second build is a separate process, as it is in real use.
        $script:child = Join-Path $TestDrive 'second-build.ps1'
        Set-Content -LiteralPath $script:child -Value @'
param($Module, $Name, [switch]$Die)
Import-Module $Module
try {
    $lock = Enter-Tiny11BuildLock -Name $Name
    if ($Die) { 'acquired'; [Environment]::Exit(0) }
    Exit-Tiny11BuildLock -Lock $lock
    'acquired'
} catch { "refused: $($_.Exception.Message)" }
'@
        $script:pwsh = (Get-Process -Id $PID).Path
    }
    It 'refuses a second build at once while the first holds the lock, and lets it in afterwards' {
        $name = "Global\tiny11options-test-$([guid]::NewGuid())"
        $lock = Enter-Tiny11BuildLock -Name $name
        try     { & $script:pwsh -NoProfile -File $script:child $script:hivesPath $name | Should -Match '^refused: .*already running' }
        finally { Exit-Tiny11BuildLock -Lock $lock }
        & $script:pwsh -NoProfile -File $script:child $script:hivesPath $name | Should -Be 'acquired'
    }
    It 'gives the lock to the next build when the first one died holding it' {
        $name = "Global\tiny11options-test-$([guid]::NewGuid())"
        # This handle keeps the mutex alive after its owner is gone, so the next owner really
        # meets an abandoned mutex and not a new one.
        $keep = [System.Threading.Mutex]::new($false, $name)
        try {
            & $script:pwsh -NoProfile -File $script:child $script:hivesPath $name -Die | Should -Be 'acquired'
            { Exit-Tiny11BuildLock -Lock (Enter-Tiny11BuildLock -Name $name) } | Should -Not -Throw
        } finally { $keep.Dispose() }
    }
    It 'accepts $null on exit' { { Exit-Tiny11BuildLock -Lock $null } | Should -Not -Throw }
}

Describe 'ConvertTo-Tiny11MarkerJson' {
    BeforeDiscovery {
        $hosts = @(@{ Shell = (Get-Process -Id $PID).Path })
        if ($IsWindows) { $hosts += @{ Shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' } }
    }
    It 'gives one plain ASCII line that a console with another code page cannot damage (<Shell>)' -ForEach $hosts {
        # The names are built from numbers: this file and the child script stay ASCII.
        $child = Join-Path $TestDrive 'child.ps1'
        Set-Content -LiteralPath $child -Value @'
param($Module, $Encoding)
Import-Module $Module -Force -DisableNameChecking
[Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding($Encoding)
$names = @(
    "C:\Users\Jos$([char]0xE9)"
    "J$([char]0xFC)rgen"
    -join [char[]](0x5C71, 0x7530, 0x592A, 0x90CE)
    [char]::ConvertFromUtf32(0x1F600)
)
[Console]::WriteLine((ConvertTo-Tiny11MarkerJson @{ type = 'build-error'; payload = @{ names = $names; text = "two`r`nlines, a tab`t and a `"quote`"" } }))
'@
        $module = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Hives.psm1')).Path
        foreach ($encoding in 'us-ascii', 'iso-8859-1') {
            $lines = @(& $Shell -NoProfile -ExecutionPolicy Bypass -File $child $module $encoding)
            $lines.Count | Should -Be 1
            $lines[0] | Should -Not -Match '[^\x20-\x7E]'
            $marker = $lines[0] | ConvertFrom-Json
            $marker.type | Should -BeExactly 'build-error'
            $marker.payload.names | Should -BeExactly @(
                "C:\Users\Jos$([char]0xE9)"
                "J$([char]0xFC)rgen"
                -join [char[]](0x5C71, 0x7530, 0x592A, 0x90CE)
                [char]::ConvertFromUtf32(0x1F600)
            )
            $marker.payload.text | Should -BeExactly "two`r`nlines, a tab`t and a `"quote`""
        }
    }
}

Describe '<Name> and the marker function' -ForEach @(
    @{ Name = 'tiny11maker-from-config.ps1';     ErrorType = 'build-error';   Arguments = @('-ConfigPath', 'c.json', '-Source', 'C:\w.iso', '-OutputIso', 'C:\out.iso') }
    @{ Name = 'tiny11Coremaker-from-config.ps1'; ErrorType = 'build-error';   Arguments = @('-Source', 'C:\w.iso', '-OutputIso', 'C:\out.iso') }
    @{ Name = 'tiny11-cancel-cleanup.ps1';       ErrorType = 'cleanup-error'; Arguments = @('-MountDir', 'C:\m', '-SourceDir', 'C:\s') }
) {
    BeforeAll { $script:original = (Resolve-Path (Join-Path $PSScriptRoot '..' $Name)).Path }
    It 'still writes its error marker, in ASCII, when the modules cannot be loaded' {
        $folder = Join-Path $TestDrive "Jos$([char]0xE9) $([guid]::NewGuid())"
        New-Item -ItemType Directory -Path $folder | Out-Null
        Copy-Item -LiteralPath $script:original -Destination $folder
        Set-Content -LiteralPath (Join-Path $folder 'c.json') -Value '{}'
        $with = @($Arguments | ForEach-Object { if ($_ -eq 'c.json') { Join-Path $folder $_ } else { $_ } })
        $lines = @(& (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $folder $Name) @with)
        $LASTEXITCODE | Should -Be 1
        $lines.Count | Should -Be 1
        $lines[0] | Should -Not -Match '[^\x20-\x7E]'
        $marker = $lines[0] | ConvertFrom-Json
        $marker.type | Should -Be $ErrorType
        $marker.payload.message | Should -BeLike "*Jos$([char]0xE9)*.psm1*"
    }
    It 'uses the shared function when it is there' {
        Mock ConvertTo-Tiny11MarkerJson { 'from the shared function' }
        $with = @{}
        for ($i = 0; $i -lt $Arguments.Count; $i += 2) { $with[$Arguments[$i].TrimStart('-')] = $Arguments[$i + 1] }
        Mock Enter-Tiny11BuildLock { throw 'not in a test' }
        $console = [Console]::Out
        $text = [System.IO.StringWriter]::new()
        try { [Console]::SetOut($text); & $script:original @with | Out-Null }
        finally { [Console]::SetOut($console) }
        $text.ToString() -split '\r?\n' | Where-Object { $_ } | Select-Object -Unique | Should -Be 'from the shared function'
    }
}

Describe 'What a build script needs from the PowerShell that runs it' {
    BeforeAll { Import-Tiny11Module -Name 'Tiny11.Hives' }
    It 'knows a pwsh that pwsh started: <Parent>, <Edition>' -ForEach @(
        @{ Parent = 'pwsh';       Edition = 'Core';    Is = $true }
        @{ Parent = 'cmd';        Edition = 'Core';    Is = $false }
        @{ Parent = 'pwsh';       Edition = 'Desktop'; Is = $false }
        @{ Parent = 'not to be found'; Edition = 'Core'; Is = $false }
    ) {
        InModuleScope Tiny11.Hives -Parameters $_ {
            param($Parent, $Edition, $Is)
            $PSVersionTable = @{ PSEdition = $Edition }
            function Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) if ($Filter -eq "ProcessId=$PID") { [pscustomobject]@{ ParentProcessId = 4711 } } }
            function Get-Process { [CmdletBinding()] param($Id) if ($Id -ne 4711 -or $Parent -like 'not*') { throw 'no such process' }; [pscustomobject]@{ ProcessName = $Parent } }
            Test-PwshFromPwsh | Should -Be $Is
        }
    }
    It 'lets an administrator in Windows PowerShell pass, and names the script to everyone else' {
        Mock -ModuleName Tiny11.Hives Test-PwshFromPwsh { $script:pwsh }
        Mock -ModuleName Tiny11.Hives Test-Administrator { $script:admin }
        $script:pwsh = $false; $script:admin = $true
        { Assert-Tiny11BuildSession -Script 'x.ps1' } | Should -Not -Throw
        $script:admin = $false
        { Assert-Tiny11BuildSession -Script 'x.ps1' } | Should -Throw -ExpectedMessage 'x.ps1 needs administrator rights*'
        { Assert-Tiny11NotPwshFromPwsh -Script 'x.ps1' } | Should -Not -Throw     # tiny11maker.ps1 elevates itself
        $script:pwsh = $true
        { Assert-Tiny11BuildSession -Script 'x.ps1' } | Should -Throw -ExpectedMessage 'pwsh-from-pwsh invocation is not supported*-File x.ps1 *'
    }
}
