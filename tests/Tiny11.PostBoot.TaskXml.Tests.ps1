Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.PostBoot.psm1') -Force -DisableNameChecking
    $script:xml = New-Tiny11PostBootTaskXml
    $script:doc = [xml]$script:xml
    $ns = New-Object System.Xml.XmlNamespaceManager $script:doc.NameTable
    $ns.AddNamespace('t','http://schemas.microsoft.com/windows/2004/02/mit/task')
    $script:ns = $ns
}

Describe 'New-Tiny11PostBootTaskXml' {
    It 'parses as XML' { $script:doc | Should -Not -BeNullOrEmpty }

    It 'task URI is \tiny11options\Post-Boot Cleanup (A11 W2 explicit decision)' {
        # The audit raised \Microsoft\tiny11options\... as an alternative. We
        # deliberately kept the top-level vendor-tree form. If you want to
        # change it, update New-Tiny11PostBootTaskXml AND the schtasks /tn
        # arg in New-Tiny11PostBootSetupCompleteScript -- they must match.
        $script:doc.SelectSingleNode('//t:URI', $script:ns).InnerText | Should -Be '\tiny11options\Post-Boot Cleanup'
    }
    It 'URI and schtasks /tn arg in SetupComplete.cmd stay in lockstep (A11 W2 regression guard)' {
        # The Worker SetupComplete.cmd registers the task via schtasks /create
        # /xml ... /tn "<path>". The /tn arg must match the XML <URI> exactly,
        # minus the leading backslash. If either drifts, the task XML embeds
        # one path while schtasks registers under another.
        $setupCmdSrc = New-Tiny11PostBootSetupCompleteScript
        $setupCmdSrc | Should -Match 'schtasks /create /xml [^\r\n]*?/tn "tiny11options\\Post-Boot Cleanup"'
    }

    It 'has exactly 4 triggers: BootTrigger, LogonTrigger, CalendarTrigger, EventTrigger' {
        @($script:doc.SelectNodes('//t:Triggers/*', $script:ns)).Count | Should -Be 4
        $script:doc.SelectSingleNode('//t:LogonTrigger', $script:ns)    | Should -Not -BeNullOrEmpty
        $script:doc.SelectSingleNode('//t:BootTrigger', $script:ns)     | Should -Not -BeNullOrEmpty
        $script:doc.SelectSingleNode('//t:CalendarTrigger', $script:ns) | Should -Not -BeNullOrEmpty
        $script:doc.SelectSingleNode('//t:EventTrigger', $script:ns)    | Should -Not -BeNullOrEmpty
    }

    It 'BootTrigger delay is PT10M' {
        $script:doc.SelectSingleNode('//t:BootTrigger/t:Delay', $script:ns).InnerText | Should -Be 'PT10M'
    }

    It 'LogonTrigger fires for every user, 1 minute after sign-in (PB-9)' {
        # A signed-out user's hive is not loaded, so only a run while they are signed in can correct it.
        $logon = $script:doc.SelectSingleNode('//t:LogonTrigger', $script:ns)
        $logon.SelectSingleNode('t:Enabled', $script:ns).InnerText | Should -Be 'true'
        $logon.SelectSingleNode('t:Delay', $script:ns).InnerText   | Should -Be 'PT1M'
        $logon.SelectSingleNode('t:UserId', $script:ns)            | Should -BeNullOrEmpty
    }

    It 'CalendarTrigger runs daily at 03:00' {
        $script:doc.SelectSingleNode('//t:CalendarTrigger/t:StartBoundary', $script:ns).InnerText | Should -Match '^.*T03:00:00$'
        $script:doc.SelectSingleNode('//t:CalendarTrigger/t:ScheduleByDay/t:DaysInterval', $script:ns).InnerText | Should -Be '1'
    }

    It 'EventTrigger subscribes to WindowsUpdateClient EventID 19' {
        $sub = $script:doc.SelectSingleNode('//t:EventTrigger/t:Subscription', $script:ns).InnerText
        $sub | Should -Match 'Microsoft-Windows-WindowsUpdateClient/Operational'
        $sub | Should -Match 'EventID=19'
    }

    It 'EventTrigger listens on the System log and on the Operational log (PB-2)' {
        # Sources disagree on where event 19 is written. The System log is shared by every
        # component, so that half also names the provider.
        $query = [xml]$script:doc.SelectSingleNode('//t:EventTrigger/t:Subscription', $script:ns).InnerText
        $selects = @($query.SelectNodes('/QueryList/Query/Select'))
        $selects.Count | Should -Be 2
        ($selects | Where-Object { $_.Path -eq 'System' }).InnerText |
            Should -Be "*[System[Provider[@Name='Microsoft-Windows-WindowsUpdateClient'] and (EventID=19)]]"
        ($selects | Where-Object { $_.Path -eq 'Microsoft-Windows-WindowsUpdateClient/Operational' }).InnerText |
            Should -Be '*[System[(EventID=19)]]'
    }

    It 'principal is SYSTEM with HighestAvailable' {
        $script:doc.SelectSingleNode('//t:Principal/t:UserId',   $script:ns).InnerText | Should -Be 'S-1-5-18'
        $script:doc.SelectSingleNode('//t:Principal/t:RunLevel', $script:ns).InnerText | Should -Be 'HighestAvailable'
    }

    It 'ExecutionTimeLimit is PT30M' {
        $script:doc.SelectSingleNode('//t:Settings/t:ExecutionTimeLimit', $script:ns).InnerText | Should -Be 'PT30M'
    }

    It 'Action invokes powershell.exe with absolute path to tiny11-cleanup.ps1' {
        $script:doc.SelectSingleNode('//t:Actions/t:Exec/t:Command', $script:ns).InnerText | Should -Be 'powershell.exe'
        $script:doc.SelectSingleNode('//t:Actions/t:Exec/t:Arguments', $script:ns).InnerText | Should -Match 'C:\\Windows\\Setup\\Scripts\\tiny11-cleanup\.ps1'
    }

    It 'RestartOnFailure retries 3 times at PT1M intervals (A5 W1 regression guard)' {
        # If the task fails at boot (locked files, transient resource issue) it
        # should retry rather than wait until the next trigger fires.
        $rof = $script:doc.SelectSingleNode('//t:Settings/t:RestartOnFailure', $script:ns)
        $rof | Should -Not -BeNullOrEmpty
        $rof.Interval | Should -Be 'PT1M'
        $rof.Count    | Should -Be '3'
    }
}
