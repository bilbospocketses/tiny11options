$script:wrappers = @(
    @{ Name = 'tiny11maker-from-config.ps1';     Path = "$PSScriptRoot/../tiny11maker-from-config.ps1" },
    @{ Name = 'tiny11Coremaker-from-config.ps1'; Path = "$PSScriptRoot/../tiny11Coremaker-from-config.ps1" }
)

Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Worker'
Import-Tiny11Module -Name 'Tiny11.Core'

# Runs the real wrapper scripts in this process, with a stand-in for the pipeline they call.
Describe 'Wrapper <Name> -- behavior' -ForEach @(
    @{ Name = 'tiny11maker-from-config.ps1';     Pipeline = 'Invoke-Tiny11BuildPipeline' }
    @{ Name = 'tiny11Coremaker-from-config.ps1'; Pipeline = 'Invoke-Tiny11CoreBuildPipeline' }
) {
    BeforeAll {
        $script:wrapper = (Resolve-Path (Join-Path $PSScriptRoot '..' $Name)).Path
        $script:isCore = $Pipeline -like '*Core*'
        $script:config = Join-Path $TestDrive 'config.json'
        Set-Content -LiteralPath $script:config -Value '{"selections":{}}'
        function Invoke-Wrapper {
            param([hashtable]$With = @{})
            $p = @{ Source = 'C:\w.iso'; OutputIso = 'C:\out.iso'; ImageIndex = 6; ScratchDir = $sim.scratch }
            if (-not $script:isCore) { $p.ConfigPath = $script:config }
            foreach ($k in $With.Keys) { $p[$k] = $With[$k] }
            $console = [Console]::Out
            $text = [System.IO.StringWriter]::new()
            try {
                [Console]::SetOut($text)
                & $script:wrapper @p | Out-Null
                $script:exitCode = $LASTEXITCODE
            } finally { [Console]::SetOut($console) }
            $script:raw = $text.ToString()
            $script:markers = @($text.ToString() -split '\r?\n' | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
        }
    }
    BeforeEach {
        # Read without a scope prefix: inside the called script, $script: is that script's scope.
        $sim = @{ scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString()); calls = [System.Collections.Generic.List[string]]::new(); fail = $false }
        Mock Assert-Tiny11BuildSession { }     # the tests run in pwsh, and not always as administrator
        Mock Enter-Tiny11BuildLock { $sim.calls.Add('lock'); 'the lock' }
        Mock Exit-Tiny11BuildLock { $sim.calls.Add('unlock') }
        Mock Mount-Tiny11Source { [pscustomobject]@{ DriveLetter = 'Q'; MountedByUs = $true; IsoPath = 'C:\w.iso' } }
        Mock Dismount-Tiny11Source { $sim.calls.Add('dismount') }
        Mock Get-Tiny11Editions { [pscustomobject]@{ ImageIndex = 6; ImageName = 'Windows 11 Pro' } }
        Mock $Pipeline {
            $sim.calls.Add('pipeline')
            & $ProgressCallback @{ phase = 'export'; step = 'Exporting'; percent = 85 }
            Write-Warning 'WebView could not be removed'
            if ($sim.fail) { throw 'the build failed' }
        }
    }
    It 'turns a warning into a progress marker the launcher shows and logs, and keeps the percentage' {
        Invoke-Wrapper
        $script:exitCode | Should -Be 0
        $marker = $script:markers | Where-Object { $_.type -eq 'build-progress' -and $_.payload.phase -eq 'warning' }
        $marker.payload.step | Should -Match 'WebView could not be removed'
        $marker.payload.percent | Should -Be 85
        $script:markers[-1].type | Should -Be 'build-complete'
    }
    It 'reports a failed pipeline, after its warnings' {
        $sim.fail = $true
        Invoke-Wrapper
        $script:exitCode | Should -Be 1
        $script:markers[-2].payload.phase | Should -Be 'warning'
        $script:markers[-1].type, $script:markers[-1].payload.message | Should -Be @('build-error', 'the build failed')
    }
    It 'writes every marker in plain ASCII, so no code page can damage a path (<What>)' -ForEach @(
        @{ What = 'accents'; Name1 = "Jos$([char]0xE9)" }
        @{ What = 'Cyrillic'; Name1 = "$([char]0x418)$([char]0x432)$([char]0x430)$([char]0x43D)" }
        @{ What = 'outside the first 65536 characters'; Name1 = [char]::ConvertFromUtf32(0x1F600) }
    ) {
        $sim.path = "C:\Users\$Name1\a b.iso"
        Mock $Pipeline { & $ProgressCallback @{ phase = 'mount-state'; step = 'x'; percent = 1; mountActive = $true; mountDir = $sim.path }; Write-Warning $sim.path }
        Invoke-Wrapper -With @{ OutputIso = $sim.path }
        $script:raw | Should -Not -Match '[^\x20-\x7E\r\n]'
        ($script:markers | Where-Object { $_.payload.PSObject.Properties['mountDir'] }).payload.mountDir | Should -BeExactly $sim.path
        ($script:markers | Where-Object { $_.payload.PSObject.Properties['phase'] -and $_.payload.phase -eq 'warning' }).payload.step | Should -BeExactly "Warning: $($sim.path)"
        $script:markers[-1].payload.outputPath | Should -BeExactly $sim.path
    }
    It 'leaves the ISO as it found it after the edition check, with the real mount functions (user had mounted it: <Before>)' -ForEach @(@{ Before = $false }, @{ Before = $true }) {
        $sim.attached = $Before; $sim.detached = $false
        $sim.mountSource    = Get-Command Mount-Tiny11Source -Module Tiny11.Iso -CommandType Function
        $sim.dismountSource = Get-Command Dismount-Tiny11Source -Module Tiny11.Iso -CommandType Function
        Mock Mount-Tiny11Source { & $sim.mountSource @PesterBoundParameters }
        Mock Dismount-Tiny11Source { & $sim.dismountSource @PesterBoundParameters }
        Mock -ModuleName Tiny11.Iso Get-DiskImage { [pscustomobject]@{ Attached = $sim.attached } }
        Mock -ModuleName Tiny11.Iso Mount-DiskImage { $sim.attached = $true; [pscustomobject]@{ ImagePath = $ImagePath } }
        Mock -ModuleName Tiny11.Iso Dismount-DiskImage { $sim.attached = $false; $sim.detached = $true }
        Mock -ModuleName Tiny11.Iso Get-Tiny11VolumeForImage { [pscustomobject]@{ DriveLetter = 'Q' } }
        Invoke-Wrapper
        $script:exitCode | Should -Be 0
        $sim.attached, $sim.detached | Should -Be @($Before, (-not $Before))
    }
    It 'mounts a relative -Source by its full path, and dismounts that: <Iso>' -ForEach @(@{ Iso = 'Win11.iso' }, @{ Iso = 'Win11[x64].iso' }) {
        $sim.attached = $false; $sim.paths = [System.Collections.Generic.List[string]]::new()
        $sim.mountSource    = Get-Command Mount-Tiny11Source -Module Tiny11.Iso -CommandType Function
        $sim.dismountSource = Get-Command Dismount-Tiny11Source -Module Tiny11.Iso -CommandType Function
        Mock Mount-Tiny11Source { & $sim.mountSource @PesterBoundParameters }
        Mock Dismount-Tiny11Source { & $sim.dismountSource @PesterBoundParameters }
        Mock -ModuleName Tiny11.Iso Get-DiskImage { [pscustomobject]@{ Attached = $sim.attached } }
        Mock -ModuleName Tiny11.Iso Mount-DiskImage { $sim.attached = $true; $sim.paths.Add("mount $ImagePath"); [pscustomobject]@{ ImagePath = "$ImagePath" } }
        Mock -ModuleName Tiny11.Iso Dismount-DiskImage { $sim.attached = $false; $sim.paths.Add("dismount $ImagePath") }
        Mock -ModuleName Tiny11.Iso Get-Tiny11VolumeForImage { [pscustomobject]@{ DriveLetter = 'Q' } }
        $work = New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))
        Push-Location -LiteralPath $work.FullName
        $full = Join-Path (Get-Location).ProviderPath $Iso
        try { Invoke-Wrapper -With @{ Source = $Iso } } finally { Pop-Location }
        $script:exitCode | Should -Be 0
        $sim.paths | Should -BeExactly @("mount $full", "dismount $full")
    }
    It 'stops before it does anything: <Reason>' -ForEach @(
        @{ Reason = 'pwsh started by pwsh';    Pwsh = $true;  Admin = $true;  Says = "pwsh-from-pwsh invocation is not supported*-File $Name *" }
        @{ Reason = 'no administrator rights'; Pwsh = $false; Admin = $false; Says = "$Name needs administrator rights*" }
    ) {
        $sim.assert = Get-Command Assert-Tiny11BuildSession -Module Tiny11.Hives -CommandType Function
        Mock Assert-Tiny11BuildSession { & $sim.assert @PesterBoundParameters }
        Mock -ModuleName Tiny11.Hives Test-PwshFromPwsh { $Pwsh }
        Mock -ModuleName Tiny11.Hives Test-Administrator { $Admin }
        Mock Mount-Tiny11Source { $sim.calls.Add('mount'); throw 'mounted' }
        Invoke-Wrapper
        $script:exitCode | Should -Be 1
        $script:markers.Count | Should -Be 1
        $script:markers[0].type | Should -Be 'build-error'
        $script:markers[0].payload.message | Should -BeLike $Says
        $sim.calls | Should -BeNullOrEmpty
        $sim.scratch | Should -Not -Exist
    }
    It 'refuses -ImageIndex together with -Edition instead of ignoring one' {
        Mock Mount-Tiny11Source { $sim.calls.Add('mount'); throw 'mounted' }
        Invoke-Wrapper -With @{ Edition = 'Windows 11 Home' }     # and -ImageIndex 6
        $script:exitCode | Should -Be 1
        $script:markers[-1].payload.message | Should -Match '-ImageIndex and -Edition are mutually exclusive'
        $sim.calls | Should -BeNullOrEmpty
    }
    It 'takes an edition alone' {
        Invoke-Wrapper -With @{ Edition = 'Windows 11 Pro'; ImageIndex = 0 }
        $script:exitCode | Should -Be 0
        $sim.calls | Should -Contain 'pipeline'
    }
    It 'refuses an output ISO that is the source ISO before it mounts anything' {
        # The mount for the list of editions comes before the pipeline and its own check.
        Mock Mount-Tiny11Source { $sim.calls.Add('mount'); throw 'mounted' }
        $source = Join-Path $TestDrive "$([guid]::NewGuid()).iso"
        Set-Content -LiteralPath $source -Value 'the ISO of the user'
        Invoke-Wrapper -With @{ Source = $source; OutputIso = $source }
        $script:exitCode | Should -Be 1
        $script:markers[-1].type | Should -Be 'build-error'
        $script:markers[-1].payload.message | Should -BeLike "The output ISO '$source' is the source ISO '$source'*"
        $sim.calls | Should -Not -Contain 'mount'
        $sim.calls | Should -Not -Contain 'pipeline'
        $sim.scratch | Should -Not -Exist
        Get-Content -LiteralPath $source | Should -Be 'the ISO of the user'
    }
    It 'refuses an output path that is a folder before it mounts anything: <What>' -ForEach @(@{ What = 'it ends in a slash'; Leaf = 'new\' }, @{ What = 'the folder is there'; Leaf = '' }) {
        Mock Mount-Tiny11Source { $sim.calls.Add('mount'); throw 'mounted' }
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))
        $output = if ($Leaf) { "$($folder.FullName)/$Leaf" } else { $folder.FullName }
        Invoke-Wrapper -With @{ OutputIso = $output }
        $script:exitCode | Should -Be 1
        $script:markers[-1].payload.message | Should -Be "The output path '$output' is a folder. Please add a file name, such as tiny11.iso."
        $sim.calls | Should -Not -Contain 'mount'
    }
    It 'refuses an image index the source does not have before the pipeline starts' {
        Invoke-Wrapper -With @{ ImageIndex = 9 }
        $script:exitCode | Should -Be 1
        $script:markers[-1].payload.message | Should -Match 'no edition with index 9.*Windows 11 Pro \(index 6\)'
        $sim.calls | Should -Not -Contain 'pipeline'
        $sim.calls | Should -Contain 'dismount'
    }
}

