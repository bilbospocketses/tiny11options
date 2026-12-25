using System;
using System.IO;

namespace Tiny11Options.Launcher.Subprocess;

/// The Windows programs the launcher starts, by full path. With a bare name, Windows looks in the launcher's own folder
/// and in the current folder first, so a powershell.exe planted there would run as administrator.
internal static class SystemTools
{
    public static string PowerShell { get; } =
        Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");

    public static string Explorer { get; } =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
}
