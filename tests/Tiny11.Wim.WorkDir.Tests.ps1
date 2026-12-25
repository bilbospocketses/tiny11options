Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.Wim'

# The work folders sit under a scratch folder the user may pick by hand, so a folder with the
# same name can already be there and hold the user's own files.
Describe 'Initialize-Tiny11WorkDir' {
    BeforeEach {
        $script:scratch = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:scratch | Out-Null
        $script:source = Join-Path $script:scratch 'source'
        $script:mount  = Join-Path $script:scratch 'mount'
        $script:mounted = @()
        Mock -CommandName 'Get-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith { @($script:mounted | ForEach-Object { [pscustomobject]@{ Path = $_ } }) }
        Mock -CommandName 'Dismount-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith { $script:mounted = @($script:mounted | Where-Object { $_ -ne $Path }) }
        Mock -CommandName 'Start-Sleep' -ModuleName 'Tiny11.Wim' -MockWith { }
    }
    It 'creates both folders, each with its marker beside it and nothing inside' {
        Initialize-Tiny11WorkDir -Path $script:source, $script:mount
        foreach ($d in $script:source, $script:mount) {
            $d | Should -Exist
            Get-ChildItem -LiteralPath $d -Force | Should -BeNullOrEmpty
            Test-Path -LiteralPath "$d.tiny11" -PathType Leaf | Should -BeTrue
        }
    }
    It 'refuses a folder with files that it did not create, names it, and writes nothing' {
        New-Item -ItemType Directory -Path (Join-Path $script:mount 'mine') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:mount 'mine/a.txt') -Value 'user data'
        { Initialize-Tiny11WorkDir -Path $script:source, $script:mount } | Should -Throw -ExpectedMessage "*$($script:mount)*not created by this version of tiny11options*older version*delete it*choose another scratch folder*"
        Get-Content -LiteralPath (Join-Path $script:mount 'mine/a.txt') | Should -Be 'user data'
        $script:source | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $script:scratch -Force).Name | Should -Be 'mount'
    }
    It 'refuses a file that has the name of a work folder' {
        Set-Content -LiteralPath $script:source -Value 'a file'
        { Initialize-Tiny11WorkDir -Path $script:source, $script:mount } | Should -Throw -ExpectedMessage '*not created by this version of tiny11options*'
        Get-Content -LiteralPath $script:source | Should -Be 'a file'
    }
    It 'takes an empty folder' {
        New-Item -ItemType Directory -Path $script:source | Out-Null
        { Initialize-Tiny11WorkDir -Path $script:source, $script:mount } | Should -Not -Throw
        "$($script:source).tiny11" | Should -Exist
    }
    It 'empties its own folder from an earlier build, so nothing old reaches the new ISO' {
        Initialize-Tiny11WorkDir -Path $script:source, $script:mount
        New-Item -ItemType Directory -Path (Join-Path $script:source 'sources') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:source 'sources/install.esd') -Value 'old image'
        Initialize-Tiny11WorkDir -Path $script:source, $script:mount
        $script:source | Should -Exist
        Get-ChildItem -LiteralPath $script:source -Force | Should -BeNullOrEmpty
    }
    It 'discards an image that is still mounted there before it deletes the image file' {
        Initialize-Tiny11WorkDir -Path $script:source, $script:mount
        Set-Content -LiteralPath (Join-Path $script:source 'install.wim') -Value 'x'
        $script:mounted = @($script:mount)
        $script:wimThere = $null
        Mock -CommandName 'Dismount-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith {
            $script:wimThere = Test-Path -LiteralPath (Join-Path $script:source 'install.wim'); $script:mounted = @()
        }
        Initialize-Tiny11WorkDir -Path $script:source, $script:mount
        Should -Invoke -CommandName 'Dismount-WindowsImage' -ModuleName 'Tiny11.Wim' -Times 1 -Exactly -ParameterFilter { $Path -eq $script:mount -and $Discard }
        $script:wimThere | Should -BeTrue
        Join-Path $script:source 'install.wim' | Should -Not -Exist
    }
    It 'stops, and deletes nothing, when the old mount cannot be discarded' {
        Initialize-Tiny11WorkDir -Path $script:source, $script:mount
        Set-Content -LiteralPath (Join-Path $script:source 'install.wim') -Value 'x'
        $script:mounted = @($script:mount)
        Mock -CommandName 'Dismount-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith { throw 'in use' }
        { Initialize-Tiny11WorkDir -Path $script:source, $script:mount } | Should -Throw -ExpectedMessage "*still mounted at '$($script:mount)'*in use*"
        Join-Path $script:source 'install.wim' | Should -Exist
    }
    It 'stops, and discards and deletes nothing, when an image of another build is mounted inside one of them' {
        # An older build left "source"; a later one used a folder in it as its scratch folder.
        Initialize-Tiny11WorkDir -Path $script:mount, $script:source
        $nested = Join-Path $script:source 'nested/scratchdir'
        New-Item -ItemType Directory -Path $nested | Out-Null
        Set-Content -LiteralPath (Join-Path $nested 'a.dll') -Value 'x'
        $script:mounted = @($nested)
        { Initialize-Tiny11WorkDir -Path $script:mount, $script:source } | Should -Throw -ExpectedMessage "*mounted at '$nested', inside '$($script:source)'*"
        Should -Invoke -CommandName 'Dismount-WindowsImage' -ModuleName 'Tiny11.Wim' -Times 0 -Exactly
        Join-Path $nested 'a.dll' | Should -Exist
    }
    It 'works in a scratch folder with [ ] in its name' {
        $d = Join-Path $script:scratch '[iso] work/source'
        Initialize-Tiny11WorkDir -Path $d
        Set-Content -LiteralPath (Join-Path $d 'old.txt') -Value 'x'
        Initialize-Tiny11WorkDir -Path $d
        Test-Path -LiteralPath $d | Should -BeTrue
        Get-ChildItem -LiteralPath $d -Force | Should -BeNullOrEmpty
    }
}

