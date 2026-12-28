Set-StrictMode -Version Latest

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $script:scripts  = Join-Path (Join-Path $script:repoRoot '.github') 'scripts'
    $workflows       = Join-Path (Join-Path $script:repoRoot '.github') 'workflows'
    $script:csproj   = Join-Path (Join-Path $script:repoRoot 'launcher') 'tiny11options.Launcher.csproj'
    $script:workflowPath = Join-Path $workflows 'release.yml'
    $script:content      = Get-Content $script:workflowPath -Raw
    $script:ci           = Get-Content (Join-Path $workflows 'ci.yml') -Raw
    $script:autoMerge    = Get-Content (Join-Path $workflows 'dependabot-auto-merge.yml') -Raw
    $script:scorecard    = Get-Content (Join-Path $workflows 'scorecard.yml') -Raw

    # Split on top-level "- name:" markers to get one entry per step. The first piece is the header.
    $script:steps = @([regex]::Split($script:content, "(?m)^      - name: ") | Select-Object -Skip 1)
    function Get-Step { param([string]$Name) @($script:steps | Where-Object { $_.StartsWith($Name) }) }
    function Get-StepIndex { param([string]$Name) $script:content.IndexOf("- name: $Name") }

    $script:pwsh = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
    $script:work = Join-Path ([System.IO.Path]::GetTempPath()) "t11-release-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $script:work -Force | Out-Null
    function Invoke-ReleaseScript {
        param([string]$Name, [string[]]$Arguments)
        $output = & $script:pwsh -NoProfile -NonInteractive -File (Join-Path $script:scripts $Name) @Arguments 2>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
}
AfterAll { Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue }

Describe "release.yml conditional-signing guard" {
    # Signing stays off until the Azure account is ready. Every step that needs it MUST be gated on
    # `if: env.AZURE_TENANT_ID != ''`, so unsigned releases keep shipping without the workflow
    # failing. An edit that drops a guard would silently tie releases to the signing secrets.

    It "release.yml exists" {
        Test-Path $script:workflowPath | Should -BeTrue
    }

    It "exposes AZURE_TENANT_ID at job-level env (so step `if:` guards can read it)" {
        $script:content | Should -Match '(?ms)^    env:.*?AZURE_TENANT_ID: \$\{\{ secrets\.AZURE_TENANT_ID \}\}'
    }

    It "both Trusted Signing steps carry the `if: env.AZURE_TENANT_ID != ''` guard" {
        $signSteps = @($script:steps | Where-Object { $_ -match '^[^\n]*Trusted Signing' })
        $signSteps.Count | Should -Be 2
        foreach ($step in $signSteps) {
            $step | Should -Match "if: env\.AZURE_TENANT_ID != ''"
        }
    }

    It "every step that uses a signing setting is one of those two, or the pack step" {
        $using = @($script:steps | Where-Object { $_ -match 'AZURE_CLIENT_ID|TRUSTED_SIGNING_|SIGNING_METADATA|az login' })
        $names = @($using | ForEach-Object { ($_ -split "`r?`n")[0] })
        $names | Should -Be @('Sign in to Azure for Trusted Signing', 'Velopack pack')
    }

    It "no signing step references `secrets.AZURE_*` directly inside `with:` (must go through env)" {
        # Going through env keeps the surface consistent + avoids template-eval
        # surprises when secrets are absent.
        $signSteps = @($script:steps | Where-Object { $_ -match 'Trusted Signing' })
        $signSteps.Count | Should -BeGreaterThan 0 -Because 'without a step this test checks nothing'
        foreach ($step in $signSteps) {
            $step | Should -Not -Match '\$\{\{ secrets\.AZURE_'
            $step | Should -Not -Match '\$\{\{ secrets\.TRUSTED_SIGNING_'
        }
    }

    It "lets vpk sign while it packs, and never touches a package afterwards (CI-08)" {
        # vpk writes each package's size and hash to releases.win.json. A package signed later no
        # longer matches, and every client refuses the update.
        (Get-Step 'Velopack pack') | Should -Match '--azureTrustedSignFile'
        $script:content | Should -Not -Match 'artifact-signing-action'
        $script:content.IndexOf('files-folder: dist/releases') | Should -Be -1
    }

    It "checks the signatures inside the package, not in dist/raw, which vpk leaves unsigned" {
        $check = Get-Step 'Check the Trusted Signing signatures'
        $check | Should -Match 'full\.nupkg'
        $check | Should -Not -Match 'Get-Item dist/raw'
    }

    It "runs in the GitHub environment the Azure credential is tied to (CI-08)" {
        # Azure cannot match a v* tag pattern in a federated credential. An environment has one fixed name.
        $script:content | Should -Match '(?m)^    environment: release\r?$'
        Get-Content (Join-Path (Join-Path $script:repoRoot 'docs') 'release-signing-setup.md') -Raw | Should -Match 'repo:bilbospocketses/tiny11options:environment:release'
    }
}

