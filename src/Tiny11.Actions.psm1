Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Actions.Registry.psm1"        -Force -DisableNameChecking -Global
Import-Module "$PSScriptRoot/Tiny11.Actions.Filesystem.psm1"      -Force -DisableNameChecking -Global
Import-Module "$PSScriptRoot/Tiny11.Actions.ScheduledTask.psm1"   -Force -DisableNameChecking -Global
Import-Module "$PSScriptRoot/Tiny11.Actions.ProvisionedAppx.psm1" -Force -DisableNameChecking -Global

function Invoke-Tiny11Action {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)
    switch ($Action.type) {
        'registry'              { Invoke-RegistryAction            -Action $Action -ScratchDir $ScratchDir }
        'registry-pattern-zero' { Invoke-RegistryPatternZeroAction -Action $Action -ScratchDir $ScratchDir }
        'filesystem'            { Invoke-FilesystemAction          -Action $Action -ScratchDir $ScratchDir }
        'scheduled-task'        { Invoke-ScheduledTaskAction       -Action $Action -ScratchDir $ScratchDir }
        'provisioned-appx'      { Invoke-ProvisionedAppxAction     -Action $Action -ScratchDir $ScratchDir }
        default                 { throw "Unknown action type: $($Action.type)" }
    }
}

function Get-Tiny11ActionOnlineCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action)
    switch ($Action.type) {
        'registry'              { Get-Tiny11RegistryOnlineCommand            -Action $Action }
        'registry-pattern-zero' { Get-Tiny11RegistryPatternZeroOnlineCommand -Action $Action }
        'filesystem'            { Get-Tiny11FilesystemOnlineCommand          -Action $Action }
        'scheduled-task'        { Get-Tiny11ScheduledTaskOnlineCommand       -Action $Action }
        'provisioned-appx'      { Get-Tiny11ProvisionedAppxOnlineCommand     -Action $Action }
        default                 { throw "Unknown action type: $($Action.type)" }
    }
}

# A11/v1.0.3: catalog-iteration helpers extracted from Tiny11.Worker.psm1 so
# both Worker and Core build pipelines can apply catalog actions at offline
# build time. Pre-v1.0.3, these lived in Worker only -- Core mode skipped
# offline catalog application entirely (relied on the post-boot cleanup task
# at first boot via SetupComplete.cmd). With Core + -NoPostBootCleanup, that
# meant the catalog was NEVER applied. Moving the helpers here lets Core's
# Invoke-Tiny11CoreBuildPipeline call them directly inside its Phase 9 hive
# mount window, restoring symmetry with Worker.

function Get-Tiny11ApplyItems {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Catalog, [Parameter(Mandatory)][hashtable]$ResolvedSelections)
    $Catalog.Items | Where-Object { $ResolvedSelections[$_.id].EffectiveState -eq 'apply' }
}

function Get-ApplyPlan {
    # The selected items in the two parts a build applies them in: those that remove apps, which
    # need DISM, and the others, which need the image's registry. An item that does both is in both.
    param($Catalog, [hashtable]$ResolvedSelections)
    # @(): with nothing selected the filter returns $null, which has no Count.
    $items = @(Get-Tiny11ApplyItems -Catalog $Catalog -ResolvedSelections $ResolvedSelections)
    @{
        Apps  = @($items | Where-Object { @($_.actions | Where-Object { $_.type -eq 'provisioned-appx' }).Count })
        Other = @($items | Where-Object { -not @($_.actions).Count -or @($_.actions | Where-Object { $_.type -ne 'provisioned-appx' }).Count })
    }
}

function Get-ItemName {
    param($Item)
    if ($Item -is [hashtable]) { $Item['displayName'] } elseif ($Item.PSObject.Properties['displayName']) { $Item.displayName } else { $Item.id }
}

function Write-ApplyProgress {
    param($Item, [int]$Number, [int]$Total, [int]$Percent, [scriptblock]$ProgressCallback)
    & $ProgressCallback @{ phase='apply'; step="$Number of $Total : $(Get-ItemName -Item $Item)"; percent=$Percent; itemId=$Item.id }
}

function Write-AbsentApp {
    # A selected app that is not in the image leaves nothing to remove. That is normal, the catalog
    # names apps of many versions of Windows, so all of them go into one line of the log. Not normal
    # is an app that Microsoft has renamed: it stays, and without a word nobody would know.
    param($Items, $Catalog, [string[]]$Packages, [scriptblock]$ProgressCallback, [int]$Percent)
    $absent = @(foreach ($item in $Items) {
        foreach ($action in $item.actions) {
            if ($action.type -ne 'provisioned-appx' -or @(Find-ProvisionedAppxPackage -Action $action -Packages $Packages).Count) { continue }
            [pscustomobject]@{ Name = Get-ItemName -Item $item; Package = $action.packagePrefix }
        }
    })
    if (-not $absent.Count) { return }
    & $ProgressCallback @{ phase='apps-absent'; step="Selected, but not in this edition of Windows ($($absent.Count)): $($absent.Package -join ', ')"; percent=$Percent }

    # Renamed so far: the publisher's part, as from Microsoft.Windows.CrossDevice to
    # MicrosoftWindows.CrossDevice. An app the catalog names itself is no new name.
    $known = @(foreach ($item in $Catalog.Items) { foreach ($action in $item.actions) { if ($action.type -eq 'provisioned-appx') { $action.packagePrefix } } })
    $unknown = @($Packages | ForEach-Object { ($_ -split '_')[0] } | Where-Object { $_ -notin $known } | Select-Object -Unique)
    foreach ($a in $absent) {
        foreach ($there in $unknown) {
            if (($there -split '\.')[-1] -ne ($a.Package -split '\.')[-1]) { continue }
            Write-Warning "'$($a.Name)' ($($a.Package)) is not in this image, but $there is. It may be the same app under a new name, and it is not removed."
        }
    }
}