Describe 'Remove-Tiny11WorkDir' {
    BeforeEach {
        $script:dir = Join-Path $TestDrive "$([guid]::NewGuid())/source"
        Initialize-Tiny11WorkDir -Path $script:dir
        $script:mounted = @()
        Mock -CommandName 'Get-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith { @($script:mounted | ForEach-Object { [pscustomobject]@{ Path = $_ } }) }
        Mock -CommandName 'Invoke-Takeown' -ModuleName 'Tiny11.Wim' -MockWith { }
        Mock -CommandName 'Invoke-Icacls'  -ModuleName 'Tiny11.Wim' -MockWith { }
    }
    It 'deletes the folder and its marker' {
        Set-Content -LiteralPath (Join-Path $script:dir 'a.txt') -Value 'x'
        Remove-Tiny11WorkDir -Path $script:dir
        $script:dir | Should -Not -Exist
        "$($script:dir).tiny11" | Should -Not -Exist
        Should -Invoke -CommandName 'Invoke-Takeown' -ModuleName 'Tiny11.Wim' -Times 0 -Exactly
    }
    It 'refuses a folder without a marker' {
        Remove-Item -LiteralPath "$($script:dir).tiny11"
        Set-Content -LiteralPath (Join-Path $script:dir 'mine.txt') -Value 'x'
        { Remove-Tiny11WorkDir -Path $script:dir } | Should -Throw -ExpectedMessage '*not created by this version of tiny11options*delete it yourself*'
        Join-Path $script:dir 'mine.txt' | Should -Exist
    }
    It 'deletes nothing while an image is mounted <Where>' -ForEach @(@{ Where = 'at the folder'; Below = '' }, @{ Where = 'somewhere below it'; Below = '/nested/mount/' }) {
        Set-Content -LiteralPath (Join-Path $script:dir 'install.wim') -Value 'x'
        $script:mounted = @("$($script:dir)$Below")
        { Remove-Tiny11WorkDir -Path $script:dir } | Should -Throw -ExpectedMessage "*was not deleted, because an image is mounted at '$($script:mounted[0].TrimEnd('/') -replace '/', [System.IO.Path]::DirectorySeparatorChar)'*"
        Join-Path $script:dir 'install.wim' | Should -Exist
        "$($script:dir).tiny11" | Should -Exist
    }
    It 'is not kept back by a mount in a folder whose name only begins the same' {
        $script:mounted = @("$($script:dir)2", "$($script:dir)2/mount")
        Remove-Tiny11WorkDir -Path $script:dir
        $script:dir | Should -Not -Exist
    }
    It 'deletes nothing when DISM does not say what is mounted' {
        Mock -CommandName 'Get-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith { throw 'no DISM' }
        { Remove-Tiny11WorkDir -Path $script:dir } | Should -Throw -ExpectedMessage '*DISM does not say what is mounted*no DISM*'
        $script:dir | Should -Exist
    }
    It 'drops a marker whose folder is already gone' {
        Remove-Item -LiteralPath $script:dir -Recurse
        { Remove-Tiny11WorkDir -Path $script:dir } | Should -Not -Throw
        "$($script:dir).tiny11" | Should -Not -Exist
    }
    It 'removes a folder link without touching what it points to' {
        # A Windows image holds links such as Users\All Users -> C:\ProgramData.
        $outside = Join-Path $TestDrive "outside-$([guid]::NewGuid())"
        New-Item -ItemType Directory -Path $outside | Out-Null
        Set-Content -LiteralPath (Join-Path $outside 'keep.txt') -Value 'keep'
        New-Item -ItemType Directory -Path (Join-Path $script:dir 'deep') | Out-Null
        New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path (Join-Path $script:dir 'deep/link') -Target $outside | Out-Null
        Remove-Tiny11WorkDir -Path $script:dir
        $script:dir | Should -Not -Exist
        Get-Content -LiteralPath (Join-Path $outside 'keep.txt') | Should -Be 'keep'
    }
    It 'takes ownership and tries again when files refuse to go, then fails and keeps the marker' {
        Set-Content -LiteralPath (Join-Path $script:dir 'locked.txt') -Value 'x'
        Mock -CommandName 'Remove-Item' -ModuleName 'Tiny11.Wim' -MockWith { }
        { Remove-Tiny11WorkDir -Path $script:dir } | Should -Throw -ExpectedMessage "*'$($script:dir)' could not be deleted*"
        Should -Invoke -CommandName 'Invoke-Takeown' -ModuleName 'Tiny11.Wim' -Times 1 -Exactly
        Should -Invoke -CommandName 'Invoke-Icacls'  -ModuleName 'Tiny11.Wim' -Times 1 -Exactly
        Should -Invoke -CommandName 'Remove-Item'    -ModuleName 'Tiny11.Wim' -Times 2 -Exactly
        "$($script:dir).tiny11" | Should -Exist
    }
}