Describe 'tiny11Coremaker-from-config.ps1 before it opens its log' {
    BeforeAll {
        $script:wrapper = (Resolve-Path (Join-Path $PSScriptRoot '..' 'tiny11Coremaker-from-config.ps1')).Path
        function Invoke-CoreWrapper {
            $console = [Console]::Out
            $text = [System.IO.StringWriter]::new()
            try { [Console]::SetOut($text); & $script:wrapper -Source 'C:\w.iso' -OutputIso 'C:\out.iso' -ImageIndex 6 -ScratchDir $sim.scratch | Out-Null }
            finally { [Console]::SetOut($console) }
            ($text.ToString() -split '\r?\n' | Where-Object { $_ } | Select-Object -Last 1 | ConvertFrom-Json).payload.message
        }
    }
    BeforeEach {
        $sim = @{ scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString()); calls = [System.Collections.Generic.List[string]]::new() }
        New-Item -ItemType Directory -Path $sim.scratch | Out-Null
        Mock Assert-Tiny11BuildSession { }
        Mock Mount-Tiny11Source { $sim.calls.Add('mount') }
        Mock Invoke-Tiny11CoreBuildPipeline { $sim.calls.Add('pipeline') }
        Mock Exit-Tiny11BuildLock { $sim.calls.Add('unlock') }
    }
    It 'leaves the log of a running build alone' {
        Mock Enter-Tiny11BuildLock { throw 'Another tiny11options build is already running on this PC.' }
        $log = Join-Path $sim.scratch 'tiny11-core-build.log'
        Set-Content -LiteralPath $log -Value 'the running build'
        Invoke-CoreWrapper | Should -Match 'already running'
        Get-Content -LiteralPath $log | Should -Be 'the running build'
        $sim.calls | Should -BeNullOrEmpty
    }
    It 'refuses a scratch folder with a foreign source folder, and writes nothing into it' {
        Mock Enter-Tiny11BuildLock { 'the lock' }
        New-Item -ItemType File -Force -Path (Join-Path $sim.scratch 'source/repos/Program.cs') -Value 'user data' | Out-Null
        Invoke-CoreWrapper | Should -Match 'not created by this version of tiny11options'
        @(Get-ChildItem -LiteralPath $sim.scratch -Force).Name | Should -Be 'source'
        $sim.calls | Should -Be 'unlock'
    }
}

