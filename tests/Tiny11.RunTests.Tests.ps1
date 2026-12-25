Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# CI-01: the runner must not call a run green when a test did not actually run. Each case copies the
# real runner into a throwaway folder next to one small test file and checks its exit code.

BeforeAll {
    $script:sandbox = Join-Path ([System.IO.Path]::GetTempPath()) "t11-runner-$([guid]::NewGuid())"
    $script:pwsh = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })

    function Invoke-Runner {
        param([string]$Body, [string[]]$Arguments = @())
        $dir = Join-Path $script:sandbox ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Run-Tests.ps1'), (Join-Path $PSScriptRoot 'Tiny11.PesterConfig.ps1') -Destination $dir
        Set-Content -LiteralPath (Join-Path $dir 'Sample.Tests.ps1') -Value "Describe 'sample' {`n$Body`n}"
        $output = & $script:pwsh -NoProfile -NonInteractive -File (Join-Path $dir 'Run-Tests.ps1') @Arguments 2>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
    $script:pass = "It 'passes' { 1 | Should -Be 1 }"
}
AfterAll { Remove-Item -LiteralPath $script:sandbox -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Run-Tests.ps1 exit code' {
    It 'is 0 when every test passed' {
        (Invoke-Runner -Body $script:pass).ExitCode | Should -Be 0
    }

    It 'is 1 and names the test when one was <Name>' -ForEach @(
        @{ Name = 'skipped';      Body = "It 'odd one' -Skip { }" }
        @{ Name = 'inconclusive'; Body = "It 'odd one' { Set-ItResult -Inconclusive -Because 'x' }" }
        @{ Name = 'failed';       Body = "It 'odd one' { 1 | Should -Be 2 }" }
    ) {
        $r = Invoke-Runner -Body "$script:pass`n$Body"
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match "(?m)^NOT PASSED \($Name\): sample\.odd one"
    }

    It 'lets a tag filter leave tests out' {
        $body = "$script:pass`nIt 'slow one' -Tag 'Slow' { throw 'must not run' }"
        (Invoke-Runner -Body $body -Arguments '-ExcludeTag', 'Slow').ExitCode | Should -Be 0
    }

    Context 'with a tag filter' {
        BeforeAll {
            # The filter leaves out what lies outside the chosen set, whatever state it is in.
            $script:filters = @{
                '-Tag'        = @{ Chosen = "-Tag 'Slow'"; Other = '' }
                '-ExcludeTag' = @{ Chosen = ''; Other = "-Tag 'Slow'" }
            }
            function Get-FilterBody {
                param([string]$Filter, [string]$OddOne = '')
                $chosen = $script:filters[$Filter].Chosen
                $other  = $script:filters[$Filter].Other
                "It 'chosen and passing' $chosen { 1 | Should -Be 1 }"
                "It 'left out and skipped' $other -Skip { }"
                "It 'left out and inconclusive' $other { Set-ItResult -Inconclusive -Because 'x' }"
                "It 'left out and failing' $other { throw 'must not run' }"
                $OddOne -replace 'TAGS', $chosen
            }
        }

        It 'is 0 with <Filter> when every chosen test passed' -ForEach @(@{ Filter = '-Tag' }, @{ Filter = '-ExcludeTag' }) {
            $r = Invoke-Runner -Body ((Get-FilterBody -Filter $Filter) -join "`n") -Arguments $Filter, 'Slow'
            $r.Output   | Should -Match '1 passed, 0 failed, 0 skipped'
            $r.Output   | Should -Not -Match 'NOT PASSED'
            $r.ExitCode | Should -Be 0
        }

        It 'is 1 with <Filter> and names a chosen test that was <State>' -ForEach @(
            @{ Filter = '-Tag';        State = 'skipped';      OddOne = "It 'odd one' TAGS -Skip { }" }
            @{ Filter = '-Tag';        State = 'inconclusive'; OddOne = "It 'odd one' TAGS { Set-ItResult -Inconclusive -Because 'x' }" }
            @{ Filter = '-ExcludeTag'; State = 'skipped';      OddOne = "It 'odd one' TAGS -Skip { }" }
            @{ Filter = '-ExcludeTag'; State = 'inconclusive'; OddOne = "It 'odd one' TAGS { Set-ItResult -Inconclusive -Because 'x' }" }
        ) {
            $r = Invoke-Runner -Body ((Get-FilterBody -Filter $Filter -OddOne $OddOne) -join "`n") -Arguments $Filter, 'Slow'
            $r.ExitCode | Should -Be 1
            @([regex]::Matches($r.Output, '(?m)^NOT PASSED .*?\r?$') | ForEach-Object { $_.Value.Trim() }) | Should -Be "NOT PASSED ($State): sample.odd one"
        }
    }
}

Describe 'Test discovery (CI-02)' {
    It 'every test file has the .Tests.ps1 ending Pester looks for' {
        # Tiny11.Worker.PostBootImport.IntegrationTests.ps1 did not, so it never ran.
        $missed = @(Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -Filter '*Tests.ps1' |
            Where-Object { $_.Name -notlike '*.Tests.ps1' -and $_.Name -ne 'Run-Tests.ps1' } | ForEach-Object Name)
        $missed | Should -BeNullOrEmpty
    }

    It 'every file that holds a Describe block is a .Tests.ps1 file' {
        $missed = @(Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -Filter '*.ps1' |
            Where-Object { $_.Name -notlike '*.Tests.ps1' -and (Select-String -LiteralPath $_.FullName -Pattern '^\s*Describe\s' -Quiet) } |
            ForEach-Object Name)
        $missed | Should -BeNullOrEmpty
    }
}
