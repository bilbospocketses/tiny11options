Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Worker'
# A11/v1.0.3: Get-Tiny11ApplyItems / Invoke-Tiny11ApplyActions moved to
# Tiny11.Actions.psm1 -- import it explicitly so Mock -ModuleName targets the
# correct scope (the moved functions now call Invoke-Tiny11Action from within
# Tiny11.Actions module scope, not Tiny11.Worker).
Import-Tiny11Module -Name 'Tiny11.Actions'

Describe "Get-Tiny11ApplyItems" {
    It "returns only items with EffectiveState=apply" {
        $resolved = @{
            'a' = [pscustomobject]@{ ItemId='a'; EffectiveState='apply' }
            'b' = [pscustomobject]@{ ItemId='b'; EffectiveState='skip' }
            'c' = [pscustomobject]@{ ItemId='c'; EffectiveState='apply' }
        }
        $catalog = [pscustomobject]@{ Items = @( @{ id='a'; actions=@() }, @{ id='b'; actions=@() }, @{ id='c'; actions=@() } ) }
        $items = Get-Tiny11ApplyItems -Catalog $catalog -ResolvedSelections $resolved
        $items.Count | Should -Be 2
        $items[0].id | Should -Be 'a'; $items[1].id | Should -Be 'c'
    }
}

Describe "Invoke-Tiny11ApplyActions" {
    BeforeEach { Mock -CommandName 'Invoke-Tiny11Action' -MockWith { } -ModuleName 'Tiny11.Actions' }
    It "calls dispatcher once per action across apply items" {
        $catalog = [pscustomobject]@{
            Items = @(
                @{ id='a'; actions=@(@{type='registry'; op='set'; hive='SOFTWARE'; key='K1'; name='N'; valueType='REG_DWORD'; value='0'}) }
                @{ id='b'; actions=@(@{type='filesystem'; op='remove'; path='X'; recurse=$false}, @{type='filesystem'; op='remove'; path='Y'; recurse=$false}) }
            )
        }
        $resolved = @{ 'a' = [pscustomobject]@{ ItemId='a'; EffectiveState='apply' }; 'b' = [pscustomobject]@{ ItemId='b'; EffectiveState='apply' } }
        Invoke-Tiny11ApplyActions -Catalog $catalog -ResolvedSelections $resolved -ScratchDir 'C:\s' -ProgressCallback {}
        Should -Invoke -CommandName 'Invoke-Tiny11Action' -ModuleName 'Tiny11.Actions' -Times 3
    }
    It "invokes the progress callback per item" {
        $catalog = [pscustomobject]@{ Items = @(@{ id='a'; actions=@() }) }
        $resolved = @{ 'a' = [pscustomobject]@{ ItemId='a'; EffectiveState='apply' } }
        $script:calls = 0
        Invoke-Tiny11ApplyActions -Catalog $catalog -ResolvedSelections $resolved -ScratchDir 'C:\s' -ProgressCallback { $script:calls++ }
        $script:calls | Should -BeGreaterThan 0
    }
}