Describe "Wrapper-script payload-splat regression guard" {
    # Regression guard for the C5-smoke wrapper-strip bug fixed in commit `2ecef90`.
    # Both wrapper scripts (`tiny11maker-from-config.ps1` and `tiny11Coremaker-from-
    # config.ps1`) MUST forward the entire build-progress payload via splat
    # (`Write-Marker 'build-progress' $p`) instead of reconstructing a per-key
    # whitelist hashtable (`Write-Marker 'build-progress' @{ phase = $p.phase; ... }`).
    #
    # Pre-fix, the wrapper layer silently stripped any payload field it didn't
    # explicitly know about. When mount-state markers added new fields
    # (mountActive, mountDir, sourceDir), the wrappers swallowed them and the
    # auto-cleanup UI behavior broke despite unit tests on both ends passing.
    # This test asserts the structural pattern that prevents that regression.

    It "wrapper <Name> exists" -ForEach $script:wrappers {
        Test-Path $Path | Should -BeTrue
    }

    It "wrapper <Name> uses splat-through pattern: Write-Marker 'build-progress' `$p" -ForEach $script:wrappers {
        $content = Get-Content $Path -Raw
        # Pattern: Write-Marker 'build-progress' $p  (note: $p is a literal $ then p)
        $content | Should -Match "Write-Marker 'build-progress' \`$p\b"
    }

    It "wrapper <Name> does NOT use the field-stripping pattern @{ phase = `$p.phase; ... }" -ForEach $script:wrappers {
        $content = Get-Content $Path -Raw
        # The exact bug pattern from before commit `2ecef90`:
        #   @{ phase = $p.phase; step = $p.step; percent = $p.percent }
        # Match permissive whitespace around tokens. Any occurrence of $p.<known-field>
        # inside a hashtable literal passed to Write-Marker would have suppressed
        # arbitrary new fields. Check each common field-stripping signature.
        $content | Should -Not -Match '@\{\s*phase\s*=\s*\$p\.phase'
        $content | Should -Not -Match '@\{\s*step\s*=\s*\$p\.step'
        $content | Should -Not -Match '@\{\s*percent\s*=\s*\$p\.percent'
    }
}

