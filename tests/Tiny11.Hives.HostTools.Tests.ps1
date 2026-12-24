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

Describe 'Set-Tiny11Utf8Output' {
    It 'makes a child script write its console output in UTF-8, without a byte order mark' {
        # As the launcher does it: a hidden child with a redirected stdout.
        $child = Join-Path $TestDrive 'utf8.ps1'
        Set-Content -LiteralPath $child -Value 'param($m) Import-Module $m; Set-Tiny11Utf8Output; [Console]::WriteLine("C:\Users\J" + [char]0xFC + "rgen")'
        $module = (Resolve-Path (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Hives.psm1')).Path
        $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path, "-NoProfile -File `"$child`" `"$module`"")
        $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $bytes = [System.IO.MemoryStream]::new()
        $p.StandardOutput.BaseStream.CopyTo($bytes)
        $p.WaitForExit()
        $expected = [System.Text.UTF8Encoding]::new($false).GetBytes("C:\Users\J$([char]0xFC)rgen$([Environment]::NewLine)")
        [Convert]::ToHexString($bytes.ToArray()) | Should -Be ([Convert]::ToHexString($expected))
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
        Should -Invoke -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Hives' -Times 5 -Exactly
        "$warnings" | Should -Match 'SYSTEM.*in use'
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
