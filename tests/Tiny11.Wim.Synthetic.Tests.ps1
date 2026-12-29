# Synthetic-WIM harness for the WIM-commit mechanics (integrity gate + -Save retry).
# Tag 'Synthetic' (implies RequiresAdmin + Slow): New-WindowsImage / Mount-WindowsImage
# require elevation, and capture+mount+save take real seconds. The BeforeDiscovery guard
# skips the whole file on a non-elevated host, and Run-Tests.ps1 counts a skipped test as a
# failure: run it there with -ExcludeTag Synthetic. CI (admin runner) executes it for real.
#
# Scope note: a synthetic WIM is content-agnostic -- it validates the WIM CONTAINER
# mechanics (mount/save/readability/retry), NOT the real apply handlers (registry/
# filesystem/appx), which need a real Windows image (deferred Hyper-V tier).

Set-StrictMode -Version Latest

BeforeDiscovery {
    $identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    $script:IsAdmin = $principal.IsInRole([System.Security.Principal.WindowsBuiltinRole]::Administrator)
}

Describe 'Tiny11.Wim synthetic-WIM harness' -Tag 'Synthetic' -Skip:(-not $script:IsAdmin) {
    BeforeAll {
        $script:work = $null     # AfterAll runs after a failed BeforeAll too
        # First of all: a stand-in that another test file left behind would make every test here pass or
        # fail on a fake.
        foreach ($name in 'Get-WindowsImage', 'Mount-WindowsImage', 'Dismount-WindowsImage') {
            $command = Get-Command -Name $name
            if ($command.CommandType -eq 'Function' -or $command.ModuleName -ne 'Dism') {
                $problem = "$name is not the real DISM command but a $($command.CommandType) from '$($command.ModuleName)'. Another test file left a stand-in behind."
                Write-Host $problem     # Pester 6.1.0 replaced the message of a throw in BeforeAll; 6.2.0 and later report it
                throw $problem
            }
        }

        Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
        Import-Tiny11Module -Name 'Tiny11.Wim'

        $script:work    = Join-Path $env:TEMP "tiny11wim-$([guid]::NewGuid())"
        $script:capture = Join-Path $script:work 'capture'
        $script:mount   = Join-Path $script:work 'mount'
        $script:wim     = Join-Path $script:work 'test.wim'
        New-Item -ItemType Directory -Force -Path $script:capture, $script:mount | Out-Null
        Set-Content -Path (Join-Path $script:capture 'hello.txt') -Value 'synthetic wim payload' -Encoding UTF8
        New-Item -ItemType Directory -Force -Path (Join-Path $script:capture 'sub') | Out-Null
        Set-Content -Path (Join-Path $script:capture 'sub\data.txt') -Value 'more payload' -Encoding UTF8
        # Real .wim via the DISM cmdlet; -CheckIntegrity writes integrity data.
        New-WindowsImage -CapturePath $script:capture -ImagePath $script:wim -Name 'tiny11-test' -CompressionType Fast -CheckIntegrity | Out-Null
    }

    AfterAll {
        if (-not $script:work) { return }
        $script:mount = Join-Path $script:work 'mount'
        try {
            if (Test-Tiny11ImageMounted -Path $script:mount) { Dismount-WindowsImage -Path $script:mount -Discard -ErrorAction Stop | Out-Null }
        } catch { Write-Host "An image can still be mounted at '$($script:mount)': $($_.Exception.Message)" }
        if (Test-Path $script:work) { Remove-Item -Recurse -Force $script:work -ErrorAction SilentlyContinue }
    }

    It 'happy round-trip: mount -> modify -> dismount-save -> integrity passes (real DISM)' {
        Set-ItemProperty -Path $script:wim -Name IsReadOnly -Value $false
        Mount-WindowsImage -ImagePath $script:wim -Index 1 -Path $script:mount | Out-Null
        Set-Content -Path (Join-Path $script:mount 'added.txt') -Value 'added during servicing' -Encoding UTF8
        { Invoke-Tiny11WimDismountSave -MountPath $script:mount -DelaySeconds 0 } | Should -Not -Throw
        { Assert-Tiny11WimIntegrity -ImagePath $script:wim -Index 1 } | Should -Not -Throw
    }

    It 'folders and files of a mounted image are not taken for links' {
        # DISM serves a mounted image through a filter driver. If what it shows had the mark of a link, the
        # build would refuse every folder of the image, or take each one for a link and try to remove it.
        Set-ItemProperty -Path $script:wim -Name IsReadOnly -Value $false
        Mount-WindowsImage -ImagePath $script:wim -Index 1 -Path $script:mount | Out-Null
        try {
            foreach ($item in Get-ChildItem -LiteralPath $script:mount -Recurse -Force) { Write-Host "$($item.Name): $($item.Attributes), link type '$($item.LinkType)'" }
            { Assert-Tiny11InsideImage -ImageRoot $script:mount -Path (Join-Path $script:mount 'sub\data.txt') -IncludeTarget } | Should -Not -Throw
            { Remove-Tiny11FolderLink -Path $script:mount } | Should -Not -Throw
            foreach ($f in 'hello.txt', 'sub\data.txt') { Get-Content -LiteralPath (Join-Path $script:mount $f) | Should -Match 'payload' }
            # TEMP can be in the short form (RUNNER~1), and DISM lists the long one. GetFullPath makes both long, in
            # Windows PowerShell and in PowerShell 7. The row for this without DISM is in Tiny11.Wim.WorkDir.Tests.ps1.
            $asListed = @(Get-WindowsImage -Mounted | Where-Object { $_.Path.TrimEnd('\') -like "*\$(Split-Path -Leaf $script:work)\mount" }).Path
            Write-Host "mounted at '$($script:mount)', listed as '$asListed'"
            @($asListed).Count | Should -Be 1
            Test-Tiny11ImageMounted -Path $script:mount | Should -BeTrue -Because "the image is mounted at '$($script:mount)', and DISM lists it as '$asListed'"
            Test-Tiny11ImageMounted -Path $asListed | Should -BeTrue
            Test-Tiny11ImageMounted -Path (Split-Path -Parent $asListed) | Should -BeTrue     # an image mounted below it counts too
            Test-Tiny11ImageMounted -Path (Join-Path (Split-Path -Parent $asListed) 'capture') | Should -BeFalse
        } finally { Dismount-WindowsImage -Path $script:mount -Discard | Out-Null }
    }

    It 'a corrupted WIM is detected by the integrity gate' {
        # Copy, then damage everything after the 208-byte header: the file data, the lookup table
        # and the XML that lists the images. Damage to the middle of the file only, as this test
        # once did, can fall in file data, which the readability gate does not read (see spec
        # section 5.1); the test then checked nothing and ended inconclusive.
        $corrupt = Join-Path $script:work 'corrupt.wim'
        Copy-Item $script:wim $corrupt -Force
        $bytes = [System.IO.File]::ReadAllBytes($corrupt)
        for ($i = 208; $i -lt $bytes.Length; $i++) { $bytes[$i] = $bytes[$i] -bxor 0xFF }
        [System.IO.File]::WriteAllBytes($corrupt, $bytes)
        { Assert-Tiny11WimIntegrity -ImagePath $corrupt -Index 1 } | Should -Throw '*failed its post-save integrity check*'
    }
}