Describe 'release.yml checks (CI-04, CI-05, CI-07)' {
    It 'checks the tag before anything is built, with the full history' {
        $check = Get-StepIndex 'Check that the tag matches the code'
        $check | Should -BeGreaterThan -1
        $check | Should -BeLessThan (Get-StepIndex 'Restore')
        $script:content | Should -Match 'fetch-depth: 0'
        (Get-Step 'Check that the tag matches the code') | Should -Match 'assert-release-tag\.ps1'
    }

    It 'holds no vpk version of its own' {
        $script:content | Should -Not -Match 'VPK_VERSION'
        $script:content | Should -Not -Match 'vpk --version\s+["'']?\d'
        (Get-Step 'Install vpk') | Should -Match 'get-velopack-version\.ps1'
    }

    It 'get-velopack-version.ps1 prints the Velopack version of the launcher project' {
        $expected = [regex]::Match((Get-Content $script:csproj -Raw), '<PackageReference Include="Velopack" Version="([^"]+)"').Groups[1].Value
        $expected | Should -Not -BeNullOrEmpty
        $r = Invoke-ReleaseScript -Name 'get-velopack-version.ps1' -Arguments @()
        $r.ExitCode | Should -Be 0
        $r.Output.Trim() | Should -Be $expected
    }

    It 'checks the assets after packing and before they are attested and published' {
        $check = Get-StepIndex 'Check the release assets'
        $check | Should -BeGreaterThan (Get-StepIndex 'Velopack pack')
        $check | Should -BeLessThan (Get-StepIndex 'Attest release artifacts')
        $check | Should -BeLessThan (Get-StepIndex 'Create GitHub Release')
    }

    It 'publishes a tag with a suffix only as a draft prerelease' {
        (Get-Step 'Create GitHub Release') | Should -Match "'--draft', '--prerelease'"
    }

    It 'passes the tag name through the environment, never into the script text' {
        # A tag name is input. Pasted into a script, it could run as code.
        $script:content | Should -Match '\$env:GITHUB_REF_NAME'
        # The token is the only value of the github context the workflow needs in an expression.
        @([regex]::Matches($script:content, '\$\{\{\s*github\.[^}]*\}\}').Value | Sort-Object -Unique) | Should -Be @('${{ github.token }}')
    }
}

