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
    Context 'with an earlier ISO of that name' {
        BeforeEach {
            $script:dir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))).FullName
            $script:out = Join-Path $script:dir 'tiny11.iso'
            [System.IO.File]::WriteAllText($script:out, 'the earlier ISO')
            Mock -ModuleName Tiny11.Worker Start-Sleep { }
            # Writes a part, as oscdimg does on a drive that gets full.
            $script:half = Join-Path $TestDrive 'half.ps1'
            Set-Content -LiteralPath $script:half -Value '[System.IO.File]::WriteAllText($args[-1], "half an IS"); exit 5'
            $script:good = Join-Path $TestDrive 'whole.ps1'
            Set-Content -LiteralPath $script:good -Value '[System.IO.File]::WriteAllText($args[-1], "the new ISO"); exit 0'
            function Get-Iso { (@(Get-ChildItem -LiteralPath (Split-Path -Parent $script:out) -Force) | Sort-Object Name | ForEach-Object { "$($_.Name)=$([System.IO.File]::ReadAllText($_.FullName))" }) -join '; ' }
        }
        It 'leaves it as it was, and no part of the new one, when oscdimg fails: in <Folder>' -ForEach @(@{ Folder = 'isos' }, @{ Folder = 'isos [2026]' }) {
            $script:out = Join-Path (New-Item -ItemType Directory -Path (Join-Path $script:dir $Folder)).FullName 'tiny11.iso'
            [System.IO.File]::WriteAllText($script:out, 'the earlier ISO')
            { Invoke-Tiny11Oscdimg -OscdimgPath $script:half -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage '*oscdimg failed (exit 5)*'
            Get-Iso | Should -Be 'tiny11.iso=the earlier ISO'
        }
        It 'puts the finished one in its place: in <Folder>' -ForEach @(@{ Folder = 'isos' }, @{ Folder = 'isos [2026]' }) {
            $script:out = Join-Path (New-Item -ItemType Directory -Path (Join-Path $script:dir $Folder)).FullName 'tiny11.iso'
            [System.IO.File]::WriteAllText($script:out, 'the earlier ISO')
            Invoke-Tiny11Oscdimg -OscdimgPath $script:good -SourceDir 'S' -OutputPath $script:out | Should -BeNullOrEmpty
            Get-Iso | Should -Be 'tiny11.iso=the new ISO'
        }
        It 'leaves it as it was, and no part of the new one, on Ctrl+C while oscdimg writes' {
            $slow = Join-Path $TestDrive 'slow.ps1'
            Set-Content -LiteralPath $slow -Value '[System.IO.File]::WriteAllText($args[-1], "half an IS"); $reached.Set(); Microsoft.PowerShell.Utility\Start-Sleep -Seconds 600'
            $reached = [System.Threading.ManualResetEventSlim]::new()
            $ps = [powershell]::Create()
            try {
                $null = $ps.AddScript({
                    param($reached, $module, $slow, $out)
                    Import-Module $module -Force -DisableNameChecking
                    Invoke-Tiny11Oscdimg -OscdimgPath $slow -SourceDir 'S' -OutputPath $out
                }).AddArgument($reached).AddArgument((Join-Path $PSScriptRoot '../src/Tiny11.Worker.psm1')).AddArgument($slow).AddArgument($script:out).AddCommand('Out-Default')
                $running = $ps.BeginInvoke()
                while (-not $reached.Wait(100)) { if ($running.IsCompleted) { throw "It never got to oscdimg: $($ps.Streams.Error)" } }
                "$($script:out).partial" | Should -Exist
                $ps.Stop()     # returns when the finally block is done
            } finally { $ps.Dispose() }
            Get-Iso | Should -Be 'tiny11.iso=the earlier ISO'
        }
        It 'does not write through what a part of an earlier build is a link to, the source ISO for example: <Kind>' -ForEach @(@{ Kind = 'HardLink' }, @{ Kind = 'SymbolicLink' }) {
            $source = Join-Path $TestDrive "$([guid]::NewGuid()).iso"
            [System.IO.File]::WriteAllText($source, 'the source ISO')
            New-Item -ItemType $Kind -Path "$($script:out).partial" -Target $source | Out-Null
            Invoke-Tiny11Oscdimg -OscdimgPath $script:good -SourceDir 'S' -OutputPath $script:out
            [System.IO.File]::ReadAllText($source) | Should -Be 'the source ISO'
            Get-Iso | Should -Be 'tiny11.iso=the new ISO'
        }
        It 'tries again when the new one cannot get the name for a moment' {
            $script:tries = 0
            Mock -ModuleName Tiny11.Worker Move-Tiny11FileOver { if (++$script:tries -lt 3) { throw 'in use' }; [System.IO.File]::Copy($Path, $Destination, $true); [System.IO.File]::Delete($Path) }
            Invoke-Tiny11Oscdimg -OscdimgPath $script:good -SourceDir 'S' -OutputPath $script:out
            Get-Iso | Should -Be 'tiny11.iso=the new ISO'
        }
        It 'leaves it as it was, and keeps the finished new one beside it, when that cannot get the name at all' {
            Mock -ModuleName Tiny11.Worker Move-Tiny11FileOver { throw 'Access is denied.' }
            { Invoke-Tiny11Oscdimg -OscdimgPath $script:good -SourceDir 'S' -OutputPath $script:out } |
                Should -Throw -ExpectedMessage "The new ISO is complete, but it could not get its name '$($script:out)': Access is denied. It was kept as '$($script:out).partial'. You can rename it by hand; the next build to that output path deletes it. The earlier ISO was left as it was."
            Should -Invoke -ModuleName Tiny11.Worker Move-Tiny11FileOver -Times 3 -Exactly
            Get-Iso | Should -Be 'tiny11.iso=the earlier ISO; tiny11.iso.partial=the new ISO'
            # The next build, as the message says.
            { Invoke-Tiny11Oscdimg -OscdimgPath $script:half -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage '*exit 5*'
            Get-Iso | Should -Be 'tiny11.iso=the earlier ISO'
        }
        It 'keeps the finished new one on Ctrl+C while it gets its name' {
            $reached = [System.Threading.ManualResetEventSlim]::new()
            $ps = [powershell]::Create()
            try {
                $null = $ps.AddScript({
                    param($reached, $module, $good, $out)
                    Import-Module $module -Force -DisableNameChecking
                    & (Get-Module Tiny11.Worker) { param($Event) $script:reached = $Event; function script:Move-FinishedIso { param($Path, $Destination) $script:reached.Set(); Microsoft.PowerShell.Utility\Start-Sleep -Seconds 600 } } $reached
                    Invoke-Tiny11Oscdimg -OscdimgPath $good -SourceDir 'S' -OutputPath $out
                }).AddArgument($reached).AddArgument((Join-Path $PSScriptRoot '../src/Tiny11.Worker.psm1')).AddArgument($script:good).AddArgument($script:out).AddCommand('Out-Default')
                $running = $ps.BeginInvoke()
                while (-not $reached.Wait(100)) { if ($running.IsCompleted) { throw "It never got to the name: $($ps.Streams.Error)" } }
                $ps.Stop()     # returns when the finally block is done
            } finally { $ps.Dispose() }
            Get-Iso | Should -Be 'tiny11.iso=the earlier ISO; tiny11.iso.partial=the new ISO'
        }
        It 'does not delete the new one when it is all there is' {
            # Without an earlier one, or when that is gone after a failed move, the finished ISO must not go too.
            Mock -ModuleName Tiny11.Worker Move-FinishedIso { [System.IO.File]::Delete($Destination); 'Access is denied.' }
            { Invoke-Tiny11Oscdimg -OscdimgPath $script:good -SourceDir 'S' -OutputPath $script:out } | Should -Throw -ExpectedMessage "*It was kept as '$($script:out).partial'. You can rename it by hand; the next build to that output path deletes it."
            Get-Iso | Should -Be 'tiny11.iso.partial=the new ISO'
        }
    }
    It 'gives oscdimg a short path, because "," and "#" in a folder would end the boot argument' {
        $source = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'a,b#c')).FullName
        New-Item -ItemType Directory -Path (Join-Path $source 'boot') | Out-Null
        Set-Content -LiteralPath (Join-Path $source 'boot/etfsboot.com') -Value 'boot sector'
        $record = Join-Path $TestDrive 'record.ps1'
        # Reads the boot file as well, by the path in the argument: that is what oscdimg does.
        Set-Content -LiteralPath $record -Value '$boot = $args -like "-bootdata:*"; $file = "$boot".Split("#")[1].Split(",")[-1].Substring(1); $seen = Get-Content -LiteralPath $file.Replace("\", "/"); Set-Content -LiteralPath $args[-1] -Value ($args + "read: $seen"); exit 0'
        $saved = $env:ProgramData
        try {
            $env:ProgramData = Join-Path $TestDrive 'data'
            New-Item -ItemType Directory -Path $env:ProgramData | Out-Null
            if (-not $IsWindows) {
                # Linux has no junctions and no Windows permissions; the rest is the real code.
                Mock -ModuleName Tiny11.Hives New-FolderLink { New-Item -ItemType SymbolicLink -Path $Path -Target $Target -ErrorAction Stop | Out-Null }
                Mock -ModuleName Tiny11.Hives New-AdminFolder { New-Item -ItemType Directory -Path $Path | Out-Null }
                Mock -ModuleName Tiny11.Hives Test-AdminFolder { $true }
            }
            # As in a build: the folder with the special name is above the one that oscdimg reads.
            $tree = (New-Item -ItemType Directory -Path (Join-Path $source 'tiny11')).FullName
            Move-Item -LiteralPath (Join-Path $source 'boot') -Destination $tree
            Invoke-Tiny11Oscdimg -OscdimgPath $record -SourceDir $tree -OutputPath $script:out
            @(Get-ChildItem -LiteralPath $env:ProgramData -Force) | Should -BeNullOrEmpty
        } finally { $env:ProgramData = $saved }
        $said = Get-Content -LiteralPath $script:out
        $said | Where-Object { $_ -like '*a,b#c*' } | Should -BeNullOrEmpty
        ($said | Where-Object { $_ -like '-bootdata:*' }) | Should -Match '^-bootdata:2#p0,e,b[^,#]*t11-[^,#]*etfsboot\.com#pEF,e,b[^,#]*t11-[^,#]*efisys\.bin$'
        $said | Should -Contain 'read: boot sector'
    }
    It 'is the only way either pipeline writes the ISO' {
        foreach ($name in 'Tiny11.Worker.psm1', 'Tiny11.Core.psm1') {
            $source = Get-Content (Join-Path $PSScriptRoot '..' 'src' $name) -Raw
            $source | Should -Match 'Invoke-Tiny11Oscdimg -OscdimgPath \$oscdimg'
            $source | Should -Not -Match '& \$oscdimg\b'
        }
    }
}
