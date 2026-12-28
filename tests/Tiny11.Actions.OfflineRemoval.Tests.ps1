Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Actions'

Describe 'Invoke-Takeown / Invoke-Icacls' {
    BeforeEach {
        $script:exit = 0
        Mock -CommandName 'Get-Tiny11TakeownYes' -ModuleName 'Tiny11.Actions.Filesystem' -MockWith { 'J' }
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.Filesystem' -MockWith {
            [pscustomobject]@{ ExitCode = $script:exit; Output = @('some text', 'last line') }
        }
    }
    It 'answers takeown in the language of the build PC and gives the files to Administrators' {
        Invoke-Takeown -Path 'S/x' -Recurse $true
        Should -Invoke -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.Filesystem' -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'takeown.exe' -and ($Arguments -join ' ') -eq '/F S/x /A /R /SKIPSL /D J'
        }
    }
    It 'passes no /D without /R (takeown refuses it)' {
        Invoke-Takeown -Path 'S/x' -Recurse $false
        Should -Invoke -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.Filesystem' -Times 1 -Exactly -ParameterFilter {
            ($Arguments -join ' ') -eq '/F S/x /A'
        }
    }
    It 'grants to the Administrators group by SID, never by its English name' {
        Invoke-Icacls -Path 'S/x' -Recurse $true
        Should -Invoke -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.Filesystem' -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'icacls.exe' -and ($Arguments -join ' ') -eq 'S/x /grant *S-1-5-32-544:(F) /T /L /C'
        }
    }
    It 'reports a non-zero exit of either tool' {
        $script:exit = 5
        Invoke-Takeown -Path 'S/x' -Recurse $true -WarningVariable w1 -WarningAction SilentlyContinue
        Invoke-Icacls  -Path 'S/x' -WarningVariable w2 -WarningAction SilentlyContinue
        "$w1" | Should -Match 'takeown.*S/x.*exit 5.*last line'
        "$w2" | Should -Match 'icacls.*S/x.*exit 5.*last line'
    }
}

Describe 'Invoke-FilesystemAction: paths and leftovers' {
    BeforeAll { $script:tmp = New-TempScratchDir }
    AfterAll  { Remove-TempScratchDir -Path $script:tmp }
    It 'removes a folder whose scratch path contains [ ]' {
        $scratch = Join-Path $script:tmp '[iso] work'
        New-Item -ItemType Directory -Path (Join-Path $scratch 'somedir') | Out-Null
        Invoke-FilesystemAction -Action @{ type='filesystem'; op='remove'; path='somedir'; recurse=$true } -ScratchDir $scratch
        Test-Path -LiteralPath (Join-Path $scratch 'somedir') | Should -BeFalse
    }
    It 'warns when the item is still there afterwards' {
        New-Item -ItemType Directory -Path (Join-Path $script:tmp 'stuck') | Out-Null
        Mock -CommandName 'Remove-Item' -MockWith { } -ModuleName 'Tiny11.Actions.Filesystem'
        Invoke-FilesystemAction -Action @{ type='filesystem'; op='remove'; path='stuck'; recurse=$true } -ScratchDir $script:tmp -WarningVariable w -WarningAction SilentlyContinue
        "$w" | Should -Match 'stuck.*could not be removed'
    }
}

Describe 'Get-ProvisionedAppxPackagesFromImage' {
    BeforeEach { Clear-Tiny11AppxPackageCache }
    It 'reads the package names from the dism listing' {
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.ProvisionedAppx' -MockWith {
            [pscustomobject]@{ ExitCode = 0; Output = @('DisplayName : A', 'PackageName : A_1.0_neutral', '', 'PackageName : B_2.0_x64') }
        }
        Get-ProvisionedAppxPackagesFromImage -ScratchDir 'C:\s' | Should -Be @('A_1.0_neutral', 'B_2.0_x64')
    }
    It 'throws when dism fails, and does not remember an empty list' {
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.ProvisionedAppx' -MockWith {
            [pscustomobject]@{ ExitCode = 1726; Output = @('Error: 1726', 'The remote procedure call failed.') }
        }
        { Get-ProvisionedAppxPackagesFromImage -ScratchDir 'C:\s' } | Should -Throw -ExpectedMessage '*Get-ProvisionedAppxPackages*exit 1726*remote procedure call*'
        { Get-ProvisionedAppxPackagesFromImage -ScratchDir 'C:\s' } | Should -Throw
    }
}

