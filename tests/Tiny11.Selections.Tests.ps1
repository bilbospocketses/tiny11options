Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Catalog'
Import-Tiny11Module -Name 'Tiny11.Selections'

Describe "New-Tiny11Selections" {
    BeforeAll {
        $script:catalog = [pscustomobject]@{
            Version = 1
            Categories = @(@{ id='c1'; displayName='C1'; description='' })
            Items = @(
                @{ id='a'; category='c1'; displayName='A'; default='apply'; runtimeDepsOn=@(); actions=@() },
                @{ id='b'; category='c1'; displayName='B'; default='skip';  runtimeDepsOn=@(); actions=@() },
                @{ id='c'; category='c1'; displayName='C'; default='apply'; runtimeDepsOn=@('a'); actions=@() }
            )
            Path = ''
        }
    }
    It "produces defaults when no overrides" {
        $sel = New-Tiny11Selections -Catalog $script:catalog
        $sel['a'].State | Should -Be 'apply'
        $sel['b'].State | Should -Be 'skip'
        $sel['c'].State | Should -Be 'apply'
    }
    It "refuses an item the catalog does not have, and names every one" {
        { New-Tiny11Selections -Catalog $script:catalog -Overrides @{ 'remove-edg' = 'skip'; a = 'skip'; x = 'apply' } } |
            Should -Throw -ExpectedMessage 'Profile names items that are not in the catalog: remove-edg, x'
    }
    It "applies overrides over defaults" {
        $sel = New-Tiny11Selections -Catalog $script:catalog -Overrides @{ a = 'skip' }
        $sel['a'].State | Should -Be 'skip'
        $sel['b'].State | Should -Be 'skip'
    }
}

Describe "Resolve-Tiny11Selections (reconcile)" {
    BeforeAll {
        $script:catalog = [pscustomobject]@{
            Version = 1
            Categories = @(@{ id='c1'; displayName='C1'; description='' })
            Items = @(
                @{ id='runtime';  category='c1'; displayName='Runtime';  default='apply'; runtimeDepsOn=@();          actions=@() },
                @{ id='consumer'; category='c1'; displayName='Consumer'; default='apply'; runtimeDepsOn=@('runtime'); actions=@() }
            )
            Path = ''
        }
    }
    It "leaves both apply when neither is kept" {
        $sel = New-Tiny11Selections -Catalog $script:catalog
        $resolved = Resolve-Tiny11Selections -Catalog $script:catalog -Selections $sel
        $resolved['runtime'].EffectiveState | Should -Be 'apply'
        $resolved['runtime'].Locked | Should -BeFalse
        $resolved['consumer'].EffectiveState | Should -Be 'apply'
    }
    It "locks the prereq when consumer is kept" {
        $sel = New-Tiny11Selections -Catalog $script:catalog -Overrides @{ consumer = 'skip' }
        $resolved = Resolve-Tiny11Selections -Catalog $script:catalog -Selections $sel
        $resolved['runtime'].EffectiveState | Should -Be 'skip'
        $resolved['runtime'].Locked | Should -BeTrue
        $resolved['runtime'].LockedBy | Should -Contain 'consumer'
    }
    It "unlocks when consumer returns to apply" {
        $sel = New-Tiny11Selections -Catalog $script:catalog -Overrides @{ consumer = 'apply' }
        $resolved = Resolve-Tiny11Selections -Catalog $script:catalog -Selections $sel
        $resolved['runtime'].Locked | Should -BeFalse
    }
}

