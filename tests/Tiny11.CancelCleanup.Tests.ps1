# Tests for tiny11-cancel-cleanup.ps1: its shape, and its behavior.
#
# The behavior tests run the real script in this process with stand-ins for
# reg.exe, dism.exe and DISM's list of mounts, because the real
# dism /Cleanup-Mountpoints has system-wide side effects (could disrupt other
# DISM operations on the test host). What Windows itself does with a stuck mount
# is checked by the Phase 7 C5 manual smoke against a real cancel-mid-build
# scenario.

Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Hives'
Import-Tiny11Module -Name 'Tiny11.Wim'

Describe 'tiny11-cancel-cleanup.ps1 -- behavior' {
    BeforeAll {
        $script:scriptPath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'tiny11-cancel-cleanup.ps1')).Path
        # The script loads Tiny11.Wim again, which drops mocks inside it, so its question to DISM is
        # answered by a function: a function wins over a cmdlet.
        $before = Get-Command -Name Get-WindowsImage -CommandType Function -ErrorAction SilentlyContinue
        $script:savedFunction = if ($before) { $before.ScriptBlock }
        $global:Tiny11TestMounts = @()
        function global:Get-WindowsImage { [CmdletBinding()] param([switch]$Mounted) @($global:Tiny11TestMounts | ForEach-Object { [pscustomobject]@{ Path = $_ } }) }
        function Invoke-Cleanup {
            param([string]$OutputIso = '')
            # The script writes its markers to the console and ends with `exit`.
            $console = [Console]::Out
            $text = [System.IO.StringWriter]::new()
            try {
                [Console]::SetOut($text)
                & $script:scriptPath -MountDir $sim.mount -SourceDir $sim.source -OutputIso $OutputIso | Out-Null
                $script:exitCode = $LASTEXITCODE
            } finally { [Console]::SetOut($console) }
            $script:raw = $text.ToString()
            $script:markers = @($text.ToString() -split '\r?\n' | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
            $script:last = $script:markers[-1]
        }
    }
    AfterAll {
        # Without "global:": with it, Remove-Item removes nothing and reports no error.
        Remove-Item 'function:Get-WindowsImage'
        if ($script:savedFunction) { Set-Item 'function:global:Get-WindowsImage' -Value $script:savedFunction }
        $left = Get-Command -Name Get-WindowsImage -CommandType Function -ErrorAction SilentlyContinue
        if ($left -and $left.Definition -match 'Tiny11TestMounts') {
            Write-Host 'The stand-in for Get-WindowsImage is still there, and every later test file would use it.'
            throw 'The stand-in for Get-WindowsImage is still there.'
        }
        Remove-Variable -Name Tiny11TestMounts -Scope Global
        Import-Tiny11Module -Name 'Tiny11.Hives'     # without the stand-in for reg.exe below
    }
    BeforeEach {
        $global:Tiny11TestMounts = @()
        # One hashtable, read without a scope prefix: inside the called script, $script: is the
        # scope of that script and not of this file.
        $sim = @{}
        $scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $sim.mount  = Join-Path $scratch 'mount'
        $sim.source = Join-Path $scratch 'source'
        Initialize-Tiny11WorkDir -Path $sim.source, $sim.mount
        Set-Content -LiteralPath (Join-Path $sim.mount 'leftover.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $sim.source 'install.wim') -Value 'x'

        $sim.calls = [System.Collections.Generic.List[string]]::new()
        $sim.mounted = $true; $sim.unmountWorks = $true; $sim.sweepsNeeded = 99
        Mock Start-Sleep { }
        Mock Enter-Tiny11BuildLock { $sim.calls.Add('lock'); 'the lock' }
        Mock Exit-Tiny11BuildLock { $sim.calls.Add('unlock') }
        $sim.hives = @{}; foreach ($h in 'zCOMPONENTS', 'zDEFAULT', 'zNTUSER', 'zSOFTWARE', 'zSYSTEM') { $sim.hives["HKLM\$h"] = 1 }
        $sim.refusals = @{}     # how many times reg.exe refuses to unload a hive
        # reg.exe: takes the arguments and gives the exit code.
        $sim.reg = {
            param($Sim, $What, $Key)
            if ($What -eq 'unload') { $Sim.calls.Add("reg unload $Key") }
            if (-not $Sim.hives.ContainsKey($Key)) { return 1 }
            if ($What -eq 'unload') { if ($Sim.refusals[$Key]) { $Sim.refusals[$Key]--; return 1 }; $Sim.hives.Remove($Key) }
            0
        }
        Mock Invoke-Tiny11RegExe { [pscustomobject]@{ ExitCode = (& $sim.reg $sim $RegArgs[0] $RegArgs[1]); Output = @() } }
        # The real function, on a stand-in for reg.exe. The script loads the module again, so that comes here and not before.
        Mock Dismount-Tiny11AllHives {
            & (Get-Module Tiny11.Hives) {
                param($Sim)
                $script:Sim = $Sim
                function script:Start-Sleep { }
                function script:Invoke-Tiny11RegExe { [pscustomobject]@{ ExitCode = (& $script:Sim.reg $script:Sim $args[0] $args[1]); Output = @() } }
                function script:Invoke-RegCommand { if (& $script:Sim.reg $script:Sim $args[0] $args[1]) { throw 'reg.exe failed (exit 1): Access is denied.' } }
                Dismount-Tiny11AllHives
            } $sim
        }
        Mock Invoke-Tiny11HostTool {
            $sim.calls.Add("$Name $($Arguments -join ' ')")
            $sim.wimThereAtLastDism = Test-Path -LiteralPath (Join-Path $sim.source 'install.wim')
            # As DISM does: nothing can be unmounted while a hive inside it is loaded.
            if ($Arguments -contains '/Unmount-Image' -and $sim.unmountWorks -and -not $sim.hives.Count) { $sim.mounted = $false }
            if ($Arguments -contains '/Cleanup-Mountpoints' -and --$sim.sweepsNeeded -le 0) { $sim.mounted = $false }
            [pscustomobject]@{ ExitCode = $(if ($sim.unmountWorks) { 0 } else { 87 }); Output = @('dism says so') }
        }
        Mock Test-Tiny11ImageMounted { $sim.mounted }
    }
    It 'unloads the hives, unmounts, sweeps and then deletes both folders and their markers' {
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(0, 'cleanup-complete')
        $sim.mount, $sim.source, "$($sim.mount).tiny11", "$($sim.source).tiny11" | Should -Not -Exist
        $sim.calls[0] | Should -Be 'lock'
        # The five hives have no fixed order. They all come before DISM.
        $sim.calls[1..5] | Sort-Object | Should -Be @('reg unload HKLM\zCOMPONENTS', 'reg unload HKLM\zDEFAULT', 'reg unload HKLM\zNTUSER', 'reg unload HKLM\zSOFTWARE', 'reg unload HKLM\zSYSTEM')
        $sim.calls[6..99] | Should -Be @("dism.exe /Unmount-Image /MountDir:$($sim.mount) /Discard", 'dism.exe /Cleanup-Mountpoints', 'unlock')
        $sim.wimThereAtLastDism | Should -BeTrue
    }
    It 'tries again when a hive is in use for a moment' {
        $sim.refusals['HKLM\zSOFTWARE'] = 1
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(0, 'cleanup-complete')
        @($sim.calls -eq 'reg unload HKLM\zSOFTWARE').Count | Should -Be 2
        $sim.mount, $sim.source | Should -Not -Exist
    }
    It 'names a hive that stays loaded, because that keeps DISM from unmounting' {
        $sim.refusals['HKLM\zSOFTWARE'] = 99
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(1, 'cleanup-error')
        $script:last.payload.message | Should -BeLike '*still mounted at*Failed to unload hive SOFTWARE: reg.exe failed (exit 1): Access is denied. REBOOT REQUIRED*'
        @($sim.calls -eq 'reg unload HKLM\zSOFTWARE').Count | Should -Be 3
        $sim.hives.Keys | Should -Be 'HKLM\zSOFTWARE'
        Join-Path $sim.source 'install.wim' | Should -Exist
    }
    It 'unloads nothing that is not loaded' {
        $sim.hives = @{}
        Invoke-Cleanup
        $script:last.type | Should -Be 'cleanup-complete'
        $sim.calls | Should -Not -Match '^reg '
    }
    It 'keeps the source folder while an image of another build is mounted inside it' {
        $nested = Join-Path $sim.source 'nested/scratchdir'
        New-Item -ItemType Directory -Path $nested | Out-Null
        $global:Tiny11TestMounts = @($nested)
        Invoke-Cleanup
        $script:last.type | Should -Be 'cleanup-error'
        $script:last.payload.message | Should -BeLike "*an image is mounted at '$nested'*"
        Join-Path $sim.source 'install.wim' | Should -Exist
        $sim.calls[-1] | Should -Be 'unlock'
    }
    It 'leaves everything else in the scratch folder alone, an ISO from an earlier build for example' {
        $iso = Join-Path (Split-Path -Parent $sim.mount) 'tiny11.iso'
        Set-Content -LiteralPath $iso -Value 'an earlier iso'
        Invoke-Cleanup
        $script:last.type | Should -Be 'cleanup-complete'
        $sim.mount, $sim.source | Should -Not -Exist
        Get-Content -LiteralPath $iso | Should -Be 'an earlier iso'
    }
    It 'cleans up below a user name with an accent, and writes every marker in plain ASCII' {
        $user = Join-Path $TestDrive "Jos$([char]0xE9) $([guid]::NewGuid())"
        $sim.mount, $sim.source = (Join-Path $user 'mount'), (Join-Path $user 'source')
        Initialize-Tiny11WorkDir -Path $sim.source, $sim.mount
        Invoke-Cleanup
        $script:last.type | Should -Be 'cleanup-complete'
        $sim.source | Should -Not -Exist
        $script:raw | Should -Not -Match '[^\x20-\x7E\r\n]'
        @($script:markers | Where-Object { $_.payload.PSObject.Properties['step'] -and $_.payload.step -eq "Removing $($sim.source)" }).Count | Should -Be 1
    }
    It 'touches nothing when "<Which>" has no marker' -ForEach @(@{ Which = 'mount' }, @{ Which = 'source' }) {
        $dir = if ($Which -eq 'mount') { $sim.mount } else { $sim.source }
        Remove-Item -LiteralPath "$dir.tiny11"
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(1, 'cleanup-error')
        $script:last.payload.message | Should -BeLike "*$dir*no marker file*older version*delete it yourself*"
        Join-Path $sim.mount 'leftover.txt' | Should -Exist
        Join-Path $sim.source 'install.wim' | Should -Exist
        $sim.calls | Should -BeNullOrEmpty
    }
    It 'reports an error, not "complete", when neither folder exists' {
        Remove-Item -LiteralPath $sim.mount, $sim.source -Recurse
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(1, 'cleanup-error')
        $script:last.payload.message | Should -Match 'Nothing was cleaned up'
    }
    It 'finishes a cleanup whose mount folder is already gone' {
        Remove-Item -LiteralPath $sim.mount -Recurse
        Invoke-Cleanup
        $script:last.type | Should -Be 'cleanup-complete'
        $sim.source, "$($sim.mount).tiny11" | Should -Not -Exist
    }
    It 'sweeps a second time when the image is still listed after the first sweep' {
        $sim.unmountWorks = $false; $sim.sweepsNeeded = 2
        Invoke-Cleanup
        @($sim.calls | Where-Object { $_ -like '*/Cleanup-Mountpoints' }).Count | Should -Be 2
        $script:last.type | Should -Be 'cleanup-complete'
    }
    It 'stops at REBOOT REQUIRED and keeps both folders while the image is still mounted' {
        $sim.unmountWorks = $false
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(1, 'cleanup-error')
        $script:last.payload.message | Should -Match 'still mounted.*exit 87.*dism says so.*REBOOT REQUIRED'
        Join-Path $sim.mount 'leftover.txt' | Should -Exist
        Join-Path $sim.source 'install.wim' | Should -Exist
        $sim.calls[-1] | Should -Be 'unlock'
    }
    It 'keeps the source folder when the mount folder cannot be deleted' {
        Mock Remove-Tiny11WorkDir { throw "'$Path' could not be deleted: in use" } -ParameterFilter { $Path -eq $sim.mount }
        Mock Remove-Tiny11WorkDir { $sim.calls.Add("remove $Path") }
        Invoke-Cleanup
        $script:last.type | Should -Be 'cleanup-error'
        $script:last.payload.message | Should -Match 'could not be deleted.*REBOOT REQUIRED.*SourceDir.*preserved'
        $sim.calls | Should -Not -Contain "remove $($sim.source)"
    }
    It 'reports an error when the source folder cannot be deleted' {
        Mock Remove-Tiny11WorkDir { throw "'$Path' could not be deleted: in use" } -ParameterFilter { $Path -eq $sim.source }
        Mock Remove-Tiny11WorkDir { }
        Invoke-Cleanup
        $script:exitCode, $script:last.type | Should -Be @(1, 'cleanup-error')
        $script:last.payload.message | Should -Match 'source.*could not be deleted'
    }
    It 'does nothing while another build is running' {
        Mock Enter-Tiny11BuildLock { throw 'Another tiny11options build is already running on this PC.' }
        Invoke-Cleanup
        $script:last.payload.message | Should -Match 'already running'
        $sim.calls | Should -BeNullOrEmpty
        Join-Path $sim.source 'install.wim' | Should -Exist
    }
    It 'refuses to delete a folder that holds the output ISO' {
        Invoke-Cleanup -OutputIso (Join-Path $sim.source 'my.iso')
        $script:exitCode, $script:last.type | Should -Be @(1, 'cleanup-error')
        $script:last.payload.message | Should -Match 'Refusing to clean up: output ISO'
        $sim.calls | Should -BeNullOrEmpty
    }
}