function Invoke-Tiny11AppRemoval {
    # Removes the apps of the selected items from the image. Call it before any hive
    # of the image is loaded: a real build that loaded them first removed none of the apps.
    # One hive is enough, SOFTWARE or SYSTEM: DISM then ends with 32 and lists no app (measured).
    # Invoke-Tiny11ApplyActions does the rest, with the hives.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Catalog,
        [Parameter(Mandatory)][hashtable]$ResolvedSelections,
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][scriptblock]$ProgressCallback,
        # What the user can do about an app that does not go. Standard and Core differ there.
        [Parameter(Mandatory)][string]$WayOut,
        [int]$PercentFrom = 0,
        [int]$PercentTo = 100
    )
    $plan = Get-ApplyPlan -Catalog $Catalog -ResolvedSelections $ResolvedSelections
    $items = $plan.Apps
    if (-not $items.Count) { return }

    # Not the list of an earlier build with the same scratch folder.
    Clear-Tiny11AppxPackageCache -ScratchDir $ScratchDir
    # @() makes a copy: the module's own list loses every app that is removed.
    $before = @(Get-ProvisionedAppxPackagesFromImage -ScratchDir $ScratchDir)
    if (-not $before.Count) {
        throw "DISM lists no app at all in this image, so none of the $($items.Count) selected app removals could be done. If this edition of Windows really comes without apps, only a Standard build with none of those items selected can build it."
    }
    Write-AbsentApp -Items $items -Catalog $Catalog -Packages $before -ProgressCallback $ProgressCallback -Percent $PercentFrom
    $i = 0
    foreach ($item in $items) {
        $i++
        Write-ApplyProgress -Item $item -Number $i -Total ($items.Count + $plan.Other.Count) -Percent ($PercentFrom + [int](($PercentTo - $PercentFrom) * $i / $items.Count)) -ProgressCallback $ProgressCallback
        foreach ($action in $item.actions) {
            if ($action.type -ne 'provisioned-appx') { continue }
            try { Invoke-Tiny11Action -Action $action -ScratchDir $ScratchDir }
            catch { throw "'$(Get-ItemName -Item $item)' could not be removed from the image. $WayOut DISM said: $($_.Exception.Message)" }
        }
    }
    # What DISM reports as removed is looked at again: the ISO must not be called complete with a
    # selected app in it. An app this edition never had is in neither list.
    Clear-Tiny11AppxPackageCache -ScratchDir $ScratchDir
    $after = @(Get-ProvisionedAppxPackagesFromImage -ScratchDir $ScratchDir)
    $actions = @(foreach ($item in $items) { $item.actions | Where-Object { $_.type -eq 'provisioned-appx' } })
    $left = @(foreach ($action in $actions) { Find-ProvisionedAppxPackage -Action $action -Packages $after })
    if ($left.Count) { throw "Selected for removal, but still in the image after DISM reported success: $($left -join ', '). $WayOut" }
    # That says something only when the second list is whole: every app that was to stay must be in it.
    $chosen = @(foreach ($action in $actions) { Find-ProvisionedAppxPackage -Action $action -Packages $before })
    $missing = @($before | Where-Object { $_ -notin $chosen -and $_ -notin $after })
    if ($missing.Count) { throw "DISM's list of apps after the removal is not whole, so whether the selected apps are gone is not known. Missing in it, although nobody removed them ($($missing.Count)): $($missing -join ', ')" }
}

function Invoke-Tiny11ApplyActions {
    # Everything of the selected items but their apps, with the hives of the image loaded. The apps
    # are Invoke-Tiny11AppRemoval's, before this.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Catalog,
        [Parameter(Mandatory)][hashtable]$ResolvedSelections,
        [Parameter(Mandatory)][string]$ScratchDir,
        [Parameter(Mandatory)][scriptblock]$ProgressCallback,
        # The part of the whole build this phase covers, so the bar does not fill up and jump back.
        [int]$PercentFrom = 0,
        [int]$PercentTo = 100
    )
    $plan = Get-ApplyPlan -Catalog $Catalog -ResolvedSelections $ResolvedSelections
    $items = $plan.Other; $before = $plan.Apps.Count; $i = 0
    foreach ($item in $items) {
        $i++
        Write-ApplyProgress -Item $item -Number ($before + $i) -Total ($before + $items.Count) -Percent ($PercentFrom + [int](($PercentTo - $PercentFrom) * $i / $items.Count)) -ProgressCallback $ProgressCallback
        foreach ($action in $item.actions) { if ($action.type -ne 'provisioned-appx') { Invoke-Tiny11Action -Action $action -ScratchDir $ScratchDir } }
    }
}

Export-ModuleMember -Function Invoke-Tiny11Action, Get-Tiny11ActionOnlineCommand, Get-Tiny11ApplyItems, Invoke-Tiny11AppRemoval, Invoke-Tiny11ApplyActions
