Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1" -Force -DisableNameChecking -Global
Import-Module "$PSScriptRoot/Tiny11.Actions.Filesystem.psm1" -DisableNameChecking -Global    # Remove-Tiny11FolderLink

function Remove-Tiny11OfflineTaskRegistration {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RelPath)
    # Task Scheduler reads its tasks from TaskCache in the SOFTWARE hive; the XML files under
    # System32\Tasks are only a copy, so deleting them leaves the tasks registered. TaskCache
    # holds one Tree key per folder and task, and each task's Tree key names (value Id) its
    # entry under Tasks and under the trigger lists. Needs the offline SOFTWARE hive loaded.
    # A refused delete is a warning: the post-boot cleanup task unregisters the same tasks.
    $cache = "$(Get-Tiny11HiveMountKey -Hive 'SOFTWARE')\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache"
    $tree  = "$cache\Tree\$RelPath"
    if ((Invoke-Tiny11RegExe 'query' $tree).ExitCode -ne 0) { return }

    $ids = @((Invoke-Tiny11RegExe 'query' $tree '/s' '/v' 'Id').Output |
        ForEach-Object { if ("$_" -match '\{[0-9A-Fa-f-]{36}\}') { $Matches[0] } } | Select-Object -Unique)
    $keys = @(foreach ($id in $ids) { foreach ($list in 'Boot', 'Logon', 'Maintenance', 'Plain', 'Tasks') { "$cache\$list\$id" } }) + $tree
    foreach ($key in $keys) {
        if ((Invoke-Tiny11RegExe 'query' $key).ExitCode -ne 0) { continue }
        $deleted = Invoke-Tiny11RegExe 'delete' $key '/f'
        if ($deleted.ExitCode -ne 0) { Write-Warning "Scheduled task '$RelPath' is still registered in the image: reg.exe could not delete $key (exit $($deleted.ExitCode))." }
    }
}

function Invoke-ScheduledTaskAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action, [Parameter(Mandatory)][string]$ScratchDir)

    if ($Action.op -ne 'remove') { throw "Invalid scheduled-task op: $($Action.op)" }

    $tasksRoot = Join-Path $ScratchDir 'Windows\System32\Tasks'
    $relPath = $Action.path -replace '/','\'
    $full = Join-Path $tasksRoot $relPath
    Assert-Tiny11InsideImage -ImageRoot $ScratchDir -Path $full

    Remove-Tiny11OfflineTaskRegistration -RelPath $relPath

    if (-not (Test-Path -LiteralPath $full)) { return }
    # Also for a single task: at a folder link in its place, Windows PowerShell 5.1 asks a question.
    Remove-Tiny11FolderLink -Path $full     # throws when a link could be left, and that ends the build
    if (-not (Test-Path -LiteralPath $full)) { return }     # it was a link itself
    Remove-Item -LiteralPath $full -Recurse:([bool]$Action.recurse) -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $full) { Write-Warning "The task files under '$relPath' could not be removed from the image." }
}

function Get-Tiny11ScheduledTaskOnlineCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Action)

    if ($Action.op -ne 'remove') { throw "Invalid scheduled-task op: $($Action.op)" }
    $relPath = $Action.path -replace '/', '\'

    # P8 finding: previously this emitted Remove-PathIfPresent against
    # $env:SystemRoot\System32\Tasks\<relPath>, deleting only the task XML file.
    # That leaves the Task Scheduler service's registry-cache entries
    # (HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\
    #  {Tasks,Tree}) intact, so any task Windows servicing re-registers via a
    # registry-only mechanism (observed: CEIP Consolidator/UsbCeip, WER
    # QueueReporting) remains Ready and fires on its trigger. Unregister-
    # ScheduledTask clears both layers atomically.
    if ([bool]$Action.recurse) {
        # Folder removal: unregister every task at or under the path.
        ,([pscustomobject]@{
            Kind        = 'Unregister-ScheduledTaskFolder'
            Args        = [ordered]@{ TaskPathPrefix = '\' + $relPath + '\' }
            Description = "Unregister scheduled tasks under folder '$relPath' (recurse)"
        })
    } else {
        # Leaf task: split the path into parent folder + task name. Task
        # Scheduler's TaskPath argument uses leading + trailing backslashes.
        $parent = Split-Path -Path $relPath -Parent
        $leaf   = Split-Path -Path $relPath -Leaf
        $taskPathArg = if ($parent) { '\' + $parent + '\' } else { '\' }
        ,([pscustomobject]@{
            Kind        = 'Unregister-ScheduledTaskIfPresent'
            Args        = [ordered]@{ TaskPath = $taskPathArg; TaskName = $leaf }
            Description = "Unregister scheduled task '$relPath'"
        })
    }
}

Export-ModuleMember -Function Invoke-ScheduledTaskAction, Remove-Tiny11OfflineTaskRegistration, Get-Tiny11ScheduledTaskOnlineCommand
