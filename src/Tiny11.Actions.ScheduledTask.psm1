Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/Tiny11.Hives.psm1" -Force -DisableNameChecking -Global
Import-Module "$PSScriptRoot/Tiny11.Actions.Filesystem.psm1" -DisableNameChecking -Global    # Remove-Tiny11FolderLink

$script:TaskCache = "$(Get-Tiny11HiveMountKey -Hive 'SOFTWARE')\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache"

# ---------- Keys that reg.exe cannot delete ----------
# In a current image (Windows 11, build 26300, x64), administrators own the keys of the tasks and may
# read and delete them, but not write to them. Windows refuses "reg.exe delete" for them all the same.
# It does not refuse an open that asks for no more than to read and to delete, so that is what this
# does. No extra right is switched on, and no owner and no permission in the image is changed. reg.exe
# has no switch for it, so this is the one place where the build itself opens keys of an offline hive.
# These are plain Windows handles, closed on every path before the call returns, and not the .NET
# registry classes, which keep theirs open for an unknown time (see Invoke-Tiny11RegExe).
#
# In two parts, so that a test can put a registry of its own in the place of Windows. Windows
# PowerShell 5.1 compiles it, so it is C# 5.
$script:LockedKeyCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace Tiny11
{
    public static class LockedKey
    {
        // Deletes a key and everything below it. The names lead to it from HKEY_LOCAL_MACHINE.
        public static void Delete(string[] names) { DeleteAt(new IntPtr(unchecked((int)0x80000002)), names, 0); }

        // One name at a time, because Windows follows a registry link in the middle of a path. A link ends it, wherever it is.
        static void DeleteAt(IntPtr parent, string[] names, int index)
        {
            bool last = index == names.Length - 1;
            IntPtr key;
            // REG_OPTION_OPEN_LINK (8) opens a link itself and not what it leads to. KEY_READ, and for the key to be deleted also DELETE.
            int error = Native.RegOpenKeyEx(parent, names[index], 8, last ? 0x30019 : 0x20019, out key);
            if (error == 2) return;     // ERROR_FILE_NOT_FOUND
            if (error != 0) throw new Win32Exception(error);
            try
            {
                int type;
                error = Native.RegQueryValueEx(key, "SymbolicLinkValue", IntPtr.Zero, out type, IntPtr.Zero, IntPtr.Zero);
                if (error == 0 && type == 6) throw new InvalidOperationException("'" + names[index] + "' is a registry link, and it can lead out of the image.");     // REG_LINK
                if (error != 0 && error != 2) throw new Win32Exception(error);
                if (!last) { DeleteAt(key, names, index + 1); return; }
                foreach (string below in Below(key)) DeleteAt(key, new string[] { below }, 0);
            }
            finally { Native.RegCloseKey(key); }
            error = Native.RegDeleteKeyEx(parent, names[index], 0x0100, 0);     // KEY_WOW64_64KEY
            if (error != 0) throw new Win32Exception(error);
        }

        static List<string> Below(IntPtr key)
        {
            List<string> names = new List<string>();
            while (true)
            {
                StringBuilder name = new StringBuilder(256);
                int length = name.Capacity;
                int error = Native.RegEnumKeyEx(key, names.Count, name, ref length, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
                if (error == 259) return names;     // ERROR_NO_MORE_ITEMS
                if (error != 0) throw new Win32Exception(error);
                names.Add(name.ToString());
            }
        }
    }
}

'@
$script:LockedKeyWindows = @'
namespace Tiny11
{
    static class Native
    {
        [DllImport("advapi32.dll", EntryPoint = "RegOpenKeyExW", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern int RegOpenKeyEx(IntPtr parent, string name, int options, int access, out IntPtr key);

        [DllImport("advapi32.dll", ExactSpelling = true)]
        public static extern int RegCloseKey(IntPtr key);

        [DllImport("advapi32.dll", EntryPoint = "RegQueryValueExW", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern int RegQueryValueEx(IntPtr key, string name, IntPtr reserved, out int type, IntPtr data, IntPtr size);

        [DllImport("advapi32.dll", EntryPoint = "RegEnumKeyExW", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern int RegEnumKeyEx(IntPtr key, int index, StringBuilder name, ref int length, IntPtr reserved, IntPtr type, IntPtr typeLength, IntPtr written);

        [DllImport("advapi32.dll", EntryPoint = "RegDeleteKeyExW", CharSet = CharSet.Unicode, ExactSpelling = true)]
        public static extern int RegDeleteKeyEx(IntPtr parent, string name, int view, int reserved);
    }
}
'@

function Invoke-LockedKeyDelete {
    param([Parameter(Mandatory)][string[]]$Names)
    if (-not ('Tiny11.LockedKey' -as [type])) { Add-Type -TypeDefinition ($script:LockedKeyCode + $script:LockedKeyWindows) -ErrorAction Stop }
    [Tiny11.LockedKey]::Delete($Names)
}

function Remove-LockedTaskKey {
    param([Parameter(Mandatory)][string]$Key)
    # Only a task's key in the loaded image, and never one of this PC's own Windows.
    if ($Key -notmatch ('^' + [regex]::Escape($script:TaskCache) + '\\(Tree|Boot|Logon|Maintenance|Plain|Tasks)(\\[^\\]+)+\z')) {
        throw "'$Key' is not the key of a scheduled task in the image, so nothing was done there."
    }
    Invoke-LockedKeyDelete -Names ($Key -replace '^HKLM\\', '').Split('\')
}

function Remove-Tiny11OfflineTaskRegistration {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RelPath)
    # Task Scheduler reads its tasks from TaskCache in the SOFTWARE hive; the XML files under
    # System32\Tasks are only a copy, so deleting them leaves the tasks registered. TaskCache
    # holds one Tree key per folder and task, and each task's Tree key names (value Id) its
    # entry under Tasks and under the trigger lists. Needs the offline SOFTWARE hive loaded.
    # A key that stays is a warning: the post-boot cleanup task unregisters the same tasks.
    $cache = $script:TaskCache
    $tree  = "$cache\Tree\$RelPath"
    if ((Invoke-Tiny11RegExe 'query' $tree).ExitCode -ne 0) { return }

    $ids = @((Invoke-Tiny11RegExe 'query' $tree '/s' '/v' 'Id').Output |
        ForEach-Object { if ("$_" -match '\{[0-9A-Fa-f-]{36}\}') { $Matches[0] } } | Select-Object -Unique)
    $keys = @(foreach ($id in $ids) { foreach ($list in 'Boot', 'Logon', 'Maintenance', 'Plain', 'Tasks') { "$cache\$list\$id" } }) + $tree
    foreach ($key in $keys) {
        if ((Invoke-Tiny11RegExe 'query' $key).ExitCode -ne 0) { continue }
        # What counts is whether the key is gone, and not what a delete says.
        $null = Invoke-Tiny11RegExe 'delete' $key '/f'
        if ((Invoke-Tiny11RegExe 'query' $key).ExitCode -ne 0) { continue }
        $reason = ''
        try { Remove-LockedTaskKey -Key $key } catch { $reason = " $($_.Exception.GetBaseException().Message)" }
        if ((Invoke-Tiny11RegExe 'query' $key).ExitCode -ne 0) { continue }
        Write-Warning "Scheduled task '$RelPath' is still registered in the image: $key could not be deleted.$reason"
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