Describe 'Invoke-Tiny11BuildPipeline post-boot cleanup integration' {
    It 'source calls Install-Tiny11PostBootCleanup and threads $InstallPostBootCleanup' {
        $source = Get-Content (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Worker.psm1') -Raw
        $source | Should -Match 'Install-Tiny11PostBootCleanup'
        $source | Should -Match '\$InstallPostBootCleanup'
        $source | Should -Match '-Enabled:\$InstallPostBootCleanup'
    }

    It 'has an InstallPostBootCleanup parameter on Invoke-Tiny11BuildPipeline' {
        $cmd = Get-Command Invoke-Tiny11BuildPipeline
        $cmd.Parameters.Keys | Should -Contain 'InstallPostBootCleanup'
        $cmd.Parameters['InstallPostBootCleanup'].ParameterType.Name | Should -Be 'Boolean'
    }
}

Describe 'Invoke-Tiny11BuildPipeline install.wim commit/discard symmetry (B6/B7 regression guard)' {
    BeforeAll {
        $script:workerSource = Get-Content (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Worker.psm1') -Raw
    }
    It 'has an $installPipelineSucceeded flag mirroring Core' {
        # B6/B7: Worker pre-fix called Install-Tiny11PostBootCleanup BEFORE
        # Dismount-WindowsImage with no try/finally guarding the unmount. An
        # Install throw left the WIM mount abandoned. Core has the
        # $pipelineSucceeded pattern at Core.psm1:1165; Worker must too.
        $script:workerSource | Should -Match '\$installPipelineSucceeded = \$false'
        $script:workerSource | Should -Match '\$installPipelineSucceeded = \$true'
    }
    It 'has Dismount-WindowsImage in a finally branch with both -Save and -Discard arms' {
        # The unmount must live in a finally so it runs even when the inner
        # try throws, and it must choose between -Save (success) and -Discard
        # (failure) based on the flag. Dismount-Tiny11WimMount holds both arms;
        # Tiny11.Wim.WorkDir.Tests.ps1 and Tiny11.Worker.Pipeline.Tests.ps1 run them.
        # It is the first thing there: on Ctrl+C a progress line ahead of it would end the block.
        $script:workerSource | Should -Match 'finally\s*\{\s*\$dismount = Dismount-Tiny11WimMount -MountPath \$scratchImg -Save \$installPipelineSucceeded'
    }
    It 'fails with its own message when the save fails after a good pipeline' {
        # The inner error reaches the launcher by itself. A failed teardown needs
        # a message that tells it apart from a failed step.
        $script:workerSource | Should -Match 'if \(-not \$dismount\.Saved\) \{ throw "install\.wim could not be saved'
    }
}

Describe 'Invoke-Tiny11BuildPipeline boot.wim commit/discard symmetry (v1.0.2 carry-over #4 regression guard)' {
    # Structural sibling to the B6/B7 install.wim fix. The boot.wim block was
    # not in the original Batch 1/2 audit scope but has identical failure
    # semantics: a throw between Mount-WindowsImage(boot.wim) and
    # Dismount-WindowsImage left boot.wim mounted with no recovery path.
    BeforeAll {
        $script:workerSource = Get-Content (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Worker.psm1') -Raw
    }
    It 'has a $bootPipelineSucceeded flag mirroring the install.wim block' {
        $script:workerSource | Should -Match '\$bootPipelineSucceeded = \$false'
        $script:workerSource | Should -Match '\$bootPipelineSucceeded = \$true'
    }
    It 'has boot.wim Dismount-WindowsImage in a finally with both -Save and -Discard arms' {
        # Both arms must exist, gated by the flag. Match the install.wim block's structure.
        $script:workerSource | Should -Match 'finally\s*\{\s*\$dismount = Dismount-Tiny11WimMount -MountPath \$scratchImg -Save \$bootPipelineSucceeded'
    }
    It 'fails with its own message when the boot.wim save fails after a good pipeline' {
        $script:workerSource | Should -Match 'if \(-not \$dismount\.Saved\) \{ throw "boot\.wim could not be saved'
    }
}

Describe 'Invoke-Tiny11BuildPipeline WIM-integrity gate' {
    BeforeAll {
        $script:workerSource = Get-Content (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Worker.psm1') -Raw
    }
    It 'imports the Tiny11.Wim module' {
        $script:workerSource | Should -Match 'Import-Module[^\r\n]*Tiny11\.Wim\.psm1'
    }
    It 'routes both WIM commits through Invoke-Tiny11WimDismountSave' {
        # Through Dismount-Tiny11WimMount, whose save arm is Invoke-Tiny11WimDismountSave.
        ([regex]::Matches($script:workerSource, 'Dismount-Tiny11WimMount -MountPath \$scratchImg')).Count |
            Should -BeGreaterOrEqual 2
        Get-Content (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Wim.psm1') -Raw | Should -Match '(?s)function Dismount-Tiny11WimMount.*?Invoke-Tiny11WimDismountSave -MountPath \$MountPath'
        $script:workerSource | Should -Not -Match '(?m)^[^#\r\n]*Dismount-WindowsImage '
    }
    It 'verifies install.wim integrity post-save and post-export, and boot.wim post-save' {
        $script:workerSource | Should -Match 'Assert-Tiny11WimIntegrity -ImagePath "\$tinyDir\\sources\\install\.wim" -Index \$wimIndex'
        $script:workerSource | Should -Match 'Assert-Tiny11WimIntegrity -ImagePath "\$tinyDir\\sources\\install\.wim" -Index 1'
        $script:workerSource | Should -Match 'Assert-Tiny11WimIntegrity -ImagePath \$bootWim -Index 2'
    }
    It 'adds /CheckIntegrity to the install.wim export' {
        $script:workerSource | Should -Match "'/Export-Image'[\s\S]*?'/CheckIntegrity'"
    }
}

Describe 'Invoke-Tiny11BuildPipeline image index' {
    BeforeAll {
        $script:workerSource = Get-Content (Join-Path $PSScriptRoot '..' 'src' 'Tiny11.Worker.psm1') -Raw
    }
    It 'services the index Convert-Tiny11InstallEsd returns, never the source index' {
        $script:workerSource | Should -Match '\$wimIndex = Convert-Tiny11InstallEsd -SourcesDir "\$tinyDir\\sources" -ImageIndex \$ImageIndex'
        $script:workerSource | Should -Match 'Mount-WindowsImage -ImagePath "\$tinyDir\\sources\\install\.wim" -Index \$wimIndex'
        $script:workerSource | Should -Match '"/SourceIndex:\$wimIndex"'
    }
    It 'names the shipped index in autounattend.xml: 1 after the export pass, the serviced index on FastBuild' {
        # The export pass ships a one-image install.wim, so naming the source index there
        # told Windows Setup to install an image that is not in the file.
        $script:workerSource | Should -Match '\$shippedIndex = if \(\$FastBuild\) \{ \$wimIndex \} else \{ 1 \}'
        $script:workerSource | Should -Match 'Get-Tiny11AutounattendBindings -ResolvedSelections \$ResolvedSelections -ImageIndex \$shippedIndex'
    }
}

Describe 'Invoke-Tiny11Oscdimg' {
    BeforeEach {
        $script:out = Join-Path $TestDrive "$([guid]::NewGuid()).iso"
        # A script stands in for oscdimg.exe: `exit` sets $LASTEXITCODE as a native exe does.
        $script:good = Join-Path $TestDrive 'good.ps1'
        Set-Content -LiteralPath $script:good -Value 'Set-Content -LiteralPath $args[-1] -Value "iso"; exit 0'
        $script:bad = Join-Path $TestDrive 'bad.ps1'
        Set-Content -LiteralPath $script:bad -Value 'exit 5'
        $script:silent = Join-Path $TestDrive 'silent.ps1'
        Set-Content -LiteralPath $script:silent -Value 'exit 0'
    }
    It 'returns nothing when the ISO was written' {
        Invoke-Tiny11Oscdimg -OscdimgPath $script:good -SourceDir 'S' -OutputPath $script:out | Should -BeNullOrEmpty
        $script:out | Should -Exist
    }
    It 'throws with the exit code when oscdimg fails' {
        { Invoke-Tiny11Oscdimg -OscdimgPath $script:bad -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage '*oscdimg failed (exit 5)*'
    }
    It 'makes the ISO start by BIOS and UEFI, or by UEFI alone when the source has no BIOS boot file (<Bios>)' -ForEach @(@{ Bios = $true }, @{ Bios = $false }) {
        $source = Join-Path $TestDrive "source-$Bios"
        New-Item -ItemType Directory -Force -Path (Join-Path $source 'boot') | Out-Null
        if ($Bios) { Set-Content -LiteralPath (Join-Path $source 'boot/etfsboot.com') -Value 'x' }
        $record = Join-Path $TestDrive 'record.ps1'
        Set-Content -LiteralPath $record -Value 'Set-Content -LiteralPath $args[-1] -Value ($args -join "`n"); exit 0'
        Invoke-Tiny11Oscdimg -OscdimgPath $record -SourceDir $source -OutputPath $script:out
        $boot = Get-Content -LiteralPath $script:out | Where-Object { $_ -like '-bootdata:*' }
        $boot | Should -BeLike $(if ($Bios) { '-bootdata:2#p0,e,b*etfsboot.com#pEF,e,b*efisys.bin' } else { '-bootdata:1#pEF,e,b*efisys.bin' })
    }
    It 'puts the last lines of oscdimg into the error' {
        Set-Content -LiteralPath $script:bad -Value '"ERROR: There is not enough space on the disk."; exit 5'
        { Invoke-Tiny11Oscdimg -OscdimgPath $script:bad -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage '*exit 5*not enough space*'
    }
    It 'throws when oscdimg exits 0 without an ISO' {
        { Invoke-Tiny11Oscdimg -OscdimgPath $script:silent -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage '*there is no ISO*'
    }
    It 'throws when oscdimg.exe could not be resolved' {
        { Invoke-Tiny11Oscdimg -OscdimgPath $null -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage '*could not be resolved*'
    }
    It 'is the only way either pipeline writes the ISO' {
        foreach ($name in 'Tiny11.Worker.psm1', 'Tiny11.Core.psm1') {
            $source = Get-Content (Join-Path $PSScriptRoot '..' 'src' $name) -Raw
            $source | Should -Match 'Invoke-Tiny11Oscdimg -OscdimgPath \$oscdimg'
            $source | Should -Not -Match '& \$oscdimg\b'
        }
    }
}
