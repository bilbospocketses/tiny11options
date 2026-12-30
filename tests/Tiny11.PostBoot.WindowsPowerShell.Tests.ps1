Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The generated scripts run under Windows PowerShell 5.1 and cmd.exe on the installed PC, while this
# suite runs under PowerShell 7. These tests use the real powershell.exe, reg.exe, choice.exe and
# cmd.exe. They need Windows; on any other system they fail, naming the missing program.
# Registry writes go to a throwaway key under HKCU:\Software. Nothing here runs a whole script:
# that would remove apps and services from the test machine.

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $srcDir = Join-Path $script:repoRoot 'src'
    Import-Module (Join-Path $srcDir 'Tiny11.Catalog.psm1') -Force -DisableNameChecking
    Import-Module (Join-Path $srcDir 'Tiny11.Core.psm1')    -Force -DisableNameChecking

    $script:powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script:cmdExe     = Join-Path $env:SystemRoot 'System32\cmd.exe'
    foreach ($program in $script:powershell, $script:cmdExe) {
        if (-not (Test-Path -LiteralPath $program)) { throw "This test needs $program, which is not on this machine." }
    }

    $script:work = Join-Path ([System.IO.Path]::GetTempPath()) "t11-ps51-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $script:work -Force | Out-Null

    # Writes a script the way the build does (UTF-8 with BOM), runs it in 5.1, returns its output.
    function Invoke-PS51 {
        param([string]$Text)
        $file = Join-Path $script:work "$([guid]::NewGuid()).ps1"
        [System.IO.File]::WriteAllText($file, $Text, [System.Text.UTF8Encoding]::new($true))
        @(& $script:powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file)
    }
    $script:helpers = & (Get-Module Tiny11.PostBoot) { $script:helpersBlock }
    $script:logStandIns = @'
$script:cleanupFailures = 0
function Write-CleanupLog { param([string]$Message) $Message }
function Write-CleanupFailure { param([string]$Message) $script:cleanupFailures++; $Message }
'@
}

AfterAll {
    if ($script:work) { Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Generated scripts under Windows PowerShell 5.1' {
    It 'parse without an error: <Name>' -ForEach @(@{ Name = 'tiny11-cleanup.ps1' }, @{ Name = 'tiny11-wu-enforce.ps1' }) {
        $text = if ($Name -eq 'tiny11-cleanup.ps1') {
            $catalog = Get-Tiny11Catalog -Path (Join-Path (Join-Path $script:repoRoot 'catalog') 'catalog.json')
            $resolved = @{}
            foreach ($item in $catalog.Items) { $resolved[$item.id] = [pscustomobject]@{ EffectiveState = 'apply' } }
            New-Tiny11PostBootCleanupScript -Catalog $catalog -ResolvedSelections $resolved
        } else { New-Tiny11CoreWuEnforceScript }
        $target = Join-Path $script:work $Name
        [System.IO.File]::WriteAllText($target, $text, [System.Text.UTF8Encoding]::new($true))
        $out = Invoke-PS51 -Text @"
`$tokens = `$null; `$errors = `$null
[void][System.Management.Automation.Language.Parser]::ParseFile('$target', [ref]`$tokens, [ref]`$errors)
"version `$(`$PSVersionTable.PSVersion.Major), errors `$(`$errors.Count)"
`$errors | ForEach-Object { `$_.ToString() }
"@
        $out | Should -Be 'version 5, errors 0'
    }
}

