Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Core'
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
        # What the second way does: fail, work, or only say that it worked.
        $script:locked = 'fails'
        Mock -CommandName 'Invoke-LockedKeyDelete' -ModuleName 'Tiny11.Actions.ScheduledTask' -MockWith {
            $key = 'HKLM\' + ($Names -join '\')
            if ($script:locked -eq 'fails') { throw 'Access is denied' }
            if ($script:locked -eq 'works') { foreach ($k in @($script:keys | Where-Object { $_ -eq $key -or $_.StartsWith("$key\") })) { $null = $script:keys.Remove($k) } }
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
    It 'removes what Windows refuses to delete, without a warning, and leaves the folder above and other tasks' {
        $script:refuse = '*'
        $script:locked = 'works'
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/WER/Queue'; recurse=$false } -ScratchDir $script:tmp -WarningVariable w -WarningAction SilentlyContinue
        $w | Should -BeNullOrEmpty
        @($script:keys | Where-Object { $_ -match 'WER\\Queue|3333' }) | Should -BeNullOrEmpty
        $script:keys.Count | Should -Be 7
        $script:keys | Should -Contain "$script:cache\Tree\Microsoft\Windows\WER"
        $script:keys | Should -Contain "$script:cache\Tasks\{11111111-1111-1111-1111-111111111111}"
    }
    It 'takes the second way only for a key that the plain delete left' {
        $script:refuse = '*\Tasks\*'
        $script:locked = 'works'
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/CEIP'; recurse=$true } -ScratchDir $script:tmp
        @($script:keys | Where-Object { $_ -match 'CEIP|1111|2222' }) | Should -BeNullOrEmpty
        Should -Invoke -CommandName 'Invoke-LockedKeyDelete' -ModuleName 'Tiny11.Actions.ScheduledTask' -Times 2 -Exactly
        Should -Invoke -CommandName 'Invoke-LockedKeyDelete' -ModuleName 'Tiny11.Actions.ScheduledTask' -Times 2 -Exactly -ParameterFilter { $Names[-2] -eq 'Tasks' }
    }
    It 'warns once, with the task and the key, about a key that stays, and goes on (the delete <Locked>)' -ForEach @(@{ Locked = 'fails'; Reason = 'Access is denied' }, @{ Locked = 'says it worked'; Reason = '' }) {
        $script:refuse = '*\Tasks\*'
        $script:locked = $Locked
        Invoke-ScheduledTaskAction -Action @{ type='scheduled-task'; op='remove'; path='Microsoft/Windows/WER/Queue'; recurse=$false } -ScratchDir $script:tmp -WarningVariable w -WarningAction SilentlyContinue
        @($w).Count | Should -Be 1
        "$w" | Should -BeLike "*'Microsoft\Windows\WER\Queue' is still registered*$script:cache\Tasks\{33333333-3333-3333-3333-333333333333}*$Reason*"
        $script:keys | Should -Not -Contain "$script:cache\Tree\Microsoft\Windows\WER\Queue"     # the key after it
    }
    It 'removes the whole list of a Core build the same way' {
        $script:refuse = '*'
        $script:locked = 'works'
        $targets = @(Get-Tiny11CoreScheduledTaskTargets)
        $targets.Count | Should -BeGreaterThan 0
        $number = 0
        foreach ($t in $targets) {
            $number++
            $id = '{{44444444-4444-4444-4444-{0:d12}}}' -f $number
            $task = "$script:cache\Tree\$($t.RelPath)$(if ($t.Recurse) { '\A task' })"
            $script:ids[$task] = $id
            $script:keys.Add($task)
            $script:keys.Add("$script:cache\Tasks\$id")
            $script:keys.Add("$script:cache\Plain\$id")
        }
        foreach ($t in $targets) { Remove-Tiny11OfflineTaskRegistration -RelPath $t.RelPath -WarningVariable +w -WarningAction SilentlyContinue }
        $w | Should -BeNullOrEmpty
        @($script:keys | Where-Object { $_ -match '4444' }) | Should -BeNullOrEmpty
        foreach ($t in $targets) { @($script:keys | Where-Object { $_.StartsWith("$script:cache\Tree\$($t.RelPath)") }) | Should -BeNullOrEmpty }
        $script:keys.Count | Should -Be 9     # the tasks of the other rows
    }
    It 'refuses the key <Key> before it opens anything' -ForEach @(
        @{ Key = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tasks\{33333333-3333-3333-3333-333333333333}' }
        @{ Key = 'HKLM\zSYSTEM\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tasks\{33333333-3333-3333-3333-333333333333}' }
        @{ Key = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache' }
        @{ Key = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree' }
        @{ Key = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\' }
        @{ Key = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Other\Queue' }
        @{ Key = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCacheOther\Tree\Queue' }
    ) {
        $script:locked = 'works'
        { & (Get-Module Tiny11.Actions.ScheduledTask) { param($Key) Remove-LockedTaskKey -Key $Key } $Key } | Should -Throw '*nothing was done*'
        Should -Invoke -CommandName 'Invoke-LockedKeyDelete' -ModuleName 'Tiny11.Actions.ScheduledTask' -Times 0 -Exactly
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

Describe 'Deleting a key that reg.exe cannot delete' {
    # The code that calls Windows, with a small registry in memory in the place of Windows. It
    # refuses every open that asks for more than to read and to delete, as Windows does for the keys
    # of an image. It follows a link unless the open says not to, and deletes no key that is still
    # open or has others below it. It knows no function for rights, so code that wants one does not compile.
    BeforeAll {
        $code = & (Get-Module Tiny11.Actions.ScheduledTask) { $script:LockedKeyCode }
        $standIn = @'
namespace Tiny11Test
{
    public static class Native
    {
        public static List<string> Keys = new List<string>();
        public static List<string> Links = new List<string>();
        public static List<string> Asked = new List<string>();
        public static List<string> AskedFor = new List<string>();
        public static Dictionary<long, string> Open = new Dictionary<long, string>();
        public static string Refuse, Stays;
        static long last = 100;

        static string At(IntPtr key) { return key.ToInt64() == unchecked((int)0x80000002) ? "" : Open[key.ToInt64()] + "\\"; }
        static IntPtr Add(string what) { Open[++last] = what; return new IntPtr(last); }
        public static int RegCloseKey(IntPtr key) { return Open.Remove(key.ToInt64()) ? 0 : 6; }
        public static int RegOpenKeyEx(IntPtr parent, string name, int options, int access, out IntPtr key)
        {
            key = IntPtr.Zero;
            string path = At(parent) + name;
            Asked.Add(path);
            AskedFor.Add(path + " 0x" + access.ToString("x"));
            if ((access & ~0x30019) != 0 || path == Refuse) return 5;
            if (!Keys.Contains(path)) return 2;
            key = Add(Links.Contains(path) && (options & 8) == 0 ? "behind the link" : path);
            return 0;
        }
        public static int RegQueryValueEx(IntPtr key, string name, IntPtr reserved, out int type, IntPtr data, IntPtr size)
        {
            type = 6;
            return name == "SymbolicLinkValue" && Links.Contains(Open[key.ToInt64()]) ? 0 : 2;
        }
        public static int RegEnumKeyEx(IntPtr key, int index, StringBuilder name, ref int length, IntPtr reserved, IntPtr type, IntPtr typeLength, IntPtr written)
        {
            foreach (string k in Keys)
            {
                if (!k.StartsWith(At(key)) || k.Substring(At(key).Length).Contains("\\") || index-- > 0) continue;
                name.Append(k.Substring(At(key).Length));
                return 0;
            }
            return 259;
        }
        public static int RegDeleteKeyEx(IntPtr parent, string name, int view, int reserved)
        {
            string path = At(parent) + name;
            if (view != 0x0100 || reserved != 0) return 87;
            if (path == Stays || Open.ContainsValue(path)) return 5;
            foreach (string k in Keys) if (k.StartsWith(path + "\\")) return 5;
            return Keys.Remove(path) ? 0 : 2;
        }
    }
}
'@
        $code = $code.Replace('namespace Tiny11', 'namespace Tiny11Test')
        Add-Type -TypeDefinition ($code + $standIn) -ErrorAction Stop
    }
    BeforeEach {
        $script:native = [Tiny11Test.Native]
        $native::Keys.Clear(); $native::Links.Clear(); $native::Asked.Clear(); $native::AskedFor.Clear(); $native::Open.Clear()
        $native::Refuse = $null; $native::Stays = $null
        foreach ($k in 'z', 'z\Tree', 'z\Tree\CEIP', 'z\Tree\CEIP\One', 'z\Tree\CEIP\Two', 'z\Tree\CEIP\Two\Deep', 'z\Tree\CEIP2', 'z\Tree\WER', 'z\Tree\WER\Queue') { $native::Keys.Add($k) }
    }
    AfterEach {
        $native::Open.Count | Should -Be 0 -Because 'an open handle would keep the hive loaded'
    }
    It 'deletes the key with everything below it, and nothing else' {
        [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'CEIP'))
        $native::Keys | Should -Be @('z', 'z\Tree', 'z\Tree\CEIP2', 'z\Tree\WER', 'z\Tree\WER\Queue')
    }
    It 'does nothing for a key that is not there' {
        [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'Ghost', 'One'))
        $native::Keys.Count | Should -Be 9
    }
    It 'stops at a registry link on the way, and opens nothing behind it' {
        $native::Links.Add('z\Tree')
        { [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'CEIP')) } | Should -Throw '*link*'
        $native::Keys.Count | Should -Be 9
        $native::Asked | Should -Be @('z', 'z\Tree')
    }
    It 'stops with an error, and closes everything, when a key below cannot be opened' {
        $native::Refuse = 'z\Tree\CEIP\Two\Deep'
        $e = { [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'CEIP')) } | Should -Throw -PassThru
        $e.Exception.GetBaseException().NativeErrorCode | Should -Be 5
        $native::Keys | Should -Contain 'z\Tree\CEIP\Two\Deep'
    }
    It 'asks for read access on the way, and for read and delete access alone where it deletes' {
        [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'CEIP'))
        $native::AskedFor | Should -Be @('z 0x20019', 'z\Tree 0x20019', 'z\Tree\CEIP 0x30019', 'z\Tree\CEIP\One 0x30019', 'z\Tree\CEIP\Two 0x30019', 'z\Tree\CEIP\Two\Deep 0x30019')
    }
    It 'ends at a registry link that is <What>, deletes neither the link nor what has it below, and opens nothing behind it' -ForEach @(
        @{ What = 'the key itself'; Link = 'z\Tree\CEIP'; Asked = @('z', 'z\Tree', 'z\Tree\CEIP'); Left = 9 }
        @{ What = 'below the key';  Link = 'z\Tree\CEIP\Two'; Asked = @('z', 'z\Tree', 'z\Tree\CEIP', 'z\Tree\CEIP\One', 'z\Tree\CEIP\Two'); Left = 8 }     # One came before it
    ) {
        $native::Links.Add($Link)
        { [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'CEIP')) } | Should -Throw '*link*'
        $native::Keys | Should -Contain $Link
        $native::Keys | Should -Contain 'z\Tree\CEIP'
        $native::Keys.Count | Should -Be $Left
        $native::Asked | Should -Be $Asked
    }
    It 'stops with an error, and closes everything, when Windows refuses to delete a key below' {
        $native::Stays = 'z\Tree\CEIP\Two\Deep'
        $e = { [Tiny11Test.LockedKey]::Delete(@('z', 'Tree', 'CEIP')) } | Should -Throw -PassThru
        $e.Exception.GetBaseException().NativeErrorCode | Should -Be 5
        foreach ($k in 'z\Tree\CEIP', 'z\Tree\CEIP\Two', 'z\Tree\CEIP\Two\Deep') { $native::Keys | Should -Contain $k }
    }
    It 'leaves a key that Windows refuses to <Way> with one warning that names the task and the key, and goes on' -ForEach @(@{ Way = 'open' }, @{ Way = 'delete' }) {
        # The app's function with the code above, and a reg.exe that may look but not delete.
        $cache = 'zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache'
        $id = '{33333333-3333-3333-3333-333333333333}'
        $native::Keys.Clear()
        foreach ($path in "$cache\Tree\Microsoft\Windows\WER\Queue", "$cache\Tasks\$id", "$cache\Plain\$id") {
            $names = $path.Split('\')
            foreach ($i in 1..$names.Count) { $k = $names[0..($i - 1)] -join '\'; if (-not $native::Keys.Contains($k)) { $native::Keys.Add($k) } }
        }
        Mock -CommandName 'Invoke-LockedKeyDelete' -ModuleName 'Tiny11.Actions.ScheduledTask' -MockWith { [Tiny11Test.LockedKey]::Delete($Names) }
        Mock -CommandName 'Invoke-Tiny11RegExe' -ModuleName 'Tiny11.Actions.ScheduledTask' -MockWith {
            $there = [Tiny11Test.Native]::Keys.Contains(($RegArgs[1] -replace '^HKLM\\', ''))
            [pscustomobject]@{ ExitCode = [int](-not $there -or $RegArgs[0] -eq 'delete'); Output = @(if ($RegArgs -contains '/s') { '    Id    REG_SZ    {33333333-3333-3333-3333-333333333333}' }) }
        }
        if ($Way -eq 'open') { $native::Refuse = "$cache\Plain\$id" } else { $native::Stays = "$cache\Plain\$id" }
        Remove-Tiny11OfflineTaskRegistration -RelPath 'Microsoft\Windows\WER\Queue' -WarningVariable w -WarningAction SilentlyContinue
        @($w).Count | Should -Be 1
        "$w" | Should -BeLike "*'Microsoft\Windows\WER\Queue' is still registered*HKLM\$cache\Plain\$id could not be deleted. ?*"     # and a reason
        $native::Keys | Should -Contain "$cache\Plain\$id"
        $native::Keys | Should -Not -Contain "$cache\Tasks\$id"
        $native::Keys | Should -Not -Contain "$cache\Tree\Microsoft\Windows\WER\Queue"
        $native::Keys | Should -Contain "$cache\Tree\Microsoft\Windows\WER"
    }
    It 'calls only documented registry functions of Windows, and none for rights' {
        $windows = & (Get-Module Tiny11.Actions.ScheduledTask) { $script:LockedKeyWindows }
        $calls = @([regex]::Matches($windows, '\[DllImport\("([^"]+)"(?:, EntryPoint = "(\w+)")?[^\]]*\]\s+public static extern \w+ (\w+)') | ForEach-Object { "$($_.Groups[1].Value) $(if ($_.Groups[2].Success) { $_.Groups[2].Value } else { $_.Groups[3].Value })" })
        $calls.Count | Should -Be ([regex]::Matches($windows, 'DllImport').Count)
        $calls | Sort-Object | Should -Be @('advapi32.dll RegCloseKey', 'advapi32.dll RegDeleteKeyExW', 'advapi32.dll RegEnumKeyExW', 'advapi32.dll RegOpenKeyExW', 'advapi32.dll RegQueryValueExW')
    }
    It 'is written in the C# of Windows PowerShell 5.1' {
        $code, $windows = & (Get-Module Tiny11.Actions.ScheduledTask) { $script:LockedKeyCode; $script:LockedKeyWindows }
        { Add-Type -TypeDefinition (($code + $windows).Replace('namespace Tiny11', 'namespace Tiny11As5')) -CompilerOptions '/langversion:5' -ErrorAction Stop } | Should -Not -Throw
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
