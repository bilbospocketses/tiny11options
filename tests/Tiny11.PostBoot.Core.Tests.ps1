Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The post-boot half of the Core build: the first-boot script, the "Keep WU Disabled" task and the
# small answer file that starts the script on PCs where Windows skips SetupComplete.cmd.

BeforeAll {
    Import-Module (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'src') 'Tiny11.Core.psm1') -Force -DisableNameChecking
}

Describe 'Core SetupComplete.cmd' {
    It 'opens with the same single-run guard as the Standard one, with and without the cleanup task' {
        $opening = (New-Tiny11SetupCompleteOpening).Replace("`r`n", "`n")
        (New-Tiny11CorePostBootCleanupScript).Replace("`r`n", "`n").StartsWith($opening) | Should -BeTrue
        (New-Tiny11CorePostBootCleanupScript -IncludePostBootCleanupRegistration).Replace("`r`n", "`n").StartsWith($opening) | Should -BeTrue
    }

    It 'runs the image''s own SetupComplete.cmd before anything of ours' {
        $cmd = New-Tiny11CorePostBootCleanupScript
        $own = $cmd.IndexOf('cmd.exe /d /c ""%~dp0SetupComplete.orig.cmd""')
        $own | Should -BeGreaterThan -1
        $own | Should -BeLessThan $cmd.IndexOf('dism /online')
    }

    It 'is pure ASCII' {
        @((New-Tiny11CorePostBootCleanupScript).ToCharArray() | Where-Object { [int]$_ -gt 127 }).Count | Should -Be 0
    }
}

Describe 'Install-Tiny11CorePostBootCleanup' {
    BeforeEach {
        $script:mount = Join-Path ([System.IO.Path]::GetTempPath()) "core-unattend-$([guid]::NewGuid())"
        $script:scripts = Join-Path $script:mount 'Windows\Setup\Scripts'
        $script:answer  = Join-Path $script:mount 'Windows\Panther\unattend.xml'
        New-Item -ItemType Directory -Path $script:scripts -Force | Out-Null
    }
    AfterEach { Remove-Item -LiteralPath $script:mount -Recurse -Force -ErrorAction SilentlyContinue }

    It 'writes the first sign-in answer file, as UTF-8 with CRLF' {
        Install-Tiny11CorePostBootCleanup -MountDir $script:mount
        $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $script:answer).ProviderPath)
        $text.Replace("`r`n", "`n") | Should -Be (New-Tiny11FirstLogonUnattendXml).Replace("`r`n", "`n")
        $text | Should -Match "`r`n"
        ([xml]$text).DocumentElement.LocalName | Should -Be 'unattend'
    }

    It 'replaces its own answer file on a second build' {
        New-Item -ItemType Directory -Path (Split-Path -Parent $script:answer) -Force | Out-Null
        Set-Content -LiteralPath $script:answer -Value '<!-- [tiny11options] older -->'
        Install-Tiny11CorePostBootCleanup -MountDir $script:mount -WarningVariable warns -WarningAction SilentlyContinue
        Get-Content -LiteralPath $script:answer -Raw | Should -Match 'FirstLogonCommands'
        $warns.Count | Should -Be 0
    }

    It 'leaves an answer file the source image brought alone, and says so' {
        New-Item -ItemType Directory -Path (Split-Path -Parent $script:answer) -Force | Out-Null
        Set-Content -LiteralPath $script:answer -Value '<unattend>vendor</unattend>'
        Install-Tiny11CorePostBootCleanup -MountDir $script:mount -WarningVariable warns -WarningAction SilentlyContinue
        Get-Content -LiteralPath $script:answer | Should -Be '<unattend>vendor</unattend>'
        ($warns -join "`n") | Should -Match 'unattend\.xml'
    }

    It 'keeps a SetupComplete.cmd the source image brought as SetupComplete.orig.cmd' {
        Set-Content -LiteralPath (Join-Path $script:scripts 'SetupComplete.cmd') -Value 'echo vendor setup'
        1..2 | ForEach-Object { Install-Tiny11CorePostBootCleanup -MountDir $script:mount }
        Get-Content -LiteralPath (Join-Path $script:scripts 'SetupComplete.orig.cmd') | Should -Be 'echo vendor setup'
        Get-Content -LiteralPath (Join-Path $script:scripts 'SetupComplete.cmd') -Raw | Should -Match 'Keep WU Disabled'
    }
}