Describe 'tiny11Coremaker-from-config.ps1 -NoPostBootCleanup switch (A3 W1+W2 post-fix shape)' {
    BeforeAll { $script:wrapperPath = Join-Path $PSScriptRoot '..' 'tiny11Coremaker-from-config.ps1' }
    It 'defines [switch]$NoPostBootCleanup as the sole cleanup-toggle param' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:wrapperPath, [ref]$null, [ref]$null)
        $params = ($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $params | Should -Contain 'NoPostBootCleanup'
        # A3 W1: the [bool]$InstallPostBootCleanup wrapper param is gone --
        # asymmetric with the other [switch]-everywhere params and prone to
        # the relaunch-serialization fragility called out in the audit.
        $params | Should -Not -Contain 'InstallPostBootCleanup'
    }
    It 'derives the pipeline -InstallPostBootCleanup bool from -not $NoPostBootCleanup' {
        $source = Get-Content $script:wrapperPath -Raw
        # The pipeline function still takes -InstallPostBootCleanup [bool];
        # the wrapper now derives the bool from the single switch.
        $source | Should -Match '-InstallPostBootCleanup \(-not \$NoPostBootCleanup\.IsPresent\)'
        $source | Should -Match '-Catalog\s+\$catalog'
        $source | Should -Match '-ResolvedSelections\s+\$resolved'
        # Make sure the legacy and-not expression is gone:
        $source | Should -Not -Match '\$InstallPostBootCleanup\s+-and\s+-not\s+\$NoPostBootCleanup'
    }
}

