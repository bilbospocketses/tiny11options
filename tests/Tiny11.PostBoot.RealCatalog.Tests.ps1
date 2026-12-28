Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# PB-17: the other PostBoot tests match text in small made-up catalogs. This file generates the
# cleanup script from the REAL catalog/catalog.json with every item applied, then checks the
# result as PowerShell: it parses, it holds exactly one call per catalog action in catalog order,
# and every command it names exists. A catalog entry the online emitter rejects, or a helper that
# is renamed in only one place, fails here instead of in a user's build.

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $srcDir = Join-Path $script:repoRoot 'src'
    Import-Module (Join-Path $srcDir 'Tiny11.Catalog.psm1')  -Force -DisableNameChecking
    Import-Module (Join-Path $srcDir 'Tiny11.Actions.psm1')  -Force -DisableNameChecking
    Import-Module (Join-Path $srcDir 'Tiny11.PostBoot.psm1') -Force -DisableNameChecking

    $script:catalog = Get-Tiny11Catalog -Path (Join-Path (Join-Path $script:repoRoot 'catalog') 'catalog.json')
    $script:resolved = @{}
    foreach ($item in $script:catalog.Items) {
        $script:resolved[$item.id] = [pscustomobject]@{ ItemId=$item.id; UserState='apply'; EffectiveState='apply'; Locked=$false; LockedBy=@() }
    }
    $script:text = New-Tiny11PostBootCleanupScript -Catalog $script:catalog -ResolvedSelections $script:resolved

    $tokens = $null
    $script:parseErrors = $null
    $script:ast = [System.Management.Automation.Language.Parser]::ParseInput($script:text, [ref]$tokens, [ref]$script:parseErrors)

    $script:functions = @{}
    foreach ($fn in $script:ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $script:functions[$fn.Name] = $fn
    }
    # The commands the catalog says must run, in order.
    $script:expectedKinds = @(foreach ($item in $script:catalog.Items) {
        foreach ($action in @($item.actions)) {
            foreach ($cmd in @(Get-Tiny11ActionOnlineCommand -Action $action)) { $cmd.Kind }
        }
    })
    # The calls the script makes at its top level, outside any function.
    $script:topLevelCalls = @(foreach ($statement in $script:ast.EndBlock.Statements) {
        if ($statement -is [System.Management.Automation.Language.PipelineAst] -and
            $statement.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst]) {
            $statement.PipelineElements[0]
        }
    })
}

Describe 'Cleanup script generated from the real catalog, every item applied' {
    It 'covers a catalog with actions of every type' {
        $types = @($script:catalog.Items | ForEach-Object { $_.actions } | ForEach-Object { $_.type } | Sort-Object -Unique)
        $types | Should -Be @('filesystem', 'provisioned-appx', 'registry', 'registry-pattern-zero', 'scheduled-task')
        $script:expectedKinds.Count | Should -BeGreaterThan 100
    }

    It 'parses without an error' {
        @($script:parseErrors | ForEach-Object { $_.ToString() }) | Should -BeNullOrEmpty
    }

    It 'is pure ASCII' {
        @($script:text.ToCharArray() | Where-Object { [int]$_ -gt 127 }).Count | Should -Be 0
    }

    It 'makes exactly one call per catalog action, in catalog order' {
        $kinds = @($script:expectedKinds | Sort-Object -Unique)
        $actual = @($script:topLevelCalls | ForEach-Object { $_.GetCommandName() } | Where-Object { $kinds -contains $_ })
        ($actual -join "`n") | Should -Be ($script:expectedKinds -join "`n")
    }

    It 'passes only parameters the called helper declares' {
        $bad = @(foreach ($call in $script:topLevelCalls) {
            $name = $call.GetCommandName()
            if (-not $script:functions.ContainsKey($name)) { continue }
            $body = $script:functions[$name].Body
            $declared = @(if ($body.ParamBlock) { $body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath } })
            foreach ($element in $call.CommandElements) {
                if ($element -is [System.Management.Automation.Language.CommandParameterAst] -and $declared -notcontains $element.ParameterName) {
                    "$name -$($element.ParameterName)"
                }
            }
        })
        $bad | Should -BeNullOrEmpty
    }

    It 'names only commands it defines itself or that Windows ships' {
        $shipped = @(
            'Add-Content','Compare-Object','ForEach-Object','Get-AppxPackage','Get-AppxProvisionedPackage','Get-ChildItem',
            'Get-Date','Get-Item','Get-ItemProperty','Get-PSDrive','Get-ScheduledTask','Import-Module','Move-Item','New-Item','New-Object',
            'New-PSDrive','Out-Null','Remove-AppxPackage','Remove-AppxProvisionedPackage','Remove-Item','Select-Object',
            'Set-ItemProperty','Split-Path','Start-Sleep','Test-Path','Unregister-ScheduledTask','Where-Object',
            'reg.exe','takeown.exe','icacls.exe'
        )
        $unknown = @(foreach ($command in $script:ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $command.GetCommandName()
            if (-not $name) { $name = $command.CommandElements[0].Extent.Text }   # for example: & "$env:SystemRoot\System32\cmd.exe"
            $leaf = ($name -split '\\')[-1].Trim('"')
            if (-not $script:functions.ContainsKey($name) -and $shipped -notcontains $leaf -and $leaf -ne 'cmd.exe') { $name }
        })
        @($unknown | Sort-Object -Unique) | Should -BeNullOrEmpty
    }
}
