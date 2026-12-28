Set-StrictMode -Version 3.0

# End-to-end test for tiny11-profile-validate.ps1 -- runs the actual script
# against the real catalog/catalog.json + src/* layout, mirrors what the
# C# launcher does via PwshRunner. Catches path-resolution bugs (cf. B4
# from the Path C audit) that a pure-module test of Import-Tiny11Selections
# would miss because the script's own $PSCommandPath -> $RepoRoot logic
# never gets exercised.

BeforeAll {
    $script:ValidatorScript = Join-Path $PSScriptRoot '..\tiny11-profile-validate.ps1'

    function script:Invoke-ProfileValidator([string]$ProfilePath) {
        $stdout = & powershell.exe -ExecutionPolicy Bypass -NoProfile -File $script:ValidatorScript -ProfilePath $ProfilePath 2>&1
        @{
            ExitCode = $LASTEXITCODE
            # Last non-empty line is always the JSON envelope; earlier lines may be
            # PowerShell warning streams (e.g. import-module verbose).
            Json = $stdout | Where-Object { $_ -and $_.ToString().Trim() } | Select-Object -Last 1
        }
    }

    function script:New-TempProfile([string]$Json) {
        $path = Join-Path $env:TEMP "tiny11-profile-validate-test-$([guid]::NewGuid().ToString('N')).json"
        [System.IO.File]::WriteAllText($path, $Json, [System.Text.UTF8Encoding]::new($false))
        $path
    }
}

