Set-StrictMode -Version 3.0
Import-Module "$PSScriptRoot/Tiny11.TestHelpers.psm1" -Force
Import-Tiny11Module -Name 'Tiny11.WebView2'

BeforeAll {
    # The WebView2 version is sourced from the launcher csproj (single source of
    # truth); derive the expected value the same way so these tests never hardcode a
    # version that drifts when Dependabot bumps the csproj.
    $script:ver = Get-Tiny11WebView2Version
}

Describe "Get-Tiny11WebView2Version" {
    It "reads the Microsoft.Web.WebView2 version from the launcher csproj" {
        $script:ver | Should -Match '^\d+\.\d+\.\d+\.\d+$'
    }
    It "honors an explicit -CsprojPath override" {
        $tmp = New-TempScratchDir
        try {
            $csproj = Join-Path $tmp 'x.csproj'
            Set-Content -Path $csproj -Value '<Project><ItemGroup><PackageReference Include="Microsoft.Web.WebView2" Version="9.9.9.9" /></ItemGroup></Project>'
            Get-Tiny11WebView2Version -CsprojPath $csproj | Should -Be '9.9.9.9'
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "throws when the csproj has no WebView2 PackageReference" {
        $tmp = New-TempScratchDir
        try {
            $csproj = Join-Path $tmp 'x.csproj'
            Set-Content -Path $csproj -Value '<Project></Project>'
            { Get-Tiny11WebView2Version -CsprojPath $csproj } | Should -Throw -ExpectedMessage '*no Microsoft.Web.WebView2*'
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
}

Describe "Get-Tiny11WebView2SdkPath" {
    It "returns paths under the NuGet packages cache for microsoft.web.webview2/<version>" {
        $r = Get-Tiny11WebView2SdkPath
        $r.CoreDll   | Should -Match 'lib[\\/]net462[\\/]Microsoft\.Web\.WebView2\.Core\.dll$'
        $r.WpfDll    | Should -Match 'lib[\\/]net462[\\/]Microsoft\.Web\.WebView2\.Wpf\.dll$'
        $r.NativeDll | Should -Match 'runtimes[\\/]win-x64[\\/]native[\\/]WebView2Loader\.dll$'
        $r.VersionDir | Should -Match "microsoft\.web\.webview2[\\/]$([regex]::Escape($script:ver))$"
    }
    It "honors -NugetPackagesRoot override" {
        $tmp = New-TempScratchDir
        try {
            $r = Get-Tiny11WebView2SdkPath -NugetPackagesRoot $tmp
            $r.CoreDll | Should -BeLike "$tmp*microsoft.web.webview2*$script:ver*lib*net462*Microsoft.Web.WebView2.Core.dll"
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "honors NUGET_PACKAGES environment variable when -NugetPackagesRoot is omitted" {
        $tmp = New-TempScratchDir
        $original = $env:NUGET_PACKAGES
        try {
            $env:NUGET_PACKAGES = $tmp
            $r = Get-Tiny11WebView2SdkPath
            $r.CoreDll | Should -BeLike "$tmp*microsoft.web.webview2*$script:ver*lib*net462*Microsoft.Web.WebView2.Core.dll"
        } finally {
            $env:NUGET_PACKAGES = $original
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "honors an explicit -Version override" {
        $r = Get-Tiny11WebView2SdkPath -NugetPackagesRoot 'C:\pkgs' -Version '1.2.3.4'
        $r.VersionDir | Should -BeLike '*microsoft.web.webview2*1.2.3.4'
    }
}

Describe "Test-Tiny11WebView2SdkPresent" {
    It "returns paths object when all 3 DLLs present" {
        $tmp = New-TempScratchDir
        try {
            $libDir    = Join-Path $tmp "microsoft.web.webview2\$script:ver\lib\net462"
            $nativeDir = Join-Path $tmp "microsoft.web.webview2\$script:ver\runtimes\win-x64\native"
            New-Item -ItemType Directory -Force -Path $libDir    | Out-Null
            New-Item -ItemType Directory -Force -Path $nativeDir | Out-Null
            New-Item -ItemType File -Path (Join-Path $libDir    'Microsoft.Web.WebView2.Core.dll') -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $libDir    'Microsoft.Web.WebView2.Wpf.dll')  -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $nativeDir 'WebView2Loader.dll')              -Force | Out-Null
            $r = Test-Tiny11WebView2SdkPresent -NugetPackagesRoot $tmp
            $r.CoreDll   | Should -Exist
            $r.WpfDll    | Should -Exist
            $r.NativeDll | Should -Exist
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "throws with helpful message when no DLLs present" {
        $tmp = New-TempScratchDir
        try {
            { Test-Tiny11WebView2SdkPresent -NugetPackagesRoot $tmp } | Should -Throw -ExpectedMessage '*WebView2 SDK DLL missing*'
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "throws with dotnet restore hint when no DLLs present" {
        $tmp = New-TempScratchDir
        try {
            { Test-Tiny11WebView2SdkPresent -NugetPackagesRoot $tmp } | Should -Throw -ExpectedMessage '*dotnet restore*'
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "throws when only some DLLs are present" {
        $tmp = New-TempScratchDir
        try {
            $libDir = Join-Path $tmp "microsoft.web.webview2\$script:ver\lib\net462"
            New-Item -ItemType Directory -Force -Path $libDir | Out-Null
            New-Item -ItemType File -Path (Join-Path $libDir 'Microsoft.Web.WebView2.Core.dll') -Force | Out-Null
            { Test-Tiny11WebView2SdkPresent -NugetPackagesRoot $tmp } | Should -Throw -ExpectedMessage '*WebView2 SDK DLL missing*'
        } finally {
            Remove-TempScratchDir -Path $tmp
        }
    }
    It "finds the NuGet-restored DLLs after dotnet restore (integration)" {
        # Requires `dotnet restore launcher/tiny11options.Launcher.csproj` to have populated
        # the NuGet cache. CI runs Restore before Test (Pester); local dev box has the cache
        # warm from any prior build. Documented in CONTRIBUTING.md.
        $r = Test-Tiny11WebView2SdkPresent
        Test-Path $r.CoreDll   | Should -BeTrue
        Test-Path $r.WpfDll    | Should -BeTrue
        Test-Path $r.NativeDll | Should -BeTrue
    }
}

Describe 'The window on a small screen' {
    It 'has the same minimum size in the app, in its settings and in the window of the scripts' {
        $root = Split-Path -Parent $PSScriptRoot
        $xaml = '(?s)<Window .*?\bMinWidth="(\d+)" MinHeight="(\d+)"'
        $places = [ordered]@{
            'launcher/MainWindow.xaml'                   = $xaml
            'launcher/Gui/Settings/UserSettings.cs'      = '(?s)const int MinWidth = (\d+);.*?const int MinHeight = (\d+);'
            'src/Tiny11.WebView2.psm1'                   = $xaml
        }
        $found = foreach ($file in $places.Keys) {
            $m = [regex]::Match((Get-Content -LiteralPath (Join-Path $root $file) -Raw), $places[$file])
            "$file $($m.Groups[1].Value) x $($m.Groups[2].Value)"
        }
        $found += & (Get-Module Tiny11.WebView2) { "module $MinWindowWidth x $MinWindowHeight" }
        $found | Should -Be @(@($places.Keys) + 'module' | ForEach-Object { "$_ 640 x 480" })
    }
    It 'opens <Expected> with <Case>' -ForEach @(
        @{ Case = 'nothing saved, on a large screen';                         Saved = @{};                                          Screen = 1920, 1032; Expected = '1200 x 900' }
        @{ Case = 'nothing saved, on a 1920 x 1080 screen at 150%';           Saved = @{};                                          Screen = 1280, 672;  Expected = '1200 x 672' }
        @{ Case = 'a size from a larger monitor';                             Saved = @{ windowWidth = 3800; windowHeight = 900 };  Screen = 1920, 1032; Expected = '1920 x 900' }
        @{ Case = 'a small size that was saved';                              Saved = @{ windowWidth = 800; windowHeight = 600 };   Screen = 1920, 1032; Expected = '800 x 600' }
        @{ Case = 'a saved size below the minimum';                           Saved = @{ windowWidth = 200; windowHeight = 200 };   Screen = 1920, 1032; Expected = '640 x 480' }
        @{ Case = 'only the width saved';                                     Saved = @{ windowWidth = 1000 };                      Screen = 1920, 1032; Expected = '1000 x 900' }
    ) {
        $size = & (Get-Module Tiny11.WebView2) { param($Saved, $Screen) Get-WindowSize -Settings ([pscustomobject]$Saved) -ScreenWidth $Screen[0] -ScreenHeight $Screen[1] } $Saved $Screen
        "$($size.Width) x $($size.Height)" | Should -Be $Expected
    }
}

Describe "Test-Tiny11WebView2RuntimeInstalled" {
    It "returns true when registry indicates Runtime is installed" {
        Mock -CommandName 'Test-Path'        -MockWith { $true }                                  -ModuleName 'Tiny11.WebView2'
        Mock -CommandName 'Get-ItemProperty' -MockWith { [pscustomobject]@{ pv = '120.0.6099.130' } } -ModuleName 'Tiny11.WebView2'
        Test-Tiny11WebView2RuntimeInstalled | Should -BeTrue
    }
    It "returns false when no registry key indicates Runtime" {
        Mock -CommandName 'Test-Path' -MockWith { $false } -ModuleName 'Tiny11.WebView2'
        Test-Tiny11WebView2RuntimeInstalled | Should -BeFalse
    }
}
