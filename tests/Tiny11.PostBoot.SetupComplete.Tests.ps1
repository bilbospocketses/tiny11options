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