Describe "tiny11-profile-validate.ps1" {

    It "emits ok=true and flattens selections to {id: state} on a valid profile" {
        # 'remove-edge' / 'remove-clipchamp' are real catalog items; values
        # 'apply' / 'skip' are valid states.
        $profile = New-TempProfile '{"version": 1, "selections": {"remove-edge": "apply", "remove-clipchamp": "skip"}}'
        try {
            $r = Invoke-ProfileValidator $profile
            $r.ExitCode | Should -Be 0
            $obj = $r.Json | ConvertFrom-Json
            $obj.ok | Should -BeTrue
            # Catalog has ~74 items; New-Tiny11Selections fills in defaults for any
            # the profile didn't override, so the flat output covers all of them.
            $propCount = @($obj.selections.PSObject.Properties).Count
            $propCount | Should -BeGreaterThan 50
            $obj.selections.'remove-edge' | Should -Be 'apply'
            $obj.selections.'remove-clipchamp' | Should -Be 'skip'
        } finally {
            Remove-Item $profile -Force -ErrorAction SilentlyContinue
        }
    }

    It "emits ok=false with message on invalid state value" {
        # 'aplly' is the typo case the user might make. Import-Tiny11Selections
        # rejects with: "Selection state for '<id>' must be 'apply' or 'skip', got: aplly"
        $profile = New-TempProfile '{"version": 1, "selections": {"remove-edge": "aplly"}}'
        try {
            $r = Invoke-ProfileValidator $profile
            $r.ExitCode | Should -Be 1
            $obj = $r.Json | ConvertFrom-Json
            $obj.ok | Should -BeFalse
            $obj.message | Should -Match 'aplly'
        } finally {
            Remove-Item $profile -Force -ErrorAction SilentlyContinue
        }
    }

    It "emits ok=false on missing profile file" {
        $r = Invoke-ProfileValidator (Join-Path $env:TEMP "definitely-does-not-exist-$([guid]::NewGuid().ToString('N')).json")
        $r.ExitCode | Should -Be 1
        $obj = $r.Json | ConvertFrom-Json
        $obj.ok | Should -BeFalse
        $obj.message | Should -Match 'Profile not found'
    }

    It "emits ok=false on profile with version != 1" {
        $profile = New-TempProfile '{"version": 99, "selections": {}}'
        try {
            $r = Invoke-ProfileValidator $profile
            $r.ExitCode | Should -Be 1
            $obj = $r.Json | ConvertFrom-Json
            $obj.ok | Should -BeFalse
            $obj.message | Should -Match 'version'
        } finally {
            Remove-Item $profile -Force -ErrorAction SilentlyContinue
        }
    }

    It "emits ok=false naming every item ID the catalog does not have" {
        # Before, 'remove-egde' was ignored, so remove-edge kept its default and Edge was removed.
        $profile = New-TempProfile '{"version": 1, "selections": {"remove-egde": "skip", "remove-clipchamp": "skip", "no-such-item": "apply"}}'
        try {
            $r = Invoke-ProfileValidator $profile
            $r.ExitCode | Should -Be 1
            $obj = $r.Json | ConvertFrom-Json
            $obj.ok | Should -BeFalse
            $obj.message | Should -Match 'no-such-item, remove-egde$'
            $obj.PSObject.Properties.Name | Should -Not -Contain 'selections'
        } finally {
            Remove-Item $profile -Force -ErrorAction SilentlyContinue
        }
    }

    It "loads a profile whose file name holds brackets" {
        $path = Join-Path $env:TEMP "tiny11-profile[x64]-$([guid]::NewGuid().ToString('N')).json"
        [System.IO.File]::WriteAllText($path, '{"version": 1, "selections": {"remove-edge": "skip"}}')
        try {
            $r = Invoke-ProfileValidator $path
            $obj = $r.Json | ConvertFrom-Json
            $obj.ok | Should -BeTrue
            $obj.selections.'remove-edge' | Should -Be 'skip'
        } finally {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe "Replies to the launcher are pure ASCII" {
    # The two sides use different code pages, so anything else arrives damaged. The names are built from code points,
    # because this file is ASCII too.
    It "<script> escapes the name <label>" -ForEach @(
        foreach ($s in @(@{ script = 'tiny11-profile-validate.ps1'; parameter = '-ProfilePath' }, @{ script = 'tiny11-iso-validate.ps1'; parameter = '-IsoPath' })) {
            foreach ($n in @(@{ label = 'Jose with an accent'; codes = 0x4A, 0x6F, 0x73, 0xE9 }, @{ label = 'Juergen with an umlaut'; codes = 0x4A, 0xFC, 0x72, 0x67, 0x65, 0x6E },
                             @{ label = 'Yamada in Japanese'; codes = 0x5C71, 0x7530 }, @{ label = 'an emoji'; codes = 0xD83D, 0xDE00 })) {
                $s + $n
            }
        }
    ) {
        $name = -join ($codes | ForEach-Object { [char]$_ })
        $path = "C:\Users\$name\missing.iso"
        $stdout = & powershell.exe -ExecutionPolicy Bypass -NoProfile -File (Join-Path $PSScriptRoot "..\$script") $parameter $path 2>&1
        $line = [string]($stdout | Where-Object { $_ -and $_.ToString().Trim() } | Select-Object -Last 1)
        $line | Should -Match '^[\x20-\x7E]+$'
        ($line | ConvertFrom-Json).message | Should -BeExactly "$(if ($script -like '*profile*') { 'Profile' } else { 'ISO' }) not found: $path"
    }
}

# The launcher's other validation script. Only its own file check is under test, so the file need not be a real ISO.
Describe "tiny11-iso-validate.ps1" {
    It "takes <Form> for a drive and not for a file" -ForEach @(@{ Form = 'a bare letter'; End = '' }, @{ Form = 'a letter with a colon'; End = ':' }, @{ Form = 'a root'; End = ':\' }) {
        $used = @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) })
        $letter = 'QRTUVWXY'.ToCharArray() | Where-Object { "$_" -notin $used } | Select-Object -First 1
        $letter | Should -Not -BeNullOrEmpty -Because 'this test needs a drive letter that is not in use'
        $stdout = & powershell.exe -ExecutionPolicy Bypass -NoProfile -File (Join-Path $PSScriptRoot '..\tiny11-iso-validate.ps1') -IsoPath "$letter$End" 2>&1
        $obj = $stdout | Where-Object { $_ -and $_.ToString().Trim() } | Select-Object -Last 1 | ConvertFrom-Json
        $obj.ok | Should -BeFalse
        $obj.message | Should -BeLike "Drive ${letter}: does not contain*"
    }
    It "finds an ISO whose file name holds brackets" {
        $path = Join-Path $env:TEMP "Win11[x64]-$([guid]::NewGuid().ToString('N')).iso"
        [System.IO.File]::WriteAllText($path, 'not an ISO')
        try {
            $script = Join-Path $PSScriptRoot '..\tiny11-iso-validate.ps1'
            $stdout = & powershell.exe -ExecutionPolicy Bypass -NoProfile -File $script -IsoPath $path 2>&1
            $obj = $stdout | Where-Object { $_ -and $_.ToString().Trim() } | Select-Object -Last 1 | ConvertFrom-Json
            $obj.ok | Should -BeFalse
            $obj.message | Should -Not -Match 'ISO not found'
        } finally {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}
