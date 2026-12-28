# Real child processes: both scripts must end here before they ask for administrator rights,
# start another process or touch a file, so the tests are safe on any machine.
Describe 'Scripts that only point to the right program' {
    BeforeAll {
        $script:repo = Split-Path -Parent $PSScriptRoot
        function Invoke-Child {
            param([string]$Script, [string[]]$Arguments = @())
            $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $script:repo $Script) @Arguments 2>&1
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = ($out -join "`n") }
        }
    }
    It 'tiny11maker.ps1 without <Missing> names the app, shows a build with options and fails' -ForEach @(
        @{ Missing = '-Source';   Arguments = @() }
        @{ Missing = '-Source';   Arguments = @('-NonInteractive', '-Edition', 'Windows 11 Pro') }
        @{ Missing = '-Edition';  Arguments = @('-Source', 'C:\w.iso', '-Config', 'p.json') }
    ) {
        $r = Invoke-Child -Script 'tiny11maker.ps1' -Arguments $Arguments
        $r.ExitCode | Should -Be 1
        $r.Text | Should -Match 'tiny11options\.exe'
        $r.Text | Should -Match "Missing: .*$Missing"
        $r.Text | Should -Match 'tiny11maker\.ps1 -Source .* -Edition .* -OutputPath '
        $r.Text | Should -Not -Match 'Restarting'
    }
    It 'tiny11maker.ps1 has no window left' {
        $source = Get-Content -LiteralPath (Join-Path $script:repo 'tiny11maker.ps1') -Raw
        $source | Should -Not -Match 'PresentationFramework|System\.Windows\.Forms|Tiny11\.WebView2|Tiny11\.Bridge|Show-Tiny11Wizard'
    }
    It 'tiny11Coremaker.ps1 says that it does not work, names both replacements and fails' {
        $r = Invoke-Child -Script 'tiny11Coremaker.ps1'
        $r.ExitCode | Should -Be 1
        $r.Text | Should -Match 'does not work'
        $r.Text | Should -Match 'tiny11options\.exe'
        $r.Text | Should -Match 'tiny11Coremaker-from-config\.ps1'
    }
    It 'tiny11Coremaker.ps1 stops before its first other statement' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:repo 'tiny11Coremaker.ps1'), [ref]$null, [ref]$null)
        $statements = @($ast.EndBlock.Statements)
        $exit = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s -is [System.Management.Automation.Language.ExitStatementAst] })
        $exit | Should -BeGreaterThan 0
        $statements[0..($exit - 1)] | ForEach-Object { $_.Extent.Text | Should -Match '^Write-(Host|Output) ' }
    }
}