Describe 'Keep WU Disabled task' {
    It 'listens for event 19 on the System log and on the Operational log (PB-2)' {
        $doc = [xml](New-Tiny11CoreWuEnforceTaskXml)
        $ns = New-Object System.Xml.XmlNamespaceManager $doc.NameTable
        $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
        $wu = @($doc.SelectNodes('//t:EventTrigger/t:Subscription', $ns) | Where-Object { $_.InnerText -match 'EventID=19' })
        $wu.Count | Should -Be 1
        $selects = @(([xml]$wu[0].InnerText).SelectNodes('/QueryList/Query/Select'))
        @($selects | ForEach-Object { $_.Path }) | Should -Be @('System', 'Microsoft-Windows-WindowsUpdateClient/Operational')
        $selects[0].InnerText | Should -Be "*[System[Provider[@Name='Microsoft-Windows-WindowsUpdateClient'] and (EventID=19)]]"
        $selects[1].InnerText | Should -Be '*[System[(EventID=19)]]'
    }
}

Describe 'tiny11-wu-enforce.ps1, run in its own process' {
    BeforeAll {
        # Registry, services, processes and the Task Scheduler are stand-ins; the log and the files
        # under System32\Tasks are real. $env:T11_START is the Start value the fake services report.
        # The registered tasks are the lines of tasks.txt, so they last from one run to the next;
        # folders.txt names task folders that have a key without a task, names.txt tasks whose
        # definition is gone. $env:T11_TASKS makes the Task Scheduler or the registry misbehave.
        # calls.txt gets a line for every call to the Task Scheduler.
        $script:standIns = @'
$tree = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\'
$definitions = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tasks\'
function Read-Fake { param($File) @(Microsoft.PowerShell.Management\Get-Content -LiteralPath "$env:SystemRoot/$File" -ErrorAction SilentlyContinue) }
function New-FakeError { param($Text, $Category) [System.Management.Automation.ErrorRecord]::new([System.Exception]::new($Text), 'fake', $Category, $null) }
function Test-Path {
    param($LiteralPath)
    if ($LiteralPath.StartsWith($tree)) {
        $folder = $LiteralPath.Substring($tree.Length)
        return [bool]@(@(Read-Fake folders.txt) + @(Read-Fake tasks.txt) + @(Read-Fake names.txt) | Where-Object { $_ -eq $folder -or $_.StartsWith("$folder\") }).Count
    }
    if ($LiteralPath.StartsWith($definitions)) {
        # As the real one: yes for a key it may not read (the last Describe shows it on Windows).
        if ($env:T11_TASKS -eq 'definition-refused') { return $true }
        return $LiteralPath.Substring($definitions.Length) -eq '{0a1b}'
    }
    if ($LiteralPath -like 'HKLM:*') { return $true }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
}
function Get-ChildItem {
    # The keys below a task folder, as the registry has them: a folder has no value Id.
    param($LiteralPath, [switch]$Recurse, $ErrorAction)
    if ($env:T11_TASKS -eq 'registry-error') { throw 'Requested registry access is not allowed.' }
    $folder = $LiteralPath.Substring($tree.Length)
    $ids = [ordered]@{ 'folders.txt' = $null; 'tasks.txt' = '{0a1b}'; 'names.txt' = '{2c3d}' }
    foreach ($kind in $ids.Keys) {
        foreach ($path in Read-Fake $kind) {
            if (-not $path.StartsWith("$folder\")) { continue }
            $key = [pscustomobject]@{ Name = 'HKEY_LOCAL_MACHINE' + $tree.Substring(5) + $path; Id = $ids[$kind] }
            $key | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($Name) $this.$Name } -PassThru
        }
    }
}
function Get-ScheduledTask {
    param($TaskPath, $ErrorAction)
    Microsoft.PowerShell.Management\Add-Content -LiteralPath "$env:SystemRoot/calls.txt" -Value "get $TaskPath"
    if ($env:T11_TASKS -eq 'query-error') { throw (New-FakeError 'The RPC server is unavailable.' 'ConnectionError') }
    $found = @(Read-Fake tasks.txt | Where-Object { "\$_" -like $TaskPath })
    if ($env:T11_TASKS -eq 'unlisted' -or $found.Count -eq 0) { throw (New-FakeError 'No MSFT_ScheduledTask objects found' 'ObjectNotFound') }
    foreach ($path in $found) { $cut = $path.LastIndexOf('\') + 1; [pscustomobject]@{ TaskPath = '\' + $path.Substring(0, $cut); TaskName = $path.Substring($cut) } }
}
function Unregister-ScheduledTask {
    param($TaskPath, $TaskName, [switch]$Confirm, $ErrorAction)
    Microsoft.PowerShell.Management\Add-Content -LiteralPath "$env:SystemRoot/calls.txt" -Value "unregister $TaskPath$TaskName"
    if ($env:T11_TASKS -eq 'refuse') { throw 'Access is denied.' }
    if ($env:T11_TASKS -eq 'no-effect') { return }
    $rest = @(Read-Fake tasks.txt | Where-Object { "\$_" -ne "$TaskPath$TaskName" })
    [System.IO.File]::WriteAllLines("$env:SystemRoot/tasks.txt", [string[]]$rest)
}
function Get-ItemProperty {
    param($LiteralPath, $Name, $ErrorAction)
    if ($Name -eq 'Debugger') { return [pscustomobject]@{ Debugger = 'systray.exe' } }
    $want = if ($LiteralPath -like '*UsoSvc') { 3 } else { 4 }
    [pscustomobject]@{ Start = $(if ($env:T11_START) { [int]$env:T11_START } else { $want }) }
}
function Set-ItemProperty { param($LiteralPath, $Name, $Value, $Type, $ErrorAction) if ($env:T11_DENY) { throw 'Access is denied' } }
function Join-Path { param($Path, $ChildPath) "$Path\$ChildPath" }
function Get-Service { }
function Get-Process { }
'@
        function Invoke-Enforce {
            # -Tasks, -EmptyFolders and -NamesOnly: what the registry holds. -TaskFiles: files under System32\Tasks.
            # -NewLog: the log is moved away before the last run, as its rotation does. -Scheduler: see $env:T11_TASKS above.
            param([string]$Start, [string]$Deny, [int]$Times = 1, [string[]]$Tasks, [string[]]$EmptyFolders, [string[]]$NamesOnly, [string[]]$TaskFiles, [string]$Scheduler, [switch]$NewLog)
            $root = Join-Path ([System.IO.Path]::GetTempPath()) "wu-enforce-$([guid]::NewGuid())"
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $file = Join-Path $root 'run.ps1'
            [System.IO.File]::WriteAllText($file, $script:standIns + "`n" + (New-Tiny11CoreWuEnforceScript), [System.Text.UTF8Encoding]::new($true))
            if ($Tasks)        { [System.IO.File]::WriteAllLines("$root/tasks.txt", $Tasks) }
            if ($EmptyFolders) { [System.IO.File]::WriteAllLines("$root/folders.txt", $EmptyFolders) }
            if ($NamesOnly)    { [System.IO.File]::WriteAllLines("$root/names.txt", $NamesOnly) }
            foreach ($f in $TaskFiles) { New-Item -ItemType File -Force -Path (Join-Path $root "System32/Tasks/$($f.Replace('\', '/'))") -Value '<Task/>' | Out-Null }
            $log = Join-Path $root 'Windows/Logs/tiny11-wu-enforce.log'
            $oldDrive = $env:SystemDrive; $oldRoot = $env:SystemRoot
            try {
                $env:SystemDrive = $root; $env:SystemRoot = $root; $env:T11_START = $Start; $env:T11_DENY = $Deny; $env:T11_TASKS = $Scheduler
                $codes = @()
                $out = 1..$Times | ForEach-Object {
                    if ($NewLog -and $_ -eq $Times) { Move-Item -LiteralPath $log -Destination "$log.1" }
                    & (Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })) -NoProfile -NonInteractive -File $file
                    $codes += $LASTEXITCODE
                }
                [pscustomobject]@{
                    Log       = @(Get-Content -LiteralPath $log)
                    Output    = @($out)
                    ExitCodes = $codes
                    Tasks     = @(Get-Content -LiteralPath "$root/tasks.txt" -ErrorAction SilentlyContinue)
                    Calls     = @(Get-Content -LiteralPath "$root/calls.txt" -ErrorAction SilentlyContinue)
                    TaskFiles = @(Get-ChildItem -LiteralPath "$root/System32/Tasks" -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object Name)
                }
            } finally {
                $env:SystemDrive = $oldDrive; $env:SystemRoot = $oldRoot; $env:T11_START = $null; $env:T11_DENY = $null; $env:T11_TASKS = $null
                Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It 'writes one log line for a run that finds nothing to correct (CORE-16)' {
        # It runs every minute. At one line a run, 5000 lines are about 3.5 days.
        $r = Invoke-Enforce -Times 2
        $r.Log.Count | Should -Be 2
        $r.Log[0] | Should -Match 'tiny11-wu-enforce done: 21 already correct, 0 corrected, 0 failed'
    }

    It 'prints every check, so the first run is complete in tiny11-postboot.log' {
        $r = Invoke-Enforce
        @($r.Output -match 'already|absent').Count | Should -Be 21
    }

    It 'logs each correction' {
        $r = Invoke-Enforce -Start '2'
        @($r.Log -match 'Start CORRECTED: 2 -> ').Count | Should -Be 5
        $r.Log[-1] | Should -Match '16 already correct, 5 corrected, 0 failed'
    }

    It 'logs each failure' {
        $r = Invoke-Enforce -Start '2' -Deny '1'
        @($r.Log -match 'FAILED: Access is denied').Count | Should -Be 5
        $r.Log[-1] | Should -Match '16 already correct, 0 corrected, 5 failed'
    }

    Context 'the scheduled tasks of Windows Update' {
        BeforeAll {
            # One task directly in a folder, one in a folder below it, and one that is none of ours.
            $script:scan  = 'Microsoft\Windows\UpdateOrchestrator\Schedule Scan'
            $script:deep  = 'Microsoft\Windows\UpdateOrchestrator\Sub\Deep Task'
            $script:other = 'Microsoft\Windows\UpdateOrchestratorOther\Keep Me'
        }

        It 'unregisters them through the Task Scheduler, also in folders below, and no others' {
            # Deleting only the files leaves the task registered in TaskCache, and it goes on firing.
            $r = Invoke-Enforce -Tasks $script:scan, $script:deep, $script:other -TaskFiles $script:scan
            $r.Tasks | Should -Be $script:other
            @($r.Log -match 'task \\Microsoft\\Windows\\UpdateOrchestrator\\(Schedule Scan|Sub\\Deep Task) UNREGISTERED').Count | Should -Be 2
            $r.TaskFiles | Should -BeNullOrEmpty
            $r.ExitCodes | Should -Be 0
        }

        It 'does not call the Task Scheduler when no task is registered, and an empty folder key is none' {
            # Get-ScheduledTask loads a module, and this runs every minute. Unregistering the last
            # task of a folder can leave the key of the folder behind.
            $r = Invoke-Enforce -Times 2 -EmptyFolders 'Microsoft\Windows\UpdateOrchestrator', 'Microsoft\Windows\UpdateOrchestrator\Sub', 'Microsoft\Windows\WaaSMedic'
            $r.Calls | Should -BeNullOrEmpty
            $r.Log.Count | Should -Be 2
            $r.Log[1] | Should -Match '21 already correct, 0 corrected, 0 failed'
        }

        It 'is quiet again in the run after it unregistered something' {
            $r = Invoke-Enforce -Times 2 -Tasks $script:scan -EmptyFolders 'Microsoft\Windows\UpdateOrchestrator'
            $r.Calls.Count | Should -Be 2
            $r.Log[-1] | Should -Match '21 already correct, 0 corrected, 0 failed'
        }

        It 'deletes task files that belong to no registered task' {
            $r = Invoke-Enforce -TaskFiles $script:scan
            $r.TaskFiles | Should -BeNullOrEmpty
            $r.Calls | Should -BeNullOrEmpty
            @($r.Log -match 'task-folder Microsoft\\Windows\\UpdateOrchestrator REMOVED').Count | Should -Be 1
        }

        It 'counts a name whose definition is gone as no task, and deletes its file' {
            # A Windows installed from a Core ISO kept three such names. The Task Scheduler does
            # not list them, so each was reported as a failure every minute.
            $r = Invoke-Enforce -Times 2 -NamesOnly $script:scan, 'Microsoft\Windows\WindowsUpdate\sihboot' -TaskFiles $script:scan
            $r.Calls | Should -BeNullOrEmpty
            $r.TaskFiles | Should -BeNullOrEmpty
            $r.Log[-1] | Should -Match '21 already correct, 0 corrected, 0 failed'
            $r.ExitCodes | Should -Be @(0, 0)
        }

        It 'still unregisters a task that stands beside such a name' {
            $r = Invoke-Enforce -Times 2 -Tasks $script:deep -NamesOnly $script:scan
            $r.Tasks | Should -BeNullOrEmpty
            @($r.Log -match 'Sub\\Deep Task UNREGISTERED').Count | Should -Be 1
            $r.Log[-1] | Should -Match '21 already correct, 0 corrected, 0 failed'
            $r.ExitCodes | Should -Be @(0, 0)
        }

        It 'still unregisters a task whose definition it may not read' {
            $r = Invoke-Enforce -Tasks $script:scan -TaskFiles $script:scan -Scheduler 'definition-refused'
            $r.Calls | Should -Be @('get \Microsoft\Windows\UpdateOrchestrator\*', "unregister \$script:scan")
            $r.Tasks | Should -BeNullOrEmpty
            $r.TaskFiles | Should -BeNullOrEmpty
            $r.Log[-1] | Should -Match ', 0 failed'
            $r.ExitCodes | Should -Be 0
        }

        It 'counts a task as failed that <Name>, and leaves its file' -ForEach @(
            @{ Name = 'the Task Scheduler refuses to unregister'; Scheduler = 'refuse'; Text = 'unregister FAILED: Access is denied' }
            @{ Name = 'is still registered after it was unregistered'; Scheduler = 'no-effect'; Text = 'is still registered' }
            @{ Name = 'is registered but not listed'; Scheduler = 'unlisted'; Text = 'is still registered.*No MSFT_ScheduledTask objects found' }
            @{ Name = 'cannot be queried'; Scheduler = 'query-error'; Text = 'FAILED: The RPC server is unavailable' }
            @{ Name = 'cannot be read from the registry'; Scheduler = 'registry-error'; Text = 'FAILED: Requested registry access is not allowed' }
        ) {
            $r = Invoke-Enforce -Tasks $script:scan -TaskFiles $script:scan -Scheduler $Scheduler
            @($r.Log -match $Text).Count | Should -Be 1
            $r.Log -match 'absent' | Should -BeNullOrEmpty
            $r.Log[-1] | Should -Match ', 1 failed'
            $r.TaskFiles | Should -Be 'Schedule Scan'
            $r.ExitCodes | Should -Be 1
        }
    }

    Context 'a failure that comes back every minute' {
        It 'is written once, and then only counted' {
            $r = Invoke-Enforce -Times 3 -Tasks 'Microsoft\Windows\WaaSMedic\PerformRemediation' -Scheduler 'refuse'
            @($r.Log -match 'unregister FAILED').Count | Should -Be 1
            @($r.Log -match ', 1 failed').Count | Should -Be 3
            $r.Log.Count | Should -Be 5          # heading, failure and count; then one line a run
            $r.Log[-1] | Should -Match '1 failed.*as before'
            $r.ExitCodes | Should -Be @(1, 1, 1)
        }

        It 'is written again in a new log file' {
            # After two rotations the log would only say "1 failed", and nothing would say what.
            $r = Invoke-Enforce -Times 2 -Tasks 'Microsoft\Windows\WaaSMedic\PerformRemediation' -Scheduler 'refuse' -NewLog
            $r.Log.Count | Should -Be 3
            @($r.Log -match 'unregister FAILED').Count | Should -Be 1
        }

        It 'does not hide another failure' {
            $r = Invoke-Enforce -Times 2 -Tasks $(1..2 | ForEach-Object { "Microsoft\Windows\WaaSMedic\Task $_" }) -Scheduler 'refuse'
            @($r.Log -match 'Task 1 unregister FAILED').Count | Should -Be 1
            @($r.Log -match 'Task 2 unregister FAILED').Count | Should -Be 1
        }
    }

    It 'ends with 1 when something failed, as the cleanup script does, and with 0 otherwise' {
        (Invoke-Enforce -Start '2' -Deny '1').ExitCodes | Should -Be 1
        (Invoke-Enforce).ExitCodes | Should -Be 0
    }
}

# These two need Windows; on any other system they fail, naming the missing program.
Describe 'The task section of tiny11-wu-enforce.ps1, with Windows PowerShell 5.1 and the real Task Scheduler' {
    It 'relies on Test-Path to say yes for a registry key it may not read' {
        # Only SYSTEM may read this key. That is shown first: "yes" for a readable key says nothing.
        $powershell = Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'
        $powershell | Should -Exist
        $file = Join-Path $TestDrive 'unreadable.ps1'
        Set-Content -LiteralPath $file -Encoding utf8BOM -Value @'
$key = 'HKLM:\SAM\SAM\Domains'
try { $null = Get-ChildItem -LiteralPath $key -ErrorAction Stop; 'reading: allowed' }
catch [System.Security.SecurityException], [System.UnauthorizedAccessException] { 'reading: refused' }
catch { "reading: $($_.Exception.GetType().FullName): $($_.Exception.Message)" }
"Test-Path: $(Test-Path -LiteralPath $key)"
'@
        & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file | Should -Be @('reading: refused', 'Test-Path: True')
    }

    It 'unregisters a task in a folder below, and finds nothing to do in the next run' {
        $powershell = Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'
        $powershell | Should -Exist
        # The section as it is, for a throwaway folder in place of the three of Windows.
        $folder = "tiny11-test-$([guid]::NewGuid())"
        $whole = (New-Tiny11CoreWuEnforceScript).Replace("`r`n", "`n")
        $from = $whole.IndexOf('# --- 2. Scheduled task folders ---')
        $section = $whole.Substring($from, $whole.IndexOf('# --- 3. IFEO') - $from) -replace '(?s)\$taskFolders = @\(.*?\n\)', "`$taskFolders = @('$folder')"
        $section | Should -Not -Match 'UpdateOrchestrator'
        $file = Join-Path $TestDrive 'section.ps1'
        Set-Content -LiteralPath $file -Encoding utf8BOM -Value @"
`$ErrorActionPreference = 'Continue'
function Write-EnforceOk      { param(`$Message) "OK`$Message" }
function Write-EnforceChange  { param(`$Message) "CHANGE`$Message" }
function Write-EnforceFailure { param(`$Message) "FAILED`$Message" }
try {
    `$null = Register-ScheduledTask -TaskPath '\$folder\Sub\' -TaskName 'Probe' -Action (New-ScheduledTaskAction -Execute 'cmd.exe') -ErrorAction Stop
$section
    '--- again'
$section
    "--- the key of the folder is still there: `$(Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\$folder')"
} finally {
    `$service = New-Object -ComObject Schedule.Service; `$service.Connect()
    try { `$service.GetFolder('\$folder').DeleteFolder('Sub', 0) } catch { }
    try { `$service.GetFolder('\').DeleteFolder('$folder', 0) } catch { }
}
"@
        $said = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { "$_" })
        Write-Host ($said -join "`n")     # also says what Windows leaves behind
        $said[0] | Should -Be "CHANGE  task \$folder\Sub\Probe UNREGISTERED (was registered again)"
        @($said -match '^FAILED') | Should -BeNullOrEmpty
        $again = [array]::IndexOf($said, '--- again')
        $again | Should -BeGreaterThan 0
        $said[$again + 1] | Should -Be "OK  task-folder $folder absent (no-op)"
        $said.Count | Should -Be ($again + 3)
    }
}