Describe 'Invoke-RegistryAction op=remove on an absent key' {
    BeforeEach { Mock -CommandName 'Invoke-RegCommand' -MockWith { throw 'reg.exe failed (exit 1): FEHLER: Zugriff verweigert' } -ModuleName 'Tiny11.Actions.Registry' }
    It 'is a no-op decided by the exit code of reg query, not by localized text' {
        Mock -CommandName 'Invoke-Tiny11RegExe' -ModuleName 'Tiny11.Actions.Registry' -MockWith { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        { Invoke-RegistryAction -Action @{ type='registry'; op='remove'; hive='SOFTWARE'; key='Gone' } -ScratchDir 'C:\s' } | Should -Not -Throw
        Should -Invoke -CommandName 'Invoke-Tiny11RegExe' -ModuleName 'Tiny11.Actions.Registry' -Times 1 -Exactly -ParameterFilter {
            $RegArgs[0] -eq 'query' -and $RegArgs[1] -eq 'HKLM\zSOFTWARE\Gone'
        }
        Should -Invoke -CommandName 'Invoke-RegCommand' -ModuleName 'Tiny11.Actions.Registry' -Times 0 -Exactly
    }
    It 'fails when a key that is there cannot be deleted' {
        Mock -CommandName 'Invoke-Tiny11RegExe' -ModuleName 'Tiny11.Actions.Registry' -MockWith { [pscustomobject]@{ ExitCode = 0; Output = @() } }
        { Invoke-RegistryAction -Action @{ type='registry'; op='remove'; hive='SOFTWARE'; key='Locked' } -ScratchDir 'C:\s' } | Should -Throw '*Zugriff*'
    }
}

Describe 'Invoke-ScheduledTaskAction clears the offline task registration' {
    # Task Scheduler reads its tasks from TaskCache in the SOFTWARE hive, not from the XML
    # files. A stand-in for reg.exe keeps the keys of an offline hive in memory.
    BeforeAll { $script:tmp = New-TempScratchDir }
    AfterAll  { Remove-TempScratchDir -Path $script:tmp }
    BeforeEach {
        $cache = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache'
        $script:cache = $cache
        $script:ids = @{
            "$cache\Tree\Microsoft\Windows\CEIP\Consolidator" = '{11111111-1111-1111-1111-111111111111}'
            "$cache\Tree\Microsoft\Windows\CEIP\UsbCeip"      = '{22222222-2222-2222-2222-222222222222}'
            "$cache\Tree\Microsoft\Windows\WER\Queue"         = '{33333333-3333-3333-3333-333333333333}'
        }
        $script:keys = [System.Collections.Generic.List[string]]::new()
        foreach ($k in @("$cache\Tree\Microsoft\Windows\CEIP", "$cache\Tree\Microsoft\Windows\WER") + @($script:ids.Keys)) { $script:keys.Add($k) }
        foreach ($id in $script:ids.Values) { $script:keys.Add("$cache\Tasks\$id") }
        $script:keys.Add("$cache\Plain\{11111111-1111-1111-1111-111111111111}")
        $script:refuse = $null
        Mock -CommandName 'Invoke-Tiny11RegExe' -ModuleName 'Tiny11.Actions.ScheduledTask' -MockWith {
            $verb, $key = $RegArgs[0], $RegArgs[1]
            $under = @($script:keys | Where-Object { $_ -eq $key -or $_.StartsWith("$key\") })
            $code = 0; $out = @()
            if (-not $under) { $code = 1 }
            elseif ($verb -eq 'query' -and $RegArgs -contains '/s') {
                foreach ($k in $under) { if ($script:ids.ContainsKey($k)) { $out += @($k, "    Id    REG_SZ    $($script:ids[$k])", '') } }
                if (-not $out) { $code = 1 }
            }
            elseif ($verb -eq 'delete') {
                if ($script:refuse -and $key -like $script:refuse) { $code = 1 } else { foreach ($k in $under) { $null = $script:keys.Remove($k) } }
            }
            [pscustomobject]@{ ExitCode = $code; Output = $out }
        }
    }
    It 'removes a folder with every task in it, and leaves other tasks alone' {
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/CEIP'; recurse=$true } -ScratchDir $script:tmp
        @($script:keys | Where-Object { $_ -match 'CEIP|1111|2222' }) | Should -BeNullOrEmpty
        $script:keys | Should -Contain "$script:cache\Tree\Microsoft\Windows\WER\Queue"
        $script:keys | Should -Contain "$script:cache\Tasks\{33333333-3333-3333-3333-333333333333}"
    }
    It 'removes one task by its path, although its XML file is already gone' {
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/WER/Queue'; recurse=$false } -ScratchDir $script:tmp
        @($script:keys | Where-Object { $_ -match 'WER\\Queue|3333' }) | Should -BeNullOrEmpty
        $script:keys | Should -Contain "$script:cache\Tasks\{11111111-1111-1111-1111-111111111111}"
    }
    It 'warns when Windows refuses the delete, and does not stop the build' {
        $script:refuse = '*\Tasks\*'
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/WER/Queue'; recurse=$false } -ScratchDir $script:tmp -WarningVariable w -WarningAction SilentlyContinue
        "$w" | Should -Match 'still registered'
    }
    It 'does nothing, silently, for a task the image does not have' {
        $before = $script:keys.Count
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/Ghost'; recurse=$true } -ScratchDir $script:tmp -WarningVariable w -WarningAction SilentlyContinue
        $script:keys.Count | Should -Be $before
        $w | Should -BeNullOrEmpty
    }
    It 'removes the task XML when the scratch path contains [ ]' {
        $scratch = Join-Path $script:tmp '[iso] work'
        $xml = Join-Path $scratch 'Windows/System32/Tasks/Microsoft/T1'
        New-Item -ItemType File -Path $xml -Force | Out-Null
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/T1'; recurse=$false } -ScratchDir $scratch
        Test-Path -LiteralPath $xml | Should -BeFalse
    }
}

Describe 'Invoke-Tiny11ApplyActions with few items' {
    It 'runs with <Applied> item(s) selected' -ForEach @(@{ Applied = 0 }, @{ Applied = 1 }) {
        # 0: the filter returned $null, and $null.Count throws under StrictMode. 1: Windows
        # PowerShell 5.1 has no Count on a single PSCustomObject.
        Mock -CommandName 'Invoke-Tiny11Action' -MockWith { } -ModuleName 'Tiny11.Actions'
        $catalog = [pscustomobject]@{ Items = @([pscustomobject]@{ id = 'a'; actions = @([pscustomobject]@{ type = 'registry' }) }) }
        $resolved = @{ 'a' = [pscustomobject]@{ ItemId = 'a'; EffectiveState = $(if ($Applied) { 'apply' } else { 'skip' }) } }
        $script:steps = @()
        { Invoke-Tiny11ApplyActions -Catalog $catalog -ResolvedSelections $resolved -ScratchDir 'C:\s' -ProgressCallback { param($p) $script:steps += $p.step } } | Should -Not -Throw
        Should -Invoke -CommandName 'Invoke-Tiny11Action' -ModuleName 'Tiny11.Actions' -Times $Applied -Exactly
        $script:steps.Count | Should -Be $Applied
        if ($Applied) { $script:steps[0] | Should -Match '^1 of 1 ' }
    }
    It 'reports its progress inside the range the pipeline gives it' {
        Mock -CommandName 'Invoke-Tiny11Action' -MockWith { } -ModuleName 'Tiny11.Actions'
        $catalog = [pscustomobject]@{ Items = @('a', 'b' | ForEach-Object { [pscustomobject]@{ id = $_; actions = @() } }) }
        $resolved = @{ a = [pscustomobject]@{ EffectiveState = 'apply' }; b = [pscustomobject]@{ EffectiveState = 'apply' } }
        $script:percents = @()
        Invoke-Tiny11ApplyActions -Catalog $catalog -ResolvedSelections $resolved -ScratchDir 'C:\s' -PercentFrom 20 -PercentTo 70 -ProgressCallback { param($p) $script:percents += $p.percent }
        $script:percents | Should -Be @(45, 70)
    }
}

Describe 'Provisioned-appx listing across several actions' {
    It 'asks DISM once for one image, and leaves a removed package out of the list' {
        Clear-Tiny11AppxPackageCache
        Mock -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.ProvisionedAppx' -MockWith { [pscustomobject]@{ ExitCode = 0; Output = @('PackageName : A.One_1', 'PackageName : B.Two_1') } }
        foreach ($prefix in 'A.One', 'B.Two', 'A.One') { Invoke-ProvisionedAppxAction -Action @{ type='provisioned-appx'; packagePrefix=$prefix } -ScratchDir 'C:\s' }
        Should -Invoke -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.ProvisionedAppx' -Times 1 -Exactly -ParameterFilter { $Arguments -contains '/Get-ProvisionedAppxPackages' }
        Should -Invoke -CommandName 'Invoke-Tiny11HostTool' -ModuleName 'Tiny11.Actions.ProvisionedAppx' -Times 2 -Exactly -ParameterFilter { $Arguments -contains '/Remove-ProvisionedAppxPackage' }
    }
}