Describe 'assert-release-tag.ps1' {
    BeforeAll {
        # A small repo: main holds the code at version 1.2.3, and "side" has a commit main lacks.
        $script:repo = Join-Path $script:work 'repo'
        New-Item -ItemType Directory -Path (Join-Path $script:repo 'launcher') -Force | Out-Null
        function Invoke-Git { & git -C $script:repo -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c core.hooksPath=.git/no-hooks @args 2>&1 | Out-Null; if ($LASTEXITCODE) { throw "git $args" } }
        function Set-Version {
            param([string]$Project, [string]$Manifest)
            Set-Content -LiteralPath (Join-Path $script:repo 'launcher/tiny11options.Launcher.csproj') -Value "<Project><PropertyGroup><Version>$Project</Version></PropertyGroup></Project>"
            Set-Content -LiteralPath (Join-Path $script:repo 'launcher/app.manifest') -Value "<assembly xmlns=`"urn:schemas-microsoft-com:asm.v1`"><assemblyIdentity version=`"$Manifest`" name=`"x`"/></assembly>"
        }
        & git init -q -b main $script:repo
        Set-Version '1.2.3' '1.2.3.0'
        Invoke-Git add .
        Invoke-Git commit -q -m one
        Invoke-Git update-ref refs/remotes/origin/main HEAD
    }
    BeforeEach { Set-Version '1.2.3' '1.2.3.0' }

    It 'accepts <Tag>' -ForEach @(@{ Tag = 'v1.2.3' }, @{ Tag = 'v1.2.3-smoketest' }, @{ Tag = 'v1.2.3-beta.1' }) {
        $r = Invoke-ReleaseScript -Name 'assert-release-tag.ps1' -Arguments '-Tag', $Tag, '-RepoRoot', $script:repo
        $r.Output | Should -Match 'matches'
        $r.ExitCode | Should -Be 0
    }

    It 'refuses <Tag>' -ForEach @(@{ Tag = 'v1.2.4' }, @{ Tag = 'v1.2.30' }, @{ Tag = '1.2.3' }, @{ Tag = 'v1.2.3-' }, @{ Tag = 'v1.2.3.0' }) {
        $r = Invoke-ReleaseScript -Name 'assert-release-tag.ps1' -Arguments '-Tag', $Tag, '-RepoRoot', $script:repo
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match '1\.2\.3'
    }

    It 'refuses <Tag>, which git allows as a tag but a script could run or misread' -ForEach @(
        @{ Tag = 'v1$(id)' }, @{ Tag = 'v1.2.3-$(id)' }, @{ Tag = "v1.2.3-a'b" }, @{ Tag = 'v1.2.3-a"b' }, @{ Tag = 'v1.2.3-a;b' }, @{ Tag = 'v1.2.3-a`b' }
    ) {
        $r = Invoke-ReleaseScript -Name 'assert-release-tag.ps1' -Arguments '-Tag', $Tag, '-RepoRoot', $script:repo
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape("Tag '$Tag' does not match"))
    }

    It 'refuses an empty tag' {
        $r = Invoke-ReleaseScript -Name 'assert-release-tag.ps1' -Arguments '-Tag', '', '-RepoRoot', $script:repo
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match "'Tag'"
    }

    It 'refuses a manifest that was not bumped with the project' {
        Set-Version '1.2.3' '1.2.2.0'
        $r = Invoke-ReleaseScript -Name 'assert-release-tag.ps1' -Arguments '-Tag', 'v1.2.3', '-RepoRoot', $script:repo
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'app\.manifest'
    }

    It 'refuses a commit that is not on main' {
        Invoke-Git checkout -q -b side
        try {
            Invoke-Git commit -q --allow-empty -m two
            $r = Invoke-ReleaseScript -Name 'assert-release-tag.ps1' -Arguments '-Tag', 'v1.2.3', '-RepoRoot', $script:repo
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'not on origin/main'
        } finally { Invoke-Git checkout -q -f main }
    }

    It 'the versions in this repo agree with each other today' {
        $version  = [regex]::Match((Get-Content $script:csproj -Raw), '<Version>([^<]+)</Version>').Groups[1].Value
        $manifest = Get-Content (Join-Path (Split-Path -Parent $script:csproj) 'app.manifest') -Raw
        $manifest | Should -Match "assemblyIdentity version=`"$([regex]::Escape($version))\.0`""
    }
}

Describe 'assert-release-assets.ps1' {
    BeforeAll {
        $script:licenseFiles = 'lib/app/LICENSE', 'lib/app/THIRD-PARTY-NOTICES.md'
        function New-FullPackage {
            param([string[]]$Files, [string]$Text = 'x')
            $package = Join-Path $script:dist 'tiny11options-1.2.3-full.nupkg'
            Remove-Item -LiteralPath $package -ErrorAction SilentlyContinue
            $zip = [System.IO.Compression.ZipFile]::Open($package, 'Create')
            try {
                foreach ($file in $Files) {
                    $writer = [System.IO.StreamWriter]::new($zip.CreateEntry($file).Open())
                    $writer.Write($Text)
                    $writer.Dispose()
                }
            } finally { $zip.Dispose() }
        }
    }

    BeforeEach {
        $script:dist = Join-Path $script:work ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:dist -Force | Out-Null
        foreach ($f in 'tiny11options-win-Setup.exe', 'RELEASES', 'releases.win.json', 'tiny11options-win-Portable.zip') {
            Set-Content -LiteralPath (Join-Path $script:dist $f) -Value 'x'
        }
        New-FullPackage -Files (@('lib/app/tiny11options.exe') + $script:licenseFiles)
    }

    It 'accepts one of each' {
        (Invoke-ReleaseScript -Name 'assert-release-assets.ps1' -Arguments '-Path', $script:dist).ExitCode | Should -Be 0
    }

    It 'refuses a missing <File>' -ForEach @(
        @{ File = 'tiny11options-1.2.3-full.nupkg' }, @{ File = 'tiny11options-win-Setup.exe' }, @{ File = 'RELEASES' }, @{ File = 'releases.win.json' }
    ) {
        Remove-Item -LiteralPath (Join-Path $script:dist $File)
        (Invoke-ReleaseScript -Name 'assert-release-assets.ps1' -Arguments '-Path', $script:dist).ExitCode | Should -Be 1
    }

    It 'refuses an empty file and a second full package' {
        Set-Content -LiteralPath (Join-Path $script:dist 'releases.win.json') -Value $null -NoNewline
        (Invoke-ReleaseScript -Name 'assert-release-assets.ps1' -Arguments '-Path', $script:dist).ExitCode | Should -Be 1
        Set-Content -LiteralPath (Join-Path $script:dist 'releases.win.json') -Value 'x'
        Set-Content -LiteralPath (Join-Path $script:dist 'tiny11options-1.2.2-full.nupkg') -Value 'x'
        (Invoke-ReleaseScript -Name 'assert-release-assets.ps1' -Arguments '-Path', $script:dist).ExitCode | Should -Be 1
    }

    It 'refuses a package without <_>, and names it' -ForEach 'lib/app/LICENSE', 'lib/app/THIRD-PARTY-NOTICES.md' {
        $missing = $_
        New-FullPackage -Files (@('lib/app/tiny11options.exe') + @($script:licenseFiles | Where-Object { $_ -ne $missing }))
        $r = Invoke-ReleaseScript -Name 'assert-release-assets.ps1' -Arguments '-Path', $script:dist
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape($missing))
    }

    It 'refuses a package whose license files are empty' {
        New-FullPackage -Files (@('lib/app/tiny11options.exe') + $script:licenseFiles) -Text ''
        (Invoke-ReleaseScript -Name 'assert-release-assets.ps1' -Arguments '-Path', $script:dist).ExitCode | Should -Be 1
    }
}

Describe 'xUnit results (CI-01)' {
    BeforeAll {
        function New-Trx {
            param([string[]]$Outcomes)
            $path = Join-Path $script:work "$([guid]::NewGuid()).trx"
            $rows = $Outcomes | ForEach-Object { $i = 0 } { $i++; "<UnitTestResult testName=`"T$i`" outcome=`"$_`" />" }
            # The Counters line is what the real logger writes for a skipped test: notExecuted stays 0.
            Set-Content -LiteralPath $path -Value "<TestRun xmlns=`"http://microsoft.com/schemas/VisualStudio/TeamTest/2010`"><Results>$rows</Results><ResultSummary outcome=`"Completed`"><Counters total=`"$($Outcomes.Count)`" notExecuted=`"0`" /></ResultSummary></TestRun>"
            $path
        }
    }

    It 'both workflows check the results right after the xUnit step' {
        foreach ($yaml in $script:ci, $script:content) {
            $yaml | Should -Match '(?s)- name: Test \(xUnit\).{0,400}LogFileName=test-results\.trx.{0,200}assert-trx-all-passed\.ps1'
        }
    }

    It 'accepts a file where every test passed' {
        (Invoke-ReleaseScript -Name 'assert-trx-all-passed.ps1' -Arguments '-Path', (New-Trx 'Passed', 'Passed')).ExitCode | Should -Be 0
    }

    It 'refuses a skipped test and names it' {
        $r = Invoke-ReleaseScript -Name 'assert-trx-all-passed.ps1' -Arguments '-Path', (New-Trx 'Passed', 'NotExecuted')
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'T2'
    }

    It 'refuses a missing file' {
        (Invoke-ReleaseScript -Name 'assert-trx-all-passed.ps1' -Arguments '-Path', (Join-Path $script:work 'none.trx')).ExitCode | Should -Be 1
    }
}

