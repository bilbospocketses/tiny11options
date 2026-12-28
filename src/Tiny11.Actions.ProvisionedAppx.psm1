Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1" -Force -DisableNameChecking -Global

$script:packageCache = @{}

function Clear-Tiny11AppxPackageCache {
    [CmdletBinding()] param([string]$ScratchDir)
    if ($ScratchDir) { $script:packageCache.Remove($ScratchDir) | Out-Null }
    else { $script:packageCache.Clear() }
}

function Get-ProvisionedAppxPackagesFromImage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ScratchDir)
    if ($script:packageCache.ContainsKey($ScratchDir)) {
        return $script:packageCache[$ScratchDir]
    }
    # A failed listing must stop the build: as an empty list it would remove nothing, and the
    # ISO would be reported as good.
    $result = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @('/English', "/image:$ScratchDir", '/Get-ProvisionedAppxPackages')
    if ($result.ExitCode -ne 0) { throw "dism /Get-ProvisionedAppxPackages failed (exit $($result.ExitCode)): $($result.Output -join ' ')" }
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $result.Output) {
        if ($line -match '^PackageName\s*:\s*(.+)$') { $list.Add($matches[1].Trim()) }
    }
    $script:packageCache[$ScratchDir] = $list
    $list
}

function Invoke-DismRemoveAppx {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ScratchDir, [Parameter(Mandatory)][string]$PackageName)
    foreach ($try in 1, 2) {
        $result = Invoke-Tiny11HostTool -Name 'dism.exe' -Arguments @('/English', "/image:$ScratchDir", '/Remove-ProvisionedAppxPackage', "/PackageName:$PackageName")
        # 32: another program, a virus scanner for example, has a file of the image open. Often only for a moment.
        if ($result.ExitCode -ne 32 -or $try -eq 2) { break }
        Start-Sleep -Seconds 3
    }
    if ($result.ExitCode -ne 0) { throw "dism /Remove-ProvisionedAppxPackage failed for $PackageName (exit $($result.ExitCode)): $($result.Output -join ' ')" }
    if ($script:packageCache.ContainsKey($ScratchDir)) {
        $null = $script:packageCache[$ScratchDir].Remove($PackageName)
    }
}

function Find-ProvisionedAppxPackage {
    # The packages in this list of DISM's that the action is about.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Packages)
    # An empty packagePrefix names no package. Treat as catalog corruption.
    if ([string]::IsNullOrWhiteSpace($Action.packagePrefix)) {
        throw "provisioned-appx action requires a non-empty 'packagePrefix' (empty prefix would match all packages)"
    }
    # The whole package name up to its "_", as the post-boot cleanup matches it:
    # 'Microsoft.WindowsTerminal' must not take 'Microsoft.WindowsTerminalPreview' too.
    $pattern = [WildcardPattern]::Escape($Action.packagePrefix) + '_*'
    $Packages | Where-Object { $_ -like $pattern }
}

function Invoke-ProvisionedAppxAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)
    $packages = @(Get-ProvisionedAppxPackagesFromImage -ScratchDir $ScratchDir)
    foreach ($pkg in @(Find-ProvisionedAppxPackage -Action $Action -Packages $packages)) { Invoke-DismRemoveAppx -ScratchDir $ScratchDir -PackageName $pkg }
}

function Get-Tiny11ProvisionedAppxOnlineCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action)

    # Same empty-prefix guard as the offline dispatcher: the generated cleanup
    # script would otherwise emit Remove-AppxByPackagePrefix -Prefix '' which
    # matches everything at runtime.
    if ([string]::IsNullOrWhiteSpace($Action.packagePrefix)) {
        throw "provisioned-appx action requires a non-empty 'packagePrefix' (empty prefix would match all packages)"
    }

    ,([pscustomobject]@{
        Kind        = 'Remove-AppxByPackagePrefix'
        Args        = [ordered]@{ Prefix = $Action.packagePrefix }
        Description = "Remove provisioned + installed appx '$($Action.packagePrefix)'"
    })
}

Export-ModuleMember -Function Invoke-ProvisionedAppxAction, Find-ProvisionedAppxPackage, Get-ProvisionedAppxPackagesFromImage, Invoke-DismRemoveAppx, Clear-Tiny11AppxPackageCache, Get-Tiny11ProvisionedAppxOnlineCommand