Describe 'tiny11-cancel-cleanup.ps1 -- structural contract' {
    BeforeAll {
        $script:scriptPath = (Resolve-Path (Join-Path $PSScriptRoot '..\tiny11-cancel-cleanup.ps1')).Path
        $script:content    = Get-Content $script:scriptPath -Raw
    }

    It 'exists at repo root' {
        Test-Path $script:scriptPath | Should -BeTrue
    }

    It 'parses without syntax errors' {
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($script:scriptPath, [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
    }

    It 'declares Mandatory MountDir parameter' {
        $script:content | Should -Match '\[Parameter\(Mandatory\)\]\[string\]\$MountDir'
    }

    It 'declares Mandatory SourceDir parameter' {
        $script:content | Should -Match '\[Parameter\(Mandatory\)\]\[string\]\$SourceDir'
    }

    It 'invokes DISM /Unmount-Image /Discard against MountDir' {
        $script:content | Should -Match "dism\.exe.*'/Unmount-Image'.*MountDir"
    }

    It 'invokes DISM /Cleanup-Mountpoints' {
        $script:content | Should -Match "dism\.exe.*'/Cleanup-Mountpoints'"
    }

    It 'deletes MountDir and SourceDir through Remove-Tiny11WorkDir only' {
        # That function checks the marker, runs takeown + icacls when a folder resists, and
        # throws when it stays (Tiny11.Wim.WorkDir.Tests.ps1). No delete of its own here.
        ([regex]::Matches($script:content, 'Remove-Tiny11WorkDir -Path \$MountDir')).Count | Should -BeGreaterOrEqual 1
        ([regex]::Matches($script:content, 'Remove-Tiny11WorkDir -Path \$SourceDir')).Count | Should -Be 1
        $script:content | Should -Not -Match '(?m)^[^#\r\n]*Remove-Item'
    }

    It 'starts no host tool by its bare name (a PATH stand-in would run as administrator)' {
        $script:content | Should -Not -Match "&\s*'?(reg|dism|takeown|icacls)(\.exe)?\b"
    }

    It 'guards takeown/icacls/Remove behind Test-Path MountDir (tolerates clean state)' {
        $script:content | Should -Match 'if \(Test-Path -LiteralPath \$MountDir\)'
    }

    It 'guards SourceDir Remove behind Test-Path (tolerates clean state)' {
        $script:content | Should -Match 'if \(Test-Path -LiteralPath \$SourceDir\)'
    }

    It 'emits cleanup-progress markers via Write-Marker' {
        $script:content | Should -Match "Write-Marker 'cleanup-progress'"
    }

    It 'emits cleanup-complete marker on success path' {
        $script:content | Should -Match "Write-Marker 'cleanup-complete'"
    }

    It 'emits cleanup-error marker in catch block' {
        $script:content | Should -Match "Write-Marker 'cleanup-error'"
    }

    It 'wraps the work in a try/catch so failures surface as cleanup-error not raw exception' {
        $script:content | Should -Match '(?ms)try \{.*\} catch \{'
    }

    It 'exits 0 on success and 1 on error' {
        $script:content | Should -Match 'exit 0'
        $script:content | Should -Match 'exit 1'
    }

    It 'declares optional OutputIso parameter (build-complete safety guard)' {
        $script:content | Should -Match '\[string\]\$OutputIso = '''''
    }

    It 'refuses to run when OutputIso falls inside MountDir or SourceDir' {
        # The defensive guard at the top of the script: if $OutputIso is non-empty
        # and starts with $MountDir or $SourceDir (after path normalization), emit
        # cleanup-error and exit 1 before doing anything destructive.
        $script:content | Should -Match 'StartsWith\(\$normalizedTarget'
        $script:content | Should -Match "Refusing to clean up: output ISO"
    }

    Context '2026-05-11 order-fix: hive-unload + source-last + mount-gone gate' {
        # The first C5a smoke run surfaced two foot-guns:
        #   (1) The pipeline's `reg load HKLM\z*` keeps the host's System process
        #       holding NTUSER.DAT / SOFTWARE / SYSTEM / DEFAULT / COMPONENTS open
        #       inside MountDir, so Remove-Item silently fails on those files
        #       even though no other tool obviously holds them. Fixed by adding
        #       a `reg unload` pass at the top of the script.
        #   (2) The original step order deleted SourceDir unconditionally after
        #       attempting MountDir removal. If DISM unmount didn't actually
        #       succeed (mount still in Invalid state, source.wim still needed
        #       as reference), deleting SourceDir leaves the mount permanently
        #       unrecoverable until reboot. Fixed by gating Remove-Item SourceDir
        #       on a Test-Path MountDir check, with a "reboot required" diagnostic.

        It 'goes over the five zHive mount-key names' {
            # The script has no list of its own: it calls the function of the builds, which
            # goes over $HiveMap. Assert that this one contains each name.
            $hiveKeys = & (Get-Module Tiny11.Hives) { $HiveMap.Keys } | ForEach-Object { "z$_" }
            foreach ($key in @('zCOMPONENTS','zDEFAULT','zNTUSER','zSOFTWARE','zSYSTEM')) {
                $hiveKeys | Should -Contain $key
            }
        }

        It 'unloads EXACTLY the five hives that a build loads (catches expansion drift -- new hive added to the builds but missed in recipe)' {
            # The script has no list of its own: it calls the function of the builds, which
            # goes over $HiveMap. So that is the list to compare with, here and below.
            $script:content | Should -Match 'Dismount-Tiny11AllHives 3>&1'
            $hiveKeys = & (Get-Module Tiny11.Hives) { $HiveMap.Keys } | ForEach-Object { "z$_" } | Sort-Object
            $hiveKeys -join ',' | Should -Be 'zCOMPONENTS,zDEFAULT,zNTUSER,zSOFTWARE,zSYSTEM'
        }

        It 'cleanup script hive list MATCHES the in-UI recipe verbatim (lockstep parity guard)' {
            # Cross-file parity test (the reason this Context exists at all is the
            # C5h-iteration regression where the recipe lacked reg unload while the
            # script had it). Compare the keys in the recipe with the hives that the script
            # unloads through the function of the builds. If they ever diverge, this fires
            # before users hit a divergence in production.
            $appJsPath  = (Resolve-Path (Join-Path $PSScriptRoot '..\ui\app.js')).Path
            $appJs      = Get-Content $appJsPath -Raw
            # Recipe lines look like: 'reg unload HKLM\\zCOMPONENTS',
            $recipeKeys = [regex]::Matches($appJs, "reg unload HKLM\\\\(z[A-Z]+)") |
                ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
            $scriptKeys = & (Get-Module Tiny11.Hives) { $HiveMap.Keys } | ForEach-Object { "z$_" } | Sort-Object
            $recipeKeys -join ',' | Should -Be ($scriptKeys -join ',')
        }

        It 'the in-UI recipe takes the same lock as the builds' {
            $appJs = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../ui/app.js')
            $hives = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../src/Tiny11.Hives.psm1')
            $ofBuilds = [regex]::Match($hives, "\[string\]\`$Name = '([^']+)'").Groups[1].Value
            $ofBuilds | Should -Be 'Global\tiny11options-build'
            [regex]::Match($appJs, 'Threading\.Mutex\(\$false, "([^"]+)"\)').Groups[1].Value.Replace('\\', '\') | Should -Be $ofBuilds
        }

        It 'unloads hives (and never loads one -- defensive against accidental hive mount in the cleanup script)' {
            $script:content | Should -Match '(?m)^[^#\r\n]*Dismount-Tiny11AllHives'
            # No `reg load` call (only references in comments, which use backticks
            # for code spans).
            $script:content | Should -Not -Match "(Invoke-Tiny11RegExe|Invoke-RegCommand)\s+'load'"
            $script:content | Should -Not -Match '(?m)^[^#\r\n]*(?<!Dis)Mount-Tiny11'
        }

        It 'reg unload call site precedes the DISM /Unmount-Image call site (order is load-bearing)' {
            # The actual calls -- NOT the comment references (which appear earlier). The
            # behavior test at the top of this file checks the order as it runs.
            $regIdx     = $script:content.IndexOf('@(Dismount-Tiny11AllHives')
            $unmountIdx = $script:content.IndexOf("@('/Unmount-Image'")
            $regIdx     | Should -BeGreaterThan -1
            $unmountIdx | Should -BeGreaterThan $regIdx
        }

        It 'verifies the DISM mount registry after /Cleanup-Mountpoints (re-runs cleanup if mount still listed)' {
            # Asked through DISM's own list and not its printed text, whose encoding can
            # damage a path.
            $sweep  = $script:content.IndexOf("@('/Cleanup-Mountpoints')")
            $verify = $script:content.IndexOf('if (Test-Tiny11ImageMounted -Path $MountDir)')
            $again  = $script:content.LastIndexOf("@('/Cleanup-Mountpoints')")
            $sweep  | Should -BeGreaterThan -1
            $verify | Should -BeGreaterThan $sweep
            $again  | Should -BeGreaterThan $verify
        }

        It 'removes MountDir BEFORE SourceDir (source-last) -- source.wim must remain available for DISM unmount' {
            $mountRemove  = $script:content.LastIndexOf('Remove-Tiny11WorkDir -Path $MountDir')
            $sourceRemove = $script:content.IndexOf('Remove-Tiny11WorkDir -Path $SourceDir')
            $mountRemove  | Should -BeGreaterThan -1
            $sourceRemove | Should -BeGreaterThan $mountRemove
        }

        It 'gates SourceDir removal on MountDir being gone (post-removal mount-gone check)' {
            # Remove-Tiny11WorkDir throws when the dir is still present (kernel handles held
            # by the wimmount driver), so the script ends there WITHOUT deleting SourceDir.
            $script:content | Should -Match '(?ms)try \{ Remove-Tiny11WorkDir -Path \$MountDir \}\s*catch \{ throw [^\r\n]*\$rebootRequired'
        }

        It 'emits a REBOOT REQUIRED cleanup-error when mount removal failed' {
            $script:content | Should -Match "REBOOT REQUIRED"
        }

        It 'reboot-required diagnostic explains why SourceDir was preserved' {
            $script:content | Should -Match "SourceDir.*preserved"
        }
    }
}