Describe 'Set-RegistryValue against the real registry' {
    It 'writes each value kind once, reads it back as equal, and corrects a wrong type' {
        $key = "HKCU:\Software\tiny11options-test-$([guid]::NewGuid())"
        $out = Invoke-PS51 -Text ($script:logStandIns + "`n" + $script:helpers + "`n" + @"
try {
    `$cases = @(
        @{ Name = 'dw';  Type = 'DWord';        Value = -1 }
        @{ Name = 'qw';  Type = 'QWord';        Value = 4294967296 }
        @{ Name = 'sz';  Type = 'String';       Value = 'hello' }
        @{ Name = 'exp'; Type = 'ExpandString'; Value = '%SystemRoot%\x' }
        @{ Name = 'bin'; Type = 'Binary';       Value = ([byte[]](1,2,255)) }
        @{ Name = 'be';  Type = 'Binary';       Value = ([byte[]]@()) }
        @{ Name = 'ms';  Type = 'MultiString';  Value = @('a','b') }
    )
    foreach (`$c in `$cases) {
        `$first  = Set-RegistryValue -KeyPath '$key' -Name `$c.Name -Type `$c.Type -Value `$c.Value
        `$second = Set-RegistryValue -KeyPath '$key' -Name `$c.Name -Type `$c.Type -Value `$c.Value
        `$kind = (Get-Item -LiteralPath '$key').GetValueKind(`$c.Name)
        "`$(`$c.Name) `$kind first=`$(`$first -match 'CORRECTED') second=`$(`$second -match 'already')"
    }
    Set-ItemProperty -LiteralPath '$key' -Name 'dw' -Value '-1' -Type String
    `$fixed = Set-RegistryValue -KeyPath '$key' -Name 'dw' -Type 'DWord' -Value -1
    "retyped `$((Get-Item -LiteralPath '$key').GetValueKind('dw')) `$(`$fixed -match 'CORRECTED')"
    "failures `$script:cleanupFailures"
} finally { Remove-Item -LiteralPath '$key' -Recurse -Force -ErrorAction SilentlyContinue }
"@)
        $out | Should -Be @(
            'dw DWord first=True second=True'
            'qw QWord first=True second=True'
            'sz String first=True second=True'
            'exp ExpandString first=True second=True'
            'bin Binary first=True second=True'
            'be Binary first=True second=True'
            'ms MultiString first=True second=True'
            'retyped DWord True'
            'failures 0'
        )
    }
}