Describe 'tiny11maker-from-config.ps1 -NoPostBootCleanup switch (A3 W1+W2 post-fix shape)' {
    BeforeAll { $script:wrapperPath = Join-Path $PSScriptRoot '..' 'tiny11maker-from-config.ps1' }

    It 'defines [switch]$NoPostBootCleanup as the sole cleanup-toggle param' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:wrapperPath, [ref]$null, [ref]$null)
        $params = ($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $params | Should -Contain 'NoPostBootCleanup'
        $params | Should -Not -Contain 'InstallPostBootCleanup'
    }

    It 'derives the pipeline -InstallPostBootCleanup bool from -not $NoPostBootCleanup' {
        $source = Get-Content $script:wrapperPath -Raw
        $source | Should -Match '-InstallPostBootCleanup \(-not \$NoPostBootCleanup\.IsPresent\)'
        $source | Should -Not -Match '\$InstallPostBootCleanup\s+-and\s+-not\s+\$NoPostBootCleanup'
    }
}

Describe 'tiny11maker.ps1 -NoPostBootCleanup switch (A3 W1+W2+W3 post-fix shape)' {
    BeforeAll { $script:wrapperPath = Join-Path $PSScriptRoot '..' 'tiny11maker.ps1' }

    It 'defines [switch]$NoPostBootCleanup as the sole cleanup-toggle param' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:wrapperPath, [ref]$null, [ref]$null)
        $params = ($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $params | Should -Contain 'NoPostBootCleanup'
        $params | Should -Not -Contain 'InstallPostBootCleanup'
    }

    It 'derives the pipeline -InstallPostBootCleanup bool from -not $NoPostBootCleanup' {
        $source = Get-Content $script:wrapperPath -Raw
        $source | Should -Match '-InstallPostBootCleanup \(-not \$NoPostBootCleanup\.IsPresent\)'
        $source | Should -Not -Match '\$InstallPostBootCleanup\s+-and\s+-not\s+\$NoPostBootCleanup'
    }

    It 'help block documents .PARAMETER NoPostBootCleanup (A3 W3)' {
        # Pre-fix the help block had no .PARAMETER stanza for FastBuild,
        # InstallPostBootCleanup, or NoPostBootCleanup. Get-Help would not
        # show the cleanup opt-out mechanism. Post-A3 we document the switch.
        $source = Get-Content $script:wrapperPath -Raw
        $source | Should -Match '(?ms)\.PARAMETER NoPostBootCleanup\s*\r?\n.+post-boot cleanup'
    }
}
