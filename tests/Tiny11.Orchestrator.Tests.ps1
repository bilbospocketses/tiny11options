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