Describe "Export-/Import-Tiny11Selections" {
    BeforeAll {
        $script:catalog = [pscustomobject]@{
            Version = 1
            Categories = @(@{ id='c1'; displayName='C1'; description='' })
            Items = @(
                @{ id='a'; category='c1'; displayName='A'; default='apply'; runtimeDepsOn=@(); actions=@() },
                @{ id='b'; category='c1'; displayName='B'; default='apply'; runtimeDepsOn=@(); actions=@() }
            )
            Path = ''
        }
        $script:tmp = New-TempScratchDir
    }
    AfterAll { Remove-TempScratchDir -Path $script:tmp }

    It "writes only items that diverge from default" {
        $sel = New-Tiny11Selections -Catalog $script:catalog -Overrides @{ a = 'skip' }
        $path = Join-Path $script:tmp 'profile.json'
        Export-Tiny11Selections -Selections $sel -Catalog $script:catalog -Path $path
        $loaded = Get-Content $path -Raw | ConvertFrom-Json
        $loaded.version | Should -Be 1
        $loaded.selections.PSObject.Properties.Name | Should -Contain 'a'
        $loaded.selections.PSObject.Properties.Name | Should -Not -Contain 'b'
    }
    It "round-trips overrides through Export and Import" {
        $sel = New-Tiny11Selections -Catalog $script:catalog -Overrides @{ a='skip' }
        $path = Join-Path $script:tmp 'rt.json'
        Export-Tiny11Selections -Selections $sel -Catalog $script:catalog -Path $path
        $loaded = Import-Tiny11Selections -Path $path -Catalog $script:catalog
        $loaded['a'].State | Should -Be 'skip'
        $loaded['b'].State | Should -Be 'apply'
    }
}

Describe "Write-Tiny11WholeFile" {
    BeforeEach {
        $script:folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:folder | Out-Null
        $script:file = Join-Path $script:folder 'profile.json'
    }
    It "writes a new file and replaces an old one, and leaves nothing beside it" {
        Write-Tiny11WholeFile -Path $script:file -Text 'a much longer first text'
        Write-Tiny11WholeFile -Path $script:file -Text 'second'
        [System.IO.File]::ReadAllText($script:file) | Should -BeExactly 'second'
        @(Get-ChildItem -LiteralPath $script:folder -Force).Name | Should -Be 'profile.json'
    }
    It "leaves the old file as it was when the write fails half-way" {
        Write-Tiny11WholeFile -Path $script:file -Text 'old'
        $strict = [System.Text.Encoding]::GetEncoding('us-ascii', [System.Text.EncoderFallback]::ExceptionFallback, [System.Text.DecoderFallback]::ExceptionFallback)
        { Write-Tiny11WholeFile -Path $script:file -Text ('new' + [char]0xE9) -Encoding $strict } | Should -Throw
        [System.IO.File]::ReadAllText($script:file) | Should -BeExactly 'old'
        @(Get-ChildItem -LiteralPath $script:folder -Force).Name | Should -Be 'profile.json'
    }
    It "leaves nothing beside a target it cannot replace" {
        New-Item -ItemType Directory -Path $script:file | Out-Null
        { Write-Tiny11WholeFile -Path $script:file -Text 'new' } | Should -Throw
        @(Get-ChildItem -LiteralPath $script:folder -Force).Name | Should -Be 'profile.json'
    }
    It "tries again when the place is taken for a moment" {
        New-Item -ItemType Directory -Path $script:file | Out-Null    # stands in for a file another program has open
        Mock Start-Sleep -ModuleName Tiny11.Selections { [System.IO.Directory]::Delete($script:file) }
        Write-Tiny11WholeFile -Path $script:file -Text 'new'
        [System.IO.File]::ReadAllText($script:file) | Should -BeExactly 'new'
        Should -Invoke Start-Sleep -ModuleName Tiny11.Selections -Times 1 -Exactly
    }
    It "takes a path relative to PowerShell's current folder, with brackets in it" {
        Push-Location -LiteralPath $script:folder
        try { Write-Tiny11WholeFile -Path 'my [x].json' -Text 'new' } finally { Pop-Location }
        [System.IO.File]::ReadAllText((Join-Path $script:folder 'my [x].json')) | Should -BeExactly 'new'
    }
    It "is what a profile and the settings are written with" {
        foreach ($name in 'Tiny11.Selections.psm1', 'Tiny11.WebView2.psm1') {
            $code = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot "../src/$name")
            $code | Should -Match '(?m)^    Write-Tiny11WholeFile -Path \$path '
            $code | Should -Not -Match 'Set-Content|WriteAllText'
        }
    }
}
