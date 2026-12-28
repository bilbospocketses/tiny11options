Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.PostBoot.psm1') -Force -DisableNameChecking
}

Describe 'New-Tiny11PostBootSetupCompleteScript' {
    BeforeAll { $script:cmd = New-Tiny11PostBootSetupCompleteScript }

    It 'is non-empty'                                  { $script:cmd | Should -Not -BeNullOrEmpty }
    It 'logs to tiny11-cleanup-setup.log'              { $script:cmd | Should -Match 'tiny11-cleanup-setup\.log' }
    It 'registers Post-Boot Cleanup task via schtasks' {
        $script:cmd | Should -Match 'schtasks /create /xml'
        $script:cmd | Should -Match '/tn "tiny11options\\Post-Boot Cleanup"'
    }
    It 'runs tiny11-cleanup.ps1 once immediately' {
        $script:cmd | Should -Match 'powershell\.exe.*tiny11-cleanup\.ps1'
    }
    It 'self-deletes via del /F /Q "%~f0"' {
        $script:cmd | Should -Match 'del /F /Q "%~f0"'
    }
    It 'starts with the shared opening that lets only one copy run at a time' {
        $script:cmd | Should -Match '^@echo off'
        $script:cmd.Replace("`r`n", "`n").StartsWith((New-Tiny11SetupCompleteOpening).Replace("`r`n", "`n")) | Should -BeTrue
        New-Tiny11SetupCompleteOpening | Should -Match '9>"%~dp0tiny11-setup\.lock" call "%~f0" locked'
    }
    It 'runs the image''s own SetupComplete.cmd before anything of ours' {
        $own = $script:cmd.IndexOf('cmd.exe /d /c ""%~dp0SetupComplete.orig.cmd""')
        $own | Should -BeGreaterThan -1
        $own | Should -BeLessThan $script:cmd.IndexOf('schtasks /create')
    }
    It 'is pure ASCII' {
        ($script:cmd.ToCharArray() | Where-Object { [int]$_ -gt 127 }).Count | Should -Be 0
    }
}

Describe 'Every start of PowerShell in the installed Windows' {
    It 'has -NonInteractive before -File: nobody can answer a question there' {
        # They run hidden, most of them as SYSTEM. Remove-Item without -Recurse, for one, asks before it deletes a folder
        # that is not empty, also with -Force, and Windows Setup would wait for SetupComplete.cmd for good.
        $root = Split-Path -Parent $PSScriptRoot
        # Left out: the check of the PC that builds, in Tiny11.Hives.psm1, whose code and messages name PowerShell but
        # start none. Only the bodies of these functions, and each has to be there: any other start in that file counts.
        $functions = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'src/Tiny11.Hives.psm1'), [ref]$null, [ref]$null).FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
        $leftOut = @(foreach ($name in 'Test-PwshFromPwsh', 'Assert-Tiny11NotPwshFromPwsh', 'Assert-Tiny11BuildSession') {
            $found = @($functions | Where-Object { $_.Name -eq $name })
            $found.Count | Should -Be 1 -Because "the function $name is left out here; when it is gone or renamed, change this list too"
            $found[0].Body.Extent.StartLineNumber..$found[0].Body.Extent.EndLineNumber
        })
        $starts = @(foreach ($file in @(Get-ChildItem -Path (Join-Path $root 'src/*.psm1')) + (Get-Item (Join-Path $root 'autounattend.template.xml'))) {
            $number = 0
            foreach ($line in Get-Content -LiteralPath $file.FullName) {
                $number++
                if ($file.Name -eq 'Tiny11.Hives.psm1' -and $number -in $leftOut) { continue }
                if ($line -match '^\s*(#|::)' -or $line -match '<Command>') { continue }
                if ($line -match '\b(powershell|pwsh)\b|<Arguments>|-WindowStyle') { [pscustomobject]@{ At = "$($file.Name):$number"; Text = $line.Trim() } }
            }
        })
        $starts.Count | Should -BeGreaterOrEqual 5     # two scheduled tasks, three lines in the two SetupComplete.cmd
        $bad = @($starts | Where-Object { $_.Text -notmatch ' -NonInteractive .*-File ' } | ForEach-Object { "$($_.At): $($_.Text)" })
        $bad -join "`n" | Should -BeNullOrEmpty
    }
}
