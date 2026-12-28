Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Selections.psm1"    # Write-Tiny11WholeFile

# As in the XAML below, in launcher/MainWindow.xaml and in launcher/Gui/Settings/UserSettings.cs.
$script:MinWindowWidth  = 640
$script:MinWindowHeight = 480

function Get-Tiny11UserSettingsPath {
    Join-Path $env:LOCALAPPDATA 'tiny11options\settings.json'
}

function Get-Tiny11UserSettings {
    $path = Get-Tiny11UserSettingsPath
    if (-not (Test-Path $path)) { return [pscustomobject]@{} }
    try {
        Get-Content -Path $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        # Corrupt or unreadable settings file: ignore silently. Returning an empty object
        # means defaults take over; the next save will overwrite.
        [pscustomobject]@{}
    }
}

function Save-Tiny11UserSettings {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)
    $path = Get-Tiny11UserSettingsPath
    $dir  = Split-Path -Parent $path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Settings | ConvertTo-Json -Depth 4
    Write-Tiny11WholeFile -Path $path -Text $json
}

function Get-Tiny11WebView2Version {
    # The launcher csproj's <PackageReference> is the single source of truth for the
    # WebView2 version. Reading it here (instead of hardcoding a copy) means a routine
    # Dependabot bump to the csproj flows through automatically -- the SDK-path
    # resolution below follows it with no second edit, so the two never drift.
    [CmdletBinding()]
    param([string]$CsprojPath)
    if (-not $CsprojPath) {
        $CsprojPath = Join-Path $PSScriptRoot '..\launcher\tiny11options.Launcher.csproj'
    }
    if (-not (Test-Path $CsprojPath)) {
        throw "Cannot resolve the WebView2 version: launcher csproj not found at $CsprojPath."
    }
    $content = Get-Content -Path $CsprojPath -Raw
    if ($content -match '<PackageReference\s+Include="Microsoft\.Web\.WebView2"\s+Version="([^"]+)"') {
        return $Matches[1]
    }
    throw "Cannot resolve the WebView2 version: no Microsoft.Web.WebView2 <PackageReference> in $CsprojPath."
}

function Get-Tiny11WebView2SdkPath {
    [CmdletBinding()]
    param([string]$NugetPackagesRoot, [string]$Version)
    # Resolve the NuGet global packages folder. NUGET_PACKAGES env var overrides
    # the default per Microsoft's NuGet docs on global-packages-and-cache-folders.
    if (-not $NugetPackagesRoot) {
        $NugetPackagesRoot = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $env:USERPROFILE '.nuget\packages' }
    }
    # Version tracks the csproj (single source of truth) unless the caller overrides it.
    if (-not $Version) { $Version = Get-Tiny11WebView2Version }
    # NuGet caches as <root>\<id-lowercased>\<version>\... -- package id is lowercased on disk.
    # Managed wrappers live under lib\<tfm>\; net462 is the right TFM for PowerShell 5.1
    # (.NET Framework 4.x WPF host). Native loader lives under runtimes\win-x64\native\.
    $pkgDir = Join-Path $NugetPackagesRoot "microsoft.web.webview2\$Version"
    [pscustomobject]@{
        VersionDir = $pkgDir
        CoreDll    = Join-Path $pkgDir 'lib\net462\Microsoft.Web.WebView2.Core.dll'
        WpfDll     = Join-Path $pkgDir 'lib\net462\Microsoft.Web.WebView2.Wpf.dll'
        NativeDll  = Join-Path $pkgDir 'runtimes\win-x64\native\WebView2Loader.dll'
    }
}

function Test-Tiny11WebView2SdkPresent {
    [CmdletBinding()]
    param([string]$NugetPackagesRoot)
    $resolveArgs = @{}
    if ($NugetPackagesRoot) { $resolveArgs.NugetPackagesRoot = $NugetPackagesRoot }
    $paths = Get-Tiny11WebView2SdkPath @resolveArgs
    foreach ($p in @($paths.CoreDll, $paths.WpfDll, $paths.NativeDll)) {
        if (-not (Test-Path $p)) {
            throw "WebView2 SDK DLL missing: $p. SDK is resolved from the NuGet global packages folder ($($paths.VersionDir)). Run 'dotnet restore launcher/tiny11options.Launcher.csproj' from the repo root to populate it."
        }
    }
    $paths
}

function Test-Tiny11WebView2RuntimeInstalled {
    $key64   = 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $key32   = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $userKey = 'HKCU:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    foreach ($k in @($key64, $key32, $userKey)) {
        if (Test-Path $k) {
            $item = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
            if ($item -and $item.PSObject.Properties['pv'] -and $item.pv) { return $true }
        }
    }
    $false
}

function Set-Tiny11WizardWindow { param($Window, $WebView) $script:wizardWindow = $Window; $script:wizardWebView = $WebView }
function Get-Tiny11WizardWindow  { $script:wizardWindow }
function Get-Tiny11WizardWebView { $script:wizardWebView }

function Get-WindowSize {
    param([Parameter(Mandatory)]$Settings, [Parameter(Mandatory)][double]$ScreenWidth, [Parameter(Mandatory)][double]$ScreenHeight)
    # The saved size, or 1200 x 900: no larger than the screen it opens on, so that the title bar and the buttons at the
    # bottom are on it, and no smaller than the minimum.
    $width = 1200; $height = 900
    if ($Settings.PSObject.Properties['windowWidth'] -and $Settings.windowWidth) { $width = [double]$Settings.windowWidth }
    if ($Settings.PSObject.Properties['windowHeight'] -and $Settings.windowHeight) { $height = [double]$Settings.windowHeight }
    [pscustomobject]@{
        Width  = [Math]::Max($script:MinWindowWidth, [Math]::Min($width, $ScreenWidth))
        Height = [Math]::Max($script:MinWindowHeight, [Math]::Min($height, $ScreenHeight))
    }
}

