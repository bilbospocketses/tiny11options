using System.Diagnostics;

namespace Tiny11Options.Launcher.Subprocess;

/// Every Windows PowerShell of the launcher is started here.
internal static class WindowsPowerShell
{
    /// Started from PowerShell 7, the launcher has that version's module folders in PSModulePath. Windows PowerShell
    /// would inherit them, find Get-Acl, Get-FileHash and others there first, and fail to load them. Without the
    /// variable it uses its own folders.
    public static Process? Start(ProcessStartInfo psi)
    {
        psi.Environment.Remove("PSModulePath");
        return Process.Start(psi);
    }
}
