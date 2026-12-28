using System;
using System.IO;

namespace Tiny11Options.Launcher.Gui.Settings;

/// Where the app keeps what belongs to the user. Beside %LOCALAPPDATA%\tiny11options and not in it: Velopack installs the
/// app there, and a newer Setup.exe replaces that folder as a whole.
internal static class DataFolder
{
    public static string Settings => InLocalAppData("tiny11options-data", "settings.json");

    /// The browser data of the page, which holds the theme.
    public static string Browser => InLocalAppData("tiny11options-data", "webview2-userdata");

    // Up to version 1.0.31.
    public static string OldSettings => InLocalAppData("tiny11options", "settings.json");
    public static string OldBrowser => InLocalAppData("tiny11options", "webview2-userdata");

    /// The folder for the browser of this start. The old one is moved when there is no new one yet.
    internal static string ChooseBrowserFolder(string folder, string oldFolder)
    {
        if (Directory.Exists(folder) || !Directory.Exists(oldFolder)) return folder;
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(folder)!);
            Directory.Move(oldFolder, folder);
            return folder;
        }
        // A second window still uses it. An empty new folder would stop every later move, so this start stays with the
        // old one, unless the other window has just moved it.
        catch { return Directory.Exists(folder) ? folder : oldFolder; }
    }

    private static string InLocalAppData(string folder, string name)
        => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), folder, name);
}
