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
        # Registry, services and processes are stand-ins; the log file is real. $env:T11_START is
        # the Start value the fake services report.
        $script:standIns = @'
function Test-Path { param($LiteralPath) if ($LiteralPath -like 'HKLM:*') { return $true } Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath }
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
            param([string]$Start, [string]$Deny, [int]$Times = 1)
            $root = Join-Path ([System.IO.Path]::GetTempPath()) "wu-enforce-$([guid]::NewGuid())"
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $file = Join-Path $root 'run.ps1'
            [System.IO.File]::WriteAllText($file, $script:standIns + "`n" + (New-Tiny11CoreWuEnforceScript), [System.Text.UTF8Encoding]::new($true))
            $oldDrive = $env:SystemDrive; $oldRoot = $env:SystemRoot
            try {
                $env:SystemDrive = $root; $env:SystemRoot = $root; $env:T11_START = $Start; $env:T11_DENY = $Deny
                $out = 1..$Times | ForEach-Object { & (Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })) -NoProfile -NonInteractive -File $file }
                [pscustomobject]@{ Log = @(Get-Content -LiteralPath (Join-Path $root 'Windows/Logs/tiny11-wu-enforce.log')); Output = @($out) }
            } finally {
                $env:SystemDrive = $oldDrive; $env:SystemRoot = $oldRoot; $env:T11_START = $null; $env:T11_DENY = $null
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
}