function Show-Tiny11Wizard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$UiDir,
        [Parameter(Mandatory)][string]$CatalogJson,
        [Parameter(Mandatory)][hashtable]$MessageHandlers
    )

    if (-not (Test-Tiny11WebView2RuntimeInstalled)) {
        throw "Microsoft Edge WebView2 Runtime is required. On Windows 11 this is preinstalled; on Windows 10 install from https://developer.microsoft.com/microsoft-edge/webview2/."
    }

    $sdk = Test-Tiny11WebView2SdkPresent

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -Path $sdk.CoreDll
    Add-Type -Path $sdk.WpfDll

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        xmlns:wv2="clr-namespace:Microsoft.Web.WebView2.Wpf;assembly=Microsoft.Web.WebView2.Wpf"
        Title="tiny11options" Width="1200" Height="900"
        WindowStartupLocation="CenterScreen"
        MinWidth="640" MinHeight="480">
    <Grid>
        <wv2:WebView2 x:Name="WV"/>
    </Grid>
</Window>
'@

    $reader = [System.Xml.XmlNodeReader]::new(([xml]$xaml))
    $window = [Windows.Markup.XamlReader]::Load($reader)
    $wv = $window.FindName('WV')
    Set-Tiny11WizardWindow $window $wv

    $screen = [System.Windows.SystemParameters]::WorkArea
    $size = Get-WindowSize -Settings (Get-Tiny11UserSettings) -ScreenWidth $screen.Width -ScreenHeight $screen.Height
    $window.Width = $size.Width
    $window.Height = $size.Height

    # Persist user-resized dimensions on close. WPF reports the restore size in Width/Height
    # even when the window is maximized, so this captures the user's intended size.
    $window.add_Closing({
        try {
            Save-Tiny11UserSettings -Settings @{
                windowWidth  = [int]$window.Width
                windowHeight = [int]$window.Height
            }
        } catch {
            # Settings save failures must never block the window from closing.
        }
    }.GetNewClosure())

    $userdata = Join-Path $env:LOCALAPPDATA 'tiny11options\webview2-userdata'
    New-Item -ItemType Directory -Path $userdata -Force | Out-Null

    # Register WebMessageReceived on the WPF control BEFORE init. The control queues the subscription
    # and forwards events once CoreWebView2 init completes. Registering inside CoreWebView2InitializationCompleted
    # leaves the handler in a closure context that doesn't reliably wire up when the runspace is busy in ShowDialog.
    $wv.add_WebMessageReceived({
        param($msgSender, $eventArgs)
        try {
            $msg = $eventArgs.WebMessageAsJson | ConvertFrom-Json
            $reply = Invoke-Tiny11BridgeHandler -Registry $MessageHandlers -Message $msg
            if ($reply) {
                $window.Dispatcher.Invoke([action]{ $wv.CoreWebView2.PostWebMessageAsString($reply) })
            }
        } catch {
            $errReply = ConvertTo-Tiny11BridgeMessage -Type 'handler-error' -Payload @{ message = "$_" }
            $window.Dispatcher.Invoke([action]{ $wv.CoreWebView2.PostWebMessageAsString($errReply) })
        }
    }.GetNewClosure())

    # Post-init setup: virtual host mapping, catalog injection, IsWebMessageEnabled defensive set, navigation.
    $wv.add_CoreWebView2InitializationCompleted({
        param($initSender, $initEventArgs)
        if (-not $initEventArgs.IsSuccess) {
            Write-Warning "WebView2 initialization failed: $($initEventArgs.InitializationException)"
            return
        }
        $wv.CoreWebView2.Settings.IsWebMessageEnabled = $true
        $wv.CoreWebView2.SetVirtualHostNameToFolderMapping(
            'ui.tiny11options', $UiDir,
            [Microsoft.Web.WebView2.Core.CoreWebView2HostResourceAccessKind]::DenyCors
        )
        $injectScript = "window.__tinyCatalog = $CatalogJson;"
        $wv.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync($injectScript) | Out-Null
        $wv.Source = [Uri]'https://ui.tiny11options/index.html'
    }.GetNewClosure())

    # Defer EnsureCoreWebView2Async until the WPF dispatcher is running (after Loaded fires).
    # Calling it earlier throws "EnsureCoreWebView2Async cannot be used before the application's event loop has started running."
    $window.add_Loaded({
        $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $userdata)
        $coreEnv = $envTask.GetAwaiter().GetResult()
        $wv.EnsureCoreWebView2Async($coreEnv) | Out-Null
    }.GetNewClosure())

    [void]$window.ShowDialog()
}

Export-ModuleMember -Function Get-Tiny11WebView2Version, Get-Tiny11WebView2SdkPath, Test-Tiny11WebView2SdkPresent, Test-Tiny11WebView2RuntimeInstalled, Show-Tiny11Wizard, Set-Tiny11WizardWindow, Get-Tiny11WizardWindow, Get-Tiny11WizardWebView, Get-Tiny11UserSettingsPath, Get-Tiny11UserSettings, Save-Tiny11UserSettings