Describe 'Test-Tiny11ImageMounted' {
    It 'takes the short and the long name of a folder for the same: DISM lists the <Listed>, asked by the <Asked>' -ForEach @(
        @{ Listed = 'long name'; Asked = 'short name' }
        @{ Listed = 'short name'; Asked = 'long name' }
    ) {
        # TEMP is often in the short form (RUNNER~1), and so is what a caller passes on.
        $long = Join-Path $TestDrive "a folder with a long name $([guid]::NewGuid())"
        New-Item -ItemType Directory -Path $long | Out-Null
        $long = (Get-Item -LiteralPath $long).FullName
        $short = Join-Path (Split-Path -Parent $long) (Split-Path -Leaf (New-Object -ComObject Scripting.FileSystemObject).GetFolder($long).ShortPath)
        if ($short -eq $long -or -not (Test-Path -LiteralPath $short)) { throw "This test needs a volume that makes short (8.3) names, and '$long' has none (read: '$short')." }
        Write-Host "long '$long', short '$short'"
        $name = @{ 'long name' = $long; 'short name' = $short }
        $script:listed = $name[$Listed]
        $asked = $name[$Asked]
        Mock -CommandName 'Get-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith { [pscustomobject]@{ Path = $script:listed } }
        Test-Tiny11ImageMounted -Path $asked | Should -BeTrue -Because "DISM lists '$($script:listed)', and '$asked' was asked for"
        $script:listed = Join-Path $name[$Listed] 'mount'     # and so does a mount below it
        Test-Tiny11ImageMounted -Path $asked | Should -BeTrue -Because "DISM lists '$($script:listed)', and '$asked' was asked for"
        Test-Tiny11ImageMounted -Path "$asked-other" | Should -BeFalse
    }
}

Describe 'Dismount-Tiny11WimMount' {
    BeforeEach {
        $script:saveFails = 0; $script:discardFails = 0; $script:calls = @()
        Mock -CommandName 'Start-Sleep' -ModuleName 'Tiny11.Wim' -MockWith { }
        Mock -CommandName 'Dismount-WindowsImage' -ModuleName 'Tiny11.Wim' -MockWith {
            if ($Save) { $script:calls += 'save'; if ($script:saveFails-- -gt 0) { throw 'save failed' } }
            else       { $script:calls += 'discard'; if ($script:discardFails-- -gt 0) { throw 'discard failed' } }
        }
    }
    It 'saves' {
        $r = Dismount-Tiny11WimMount -MountPath 'M' -Save $true
        $r.Saved, $r.Released | Should -Be @($true, $true)
        $script:calls | Should -Be 'save'
    }
    It 'discards when asked to, and retries' {
        $script:discardFails = 2
        $r = Dismount-Tiny11WimMount -MountPath 'M' -Save $false
        $r.Saved, $r.Released | Should -Be @($false, $true)
        $script:calls | Should -Be @('discard', 'discard', 'discard')
    }
    It 'discards after a save that keeps failing, and says that nothing was saved' {
        $script:saveFails = 3
        $r = Dismount-Tiny11WimMount -MountPath 'M' -Save $true
        $r.Saved, $r.Released | Should -Be @($false, $true)
        $r.Message | Should -Match 'save failed'
        $script:calls | Should -Be @('save', 'save', 'save', 'discard')
    }
    It 'reports the image as still mounted when DISM never confirms the unmount' {
        $script:saveFails = 99; $script:discardFails = 99
        $r = Dismount-Tiny11WimMount -MountPath 'M' -Save $true
        $r.Saved, $r.Released | Should -Be @($false, $false)
        $r.Message | Should -Match 'save failed.*discard failed'
    }
}