Describe 'Windows commands the helpers depend on' {
    It 'Get-ScheduledTask reports a missing task as ObjectNotFound, which the helper logs as absent' {
        $out = Invoke-PS51 -Text ($script:logStandIns + "`n" + $script:helpers + "`n" + @'
Unregister-ScheduledTaskIfPresent -TaskPath '\tiny11options-test\' -TaskName 'no such task'
Unregister-ScheduledTaskFolder -TaskPathPrefix '\tiny11options-test\'
"failures $script:cleanupFailures"
'@)
        $out | Should -Be @(
            '  task \tiny11options-test\no such task absent (no-op)'
            '  task folder \tiny11options-test\ empty (no-op)'
            'failures 0'
        )
    }

    It 'a Windows without the Get-ScheduledTask command is logged as a failure, not as absent' {
        # Without module loading, the command is as unknown to 5.1 as on a Windows without the module.
        $out = Invoke-PS51 -Text ($script:logStandIns + "`n" + $script:helpers + "`n" + @'
$PSModuleAutoLoadingPreference = 'None'
Unregister-ScheduledTaskIfPresent -TaskPath '\tiny11options-test\' -TaskName 'no such task'
Unregister-ScheduledTaskFolder -TaskPathPrefix '\tiny11options-test\'
"failures $script:cleanupFailures"
'@)
        # The message has more than one line.
        $out -join ' ' | Should -Match "no such task query FAILED: .*'Get-ScheduledTask'.*task folder .* query FAILED: .*'Get-ScheduledTask'"
        $out[-1] | Should -Be 'failures 2'
    }

    It 'Get-TakeownYesLetter returns the letter takeown accepts on this Windows' {
        $folder = Join-Path $script:work 'takeown'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $out = Invoke-PS51 -Text ($script:helpers + "`n" + @"
`$letter = Get-TakeownYesLetter
& takeown.exe /f '$folder' /r /d `$letter | Out-Null
"`$(`$letter.Length) `$LASTEXITCODE"
"@)
        $out | Should -Be '1 0'
    }

    It 'the run lock: a second process sees it held, and takes it over when its owner dies' {
        $try = @'
$held = $false
try { $m = New-Object System.Threading.Mutex($false, 'Global\tiny11-cleanup-test'); $held = $m.WaitOne(0) }
catch [System.Threading.AbandonedMutexException] { $held = $true }
"$held"
[Environment]::Exit(0)
'@
        $mutex = New-Object System.Threading.Mutex($false, 'Global\tiny11-cleanup-test')
        try {
            $mutex.WaitOne(0) | Should -BeTrue
            Invoke-PS51 -Text $try | Should -Be 'False'
            $mutex.ReleaseMutex()
            Invoke-PS51 -Text $try | Should -Be 'True'    # this process exits without releasing it
            Invoke-PS51 -Text $try | Should -Be 'True'    # so this one finds it abandoned
        } finally { $mutex.Dispose() }
    }
}

Describe 'Remove-PathWithOwnership and a folder that another process has open' {
    # This process holds a real handle, as a program holds the folder it runs in: others may read and write, not
    # delete. The helper runs in the real 5.1, with the real takeown.exe and icacls.exe, on a folder of this test.
    BeforeAll {
        Add-Type -Namespace Tiny11Tests -Name FolderHandle -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
'@
        function Open-Folder {
            param([string]$Path)
            # FILE_LIST_DIRECTORY; FILE_SHARE_READ and FILE_SHARE_WRITE; OPEN_EXISTING; FILE_FLAG_BACKUP_SEMANTICS.
            $handle = [Tiny11Tests.FolderHandle]::CreateFileW($Path, 1, 3, [IntPtr]::Zero, 3, 0x02000000, [IntPtr]::Zero)
            if ($handle.IsInvalid) { throw "The folder could not be opened: error $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
            $handle
        }
        function Invoke-Removal {
            param([string]$Path, [bool]$Recurse)
            Invoke-PS51 -Text ($script:logStandIns + "`n" + $script:helpers + "`n" + @"
Remove-PathWithOwnership -Path '$Path' -Recurse `$$Recurse
"failures `$script:cleanupFailures"
"@)
        }
    }
    BeforeEach {
        $script:folder = Join-Path $script:work "held-$([guid]::NewGuid())"
        New-Item -ItemType Directory -Path (Join-Path $script:folder 'sub') -Force | Out-Null
        $script:file = Join-Path $script:folder 'a.dll'
        foreach ($name in 'a.dll', 'b.dll', 'sub\c.dll') { [System.IO.File]::WriteAllText((Join-Path $script:folder $name), 'x') }
        [System.IO.File]::SetAttributes($script:file, 'Hidden, System')
    }

    It 'Remove-Item gives the error of a held folder as an IOException with the code 0x80070020' {
        $handle = Open-Folder -Path $script:folder
        try {
            $out = Invoke-PS51 -Text @"
try { Remove-Item -LiteralPath '$($script:folder)' -Recurse -Force -ErrorAction Stop; 'no error' }
catch { "`$(`$_.Exception.GetType().FullName) `$('{0:X8}' -f `$_.Exception.HResult)" }
"@
        } finally { $handle.Dispose() }
        $out | Should -Be 'System.IO.IOException 80070020'
    }

    It 'removes a folder that nobody holds' {
        $out = Invoke-Removal -Path $script:folder -Recurse $true
        $out[-2] | Should -Be "  $($script:folder) REMOVED (with takeown)"
        $out[-1] | Should -Be 'failures 0'
        Test-Path -LiteralPath $script:folder | Should -BeFalse
    }

    It 'empties a held folder without a failure, and removes it in a run after it is released' {
        $handle = Open-Folder -Path $script:folder
        try { $out = Invoke-Removal -Path $script:folder -Recurse $true } finally { $handle.Dispose() }
        $out[-2] | Should -Be "  $($script:folder) emptied (with takeown); the empty folder is in use and goes at a cleanup after the next restart"
        $out[-1] | Should -Be 'failures 0'
        Test-Path -LiteralPath $script:folder | Should -BeTrue
        @(Get-ChildItem -LiteralPath $script:folder -Recurse -Force -File).Count | Should -Be 0

        $out = Invoke-Removal -Path $script:folder -Recurse $true
        $out[-2] | Should -Be "  $($script:folder) REMOVED (with takeown)"
        $out[-1] | Should -Be 'failures 0'
        Test-Path -LiteralPath $script:folder | Should -BeFalse
    }

    It 'fails when a file in the held folder is held too and stays' {
        $handle = Open-Folder -Path $script:folder
        try {
            $open = [System.IO.File]::Open($script:file, 'Open', 'Read', 'Read')
            try { $out = Invoke-Removal -Path $script:folder -Recurse $true } finally { $open.Dispose() }
        } finally { $handle.Dispose() }
        $out[-2] | Should -BeLike "  $($script:folder) takeown-remove FAILED: *"
        $out[-1] | Should -Be 'failures 1'
        Test-Path -LiteralPath $script:file | Should -BeTrue
    }

    It 'fails for a single file that is held' {
        $open = [System.IO.File]::Open($script:file, 'Open', 'Read', 'Read')
        try { $out = Invoke-Removal -Path $script:file -Recurse $false } finally { $open.Dispose() }
        $out[-2] | Should -BeLike "  $($script:file) takeown-remove FAILED: *"
        $out[-1] | Should -Be 'failures 1'
        Test-Path -LiteralPath $script:file | Should -BeTrue
    }
}

Describe 'The build under Windows PowerShell 5.1: removing one scheduled task from the image' {
    It 'deletes a task file, and of a folder link in its place only the link: nothing behind it changes' {
        # Remove-Item without -Recurse asks a question at a folder link in 5.1 (CI run 51747412401), and fails when
        # nobody can answer. So the link goes first, by itself.
        $image   = Join-Path $script:work 'image'
        $tasks   = Join-Path $image 'Windows\System32\Tasks'
        $outside = Join-Path $script:work 'outside'
        New-Item -ItemType Directory -Force -Path $tasks, (Join-Path $outside 'sub') | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $outside 'mine.txt'), 'host data')
        [System.IO.File]::WriteAllText((Join-Path $outside 'sub\deep.txt'), 'more host data')
        [System.IO.File]::WriteAllText((Join-Path $tasks 'plain'), 'a task')
        New-Item -ItemType Junction -Path (Join-Path $tasks 'link') -Target $outside | Out-Null
        $list = {
            Get-ChildItem -LiteralPath $outside -Recurse -Force | ForEach-Object {
                $_.FullName.Substring($outside.Length) + $(if (-not $_.PSIsContainer) { ' ' + [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($_.FullName)) })
            } | Sort-Object
        }
        $before = @(& $list)
        $before.Count | Should -Be 3

        $out = Invoke-PS51 -Text @"
Import-Module '$($script:repoRoot)\src\Tiny11.Actions.ScheduledTask.psm1' -DisableNameChecking
"version `$(`$PSVersionTable.PSVersion.Major)"
foreach (`$name in 'plain', 'link') {
    `$at = Join-Path '$tasks' `$name
    "`$name before: `$([bool](Get-Item -LiteralPath `$at -Force -ErrorAction SilentlyContinue)) `$((Get-Item -LiteralPath `$at -Force).LinkType)"
    `$global:Error.Clear()
    try { `$said = @(Invoke-ScheduledTaskAction -Action @{ op = 'remove'; path = `$name; recurse = `$false } -ScratchDir '$image' 3>&1) -join ' ' }
    catch { `$said = "THROWN by `$(`$_.InvocationInfo.MyCommand): `$_" }
    `$bad = `$global:Error -join ' / '
    "`$name after: `$([bool](Get-Item -LiteralPath `$at -Force -ErrorAction SilentlyContinue))"
    "`$name said: `$said | errors: `$bad" -replace '\s+', ' '
}
"@
        Write-Host "A folder link in the place of a task file, under 5.1:`n  $($out -join "`n  ")"
        @(& $list) | Should -Be $before -Because "nothing behind the link may change; 5.1 said: $($out -join '; ')"
        $out[0..2] | Should -Be @('version 5', 'plain before: True ', 'plain after: False')     # the same call does delete
        $out[4]    | Should -Be 'link before: True Junction'
        $out[5]    | Should -Be 'link after: False' -Because "5.1 said: $($out -join '; ')"
        $out[6]    | Should -Not -Match 'THROWN|could not be removed'
    }
}

Describe 'SetupComplete.cmd under the real cmd.exe' {
    BeforeEach {
        $script:dir = Join-Path $script:work ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:dir -Force | Out-Null
        $script:setup = Join-Path $script:dir 'SetupComplete.cmd'
        # Our opening and our call of the image's own script, with a harmless body between them.
        $script:text = (New-Tiny11SetupCompleteOpening) + "`nset TINY11_LOG=%~dp0log.txt`n" + (New-Tiny11ImageSetupCompleteCall) +
            "`necho ours ran>> `"%~dp0ran.txt`"`ndel /F /Q `"%~f0`"`n"
        function Write-Cmd { param($Path, $Text) [System.IO.File]::WriteAllText($Path, (($Text -split "`r?`n") -join "`r`n"), [System.Text.Encoding]::ASCII) }
        Write-Cmd -Path $script:setup -Text $script:text
    }

    It 'runs the body once, deletes itself and leaves no lock file' {
        & $script:cmdExe /d /c $script:setup 2>&1 | Out-Null
        @(Get-Content -LiteralPath (Join-Path $script:dir 'ran.txt')).Count | Should -Be 1
        Test-Path -LiteralPath $script:setup | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:dir 'tiny11-setup.lock') | Should -BeFalse
    }

    It 'runs the image''s own script first, even one that ends with a bare exit' {
        Write-Cmd -Path (Join-Path $script:dir 'SetupComplete.orig.cmd') -Text "@echo off`necho vendor ran>> `"%~dp0ran.txt`"`nexit 7`n"
        & $script:cmdExe /d /c $script:setup 2>&1 | Out-Null
        @(Get-Content -LiteralPath (Join-Path $script:dir 'ran.txt')) | Should -Be @('vendor ran', 'ours ran')
    }

    It 'does not run while another copy holds the lock' {
        # The same share mode cmd.exe uses for a redirection: others may read, not write.
        $lock = [System.IO.File]::Open((Join-Path $script:dir 'tiny11-setup.lock'), 'Create', 'Write', 'Read')
        try { & $script:cmdExe /d /c $script:setup 2>&1 | Out-Null } finally { $lock.Dispose() }
        Test-Path -LiteralPath (Join-Path $script:dir 'ran.txt') | Should -BeFalse
        Test-Path -LiteralPath $script:setup | Should -BeTrue
    }

    It 'the first sign-in command runs our file and ignores a missing or foreign one' {
        # The real command names %SystemRoot%\Setup\Scripts; a fake SystemRoot points it here.
        $scripts = Join-Path $script:dir 'Setup\Scripts'
        New-Item -ItemType Directory -Path $scripts -Force | Out-Null
        $line = (Get-Tiny11FirstLogonCommandLine).Replace('%SystemRoot%', $script:dir)
        $line | Should -Match '^cmd\.exe /d /c '
        function Invoke-FirstLogon {
            # The exact command line, handed over whole, as Windows does it.
            $start = [System.Diagnostics.ProcessStartInfo]::new($script:cmdExe, $line.Substring('cmd.exe '.Length))
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $process = [System.Diagnostics.Process]::Start($start)
            $process.WaitForExit()
        }

        Invoke-FirstLogon                                   # no SetupComplete.cmd: nothing happens
        Write-Cmd -Path (Join-Path $scripts 'SetupComplete.cmd') -Text "@echo vendor ran>> `"%~dp0ran.txt`"`n"
        Invoke-FirstLogon                                   # not ours: not run
        Test-Path -LiteralPath (Join-Path $scripts 'ran.txt') | Should -BeFalse

        Write-Cmd -Path (Join-Path $scripts 'SetupComplete.cmd') -Text $script:text
        Invoke-FirstLogon                                   # ours: runs, and deletes itself
        Invoke-FirstLogon                                   # gone: nothing happens
        @(Get-Content -LiteralPath (Join-Path $scripts 'ran.txt')).Count | Should -Be 1
    }
}