Describe "Build-RelaunchArgs" {
    It "forwards bound parameters with proper quoting" {
        . "$PSScriptRoot/../tiny11maker.ps1" -Internal
        $bound = [ordered]@{
            Source         = 'C:\some path\Win11.iso'
            Config         = 'profile.json'
            NonInteractive = [switch]$true
        }
        $argString = Build-RelaunchArgs -Bound $bound -ScriptPath 'C:\foo\tiny11maker.ps1'
        $argString | Should -Match '-Source "C:\\some path\\Win11.iso"'
        $argString | Should -Match '-Config "profile.json"'
        $argString | Should -Match '-NonInteractive'
        $argString | Should -Match '-File "C:\\foo\\tiny11maker.ps1"'
    }
    It "serializes array params by repeating the param name (v1.0.8 audit A2)" {
        . "$PSScriptRoot/../tiny11maker.ps1" -Internal
        $bound = @{ Editions = @('Pro', 'Home') }
        $args = Build-RelaunchArgs -Bound $bound -ScriptPath 'x.ps1'
        $args | Should -Match '-Editions "Pro"'
        $args | Should -Match '-Editions "Home"'
    }
    It "escapes embedded double-quote in scalar string values (v1.0.8 audit A2)" {
        . "$PSScriptRoot/../tiny11maker.ps1" -Internal
        $bound = @{ Source = 'C:\path\with"quote.iso' }
        $args = Build-RelaunchArgs -Bound $bound -ScriptPath 'x.ps1'
        # Embedded " is doubled (PS convention for embedded " in "..." strings)
        $args | Should -Match '"C:\\path\\with""quote\.iso"'
    }
    It "doubles a trailing backslash, so it cannot escape the closing quote" {
        . "$PSScriptRoot/../tiny11maker.ps1" -Internal
        $line = Build-RelaunchArgs -Bound ([ordered]@{ Source = 'E:\'; ScratchDir = 'D:\my scratch\\' }) -ScriptPath 'x.ps1'
        $line | Should -BeLike '*-Source "E:\\" -ScratchDir "D:\my scratch\\\\"'
    }
    It "passes the execution policy on to the elevated process" {
        . "$PSScriptRoot/../tiny11maker.ps1" -Internal
        Build-RelaunchArgs -Bound @{} -ScriptPath 'x.ps1' | Should -BeLike '-NoProfile -ExecutionPolicy Bypass -File "x.ps1"*'
    }
}

Describe "Resolve-BoundPath" {
    BeforeAll { . "$PSScriptRoot/../tiny11maker.ps1" -Internal }
    It "makes the path parameters absolute against the current folder and leaves the rest alone" {
        Push-Location $TestDrive
        try {
            $r = Resolve-BoundPath -Bound ([ordered]@{ Source = 'Win11.iso'; Config = 'p.json'; ScratchDir = 'work'; OutputPath = 'out.iso'; Edition = 'Windows 11 Pro'; FastBuild = [switch]$true })
        } finally { Pop-Location }
        foreach ($k in 'Source', 'Config', 'ScratchDir', 'OutputPath') { [System.IO.Path]::IsPathRooted($r[$k]) | Should -BeTrue -Because $k }
        $r.Source  | Should -Be (Join-Path $TestDrive 'Win11.iso')
        $r.Edition | Should -Be 'Windows 11 Pro'
        $r.FastBuild.IsPresent | Should -BeTrue
        @($r.Keys) | Should -Be @('Source', 'Config', 'ScratchDir', 'OutputPath', 'Edition', 'FastBuild')
    }
    It "leaves the drive letter form <Drive> alone" -ForEach @(@{ Drive = 'E' }, @{ Drive = 'e:' }, @{ Drive = 'E:\' }) {
        (Resolve-BoundPath -Bound @{ Source = $Drive }).Source | Should -BeExactly $Drive
    }
}

Describe 'tiny11maker.ps1 started as administrator' {
    It '<Does>' -ForEach @(
        @{ Does = 'mounts a relative -Source by its full path'; Output = @(); Code = 7 }
        @{ Does = 'refuses an output ISO that is the source ISO before it mounts anything'; Output = '-OutputPath', 'Win11.iso'; Code = 1 }
    ) {
        # The script itself with the real ISO module, beside empty ones: it runs in a process of its own,
        # and stops where Windows would mount the ISO, which it does only by the full path.
        $app = Join-Path $TestDrive "app $Code"
        New-Item -ItemType Directory -Path (Join-Path $app 'src') | Out-Null
        $text = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../tiny11maker.ps1')
        $admin = [regex]::Match($text, '(?s)function Test-IsAdmin \{.*?\r?\n\}')
        $admin.Success | Should -BeTrue
        Set-Content -LiteralPath (Join-Path $app 'tiny11maker.ps1') -Value $text.Replace($admin.Value, 'function Test-IsAdmin { $true }')
        foreach ($m in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../src') -Filter '*.psm1') { Set-Content -LiteralPath (Join-Path $app "src/$($m.Name)") -Value '' }
        $iso = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../src/Tiny11.Iso.psm1')
        Set-Content -LiteralPath (Join-Path $app 'src/Tiny11.Iso.psm1') -Value ($iso + '
            function Get-DiskImage { [CmdletBinding()] param($ImagePath) }
            function Mount-DiskImage { [CmdletBinding()] param($ImagePath, [switch]$PassThru) Write-Host "mount=$ImagePath"; exit 7 }')
        Set-Content -LiteralPath (Join-Path $app 'src/Tiny11.Catalog.psm1') -Value 'function Get-Tiny11Catalog { param($Path) }'
        Set-Content -LiteralPath (Join-Path $app 'src/Tiny11.Hives.psm1') -Value 'function Assert-Tiny11NotPwshFromPwsh { param($Script) }'
        $work = Join-Path $TestDrive "where the user is $Code"
        New-Item -ItemType Directory -Path $work | Out-Null
        $shell = if ($IsWindows) { Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' } else { (Get-Process -Id $PID).Path }
        Push-Location -LiteralPath $work
        try { $said = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $app 'tiny11maker.ps1') -Source 'Win11.iso' -Edition 'Windows 11 Pro' @Output 2>&1 | Out-String }
        finally { Pop-Location }
        $LASTEXITCODE | Should -Be $Code -Because $said
        if ($Code -eq 7) { $said | Should -Match ([regex]::Escape("mount=$(Join-Path $work 'Win11.iso')")) }
        else {
            $said | Should -Not -Match 'mount='
            # The console wraps the message, and PowerShell 7 puts "| " before each line of it. Not the whole
            # path: 5.1 writes out a short name such as RUNNER~1 in it.
            ($said -replace '\r?\n\s*\|\s?' -replace '\s') | Should -Match "TheoutputISO'[^']*wheretheuseris1[\\/]Win11\.iso'isthesourceISO'[^']*wheretheuseris1[\\/]Win11\.iso'"
        }
    }
}

Describe 'tiny11maker.ps1 in a pwsh that pwsh started' {
    It 'says so and ends with 1 before it asks for administrator rights' {
        $app = Join-Path $TestDrive 'pwsh from pwsh'
        New-Item -ItemType Directory -Path (Join-Path $app 'src') | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../tiny11maker.ps1') -Destination $app
        foreach ($m in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '../src') -Filter '*.psm1') { Set-Content -LiteralPath (Join-Path $app "src/$($m.Name)") -Value '' }
        # The real module, but for the question who started this process.
        $hives = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../src/Tiny11.Hives.psm1')
        Set-Content -LiteralPath (Join-Path $app 'src/Tiny11.Hives.psm1') -Value ($hives + "`nfunction Test-PwshFromPwsh { `$true }")
        $said = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $app 'tiny11maker.ps1') -Source 'Win11.iso' -Edition 'Windows 11 Pro' 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 1 -Because $said
        # The console wraps the message, and PowerShell 7 puts "| " before each line of it.
        $flat = $said -replace '\r?\n\s*\|\s?' -replace '\s'
        $flat | Should -Match 'pwsh-from-pwshinvocationisnotsupported'
        $flat | Should -Match 'cmd/cpwsh.*-Filetiny11maker\.ps1'
        $said | Should -Not -Match 'Restarting'
    }
}

Describe "Invoke-SelfElevate (v1.0.8 audit A1)" {
    BeforeAll { . "$PSScriptRoot/../tiny11maker.ps1" -Internal }
    It "throws on -NonInteractive self-elevation attempt" {
        $bound = @{ NonInteractive = $true; Source = 'C:\fake.iso' }
        { Invoke-SelfElevate -Bound $bound } | Should -Throw "*requires a pre-elevated session*"
    }
    It "starts Windows PowerShell by its full path, with absolute paths" {
        # Throwing here keeps the function from reaching its `exit`, which would end this run.
        Mock Start-Process { throw "$FilePath|$ArgumentList" }
        $e = { Invoke-SelfElevate -Bound @{ Source = (Join-Path $TestDrive 'w.iso') } } | Should -Throw -PassThru
        $file, $line = "$($e.Exception.Message)" -split '\|', 2
        $file | Should -BeLike '*System32?WindowsPowerShell?v1.0?powershell.exe'
        $line | Should -BeLike "*-Source `"$(Join-Path $TestDrive 'w.iso')`"*"
    }
}