Describe 'Path length on the runner' {
    It '<_> switches long paths off before any test process starts' -ForEach @('ci.yml', 'release.yml') {
        # The runner has them on, a user's PC does not, and a process reads the value when it starts.
        $yaml = if ($_ -eq 'ci.yml') { $script:ci } else { $script:content }
        $step = $yaml.IndexOf('run: ./.github/scripts/disable-long-paths.ps1')
        $step | Should -BeGreaterThan -1
        foreach ($test in '- name: Test (xUnit)', '- name: Test (Pester)') {
            $yaml.IndexOf($test) | Should -BeGreaterThan $step
        }
    }
}

Describe 'Dependabot auto-merge (CI-06)' {
    It 'does not test for a security advisory, which this workflow has no token to look up' {
        $script:autoMerge | Should -Not -Match 'outputs\.ghsa-id'
    }

    It 'never holds an update it also auto-merges' {
        $steps = [regex]::Split($script:autoMerge, '(?m)^      - name: ') | Select-Object -Skip 1
        $merge = $steps | Where-Object { $_ -match 'gh pr merge' }
        $hold  = $steps | Where-Object { $_ -match 'needs-manual-review"' }
        $merge | Should -Match "dependency-group == 'actions'"
        $hold  | Should -Match "semver-major' &&\s+steps\.metadata\.outputs\.dependency-group != 'actions'"
    }
}

Describe 'Action pins' {
    It 'every pinned action names its exact version, so Dependabot and readers can follow it' {
        $all = @($script:content, $script:ci, $script:autoMerge, $script:scorecard) -join "`n"
        $uses = @([regex]::Matches($all, '(?m)^\s*(?:- )?uses: (.+?)\r?$') | ForEach-Object { $_.Groups[1].Value })
        $uses.Count | Should -BeGreaterThan 5
        @($uses | Where-Object { $_ -notmatch '^[\w./-]+@[0-9a-f]{40} # v\d+\.\d+\.\d+$' }) | Should -BeNullOrEmpty
    }
}
