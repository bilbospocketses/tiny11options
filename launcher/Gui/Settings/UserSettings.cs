using System;
using System.IO;
using System.Text.Json;

namespace Tiny11Options.Launcher.Gui.Settings;

public class UserSettings
{
    // As in MainWindow.xaml and src/Tiny11.WebView2.psm1. A 1920 x 1080 screen at 200% has room for 960 x 492.
    public const int MinWidth = 640;
    public const int MinHeight = 480;

    public int WindowWidth { get; set; } = 1200;
    public int WindowHeight { get; set; } = 900;
    public string Theme { get; set; } = "system";

    /// Last full path the user saved or loaded a profile from. Used by BrowseHandlers
    /// to set the initial directory of profile-save / profile-load dialogs so the
    /// user lands where they last worked. Empty string = never persisted; falls
    /// back to MyDocuments. PORTED: tiny11maker.ps1:225 (legacy initial-dir was
    /// <repo>/config/examples; not portable to Path C since the dir isn't extracted,
    /// so we track per-user state instead — strictly an upgrade in UX).
    public string LastProfilePath { get; set; } = "";

    public static UserSettings Load() => Load(DataFolder.Settings, DataFolder.OldSettings);

    /// Takes the settings over from the old place when there are none at the new one yet.
    internal static UserSettings Load(string path, string oldPath)
    {
        if (!File.Exists(path) && File.Exists(oldPath))
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                WholeFile.Write(path, path + ".tmp", File.ReadAllText(oldPath));
            }
            // Read where they are. The next save, or the next start, puts them in the new place.
            catch { path = oldPath; }
        }
        return Load(path);
    }

    public static UserSettings Load(string path)
    {
        if (!File.Exists(path)) return new UserSettings();

        try
        {
            var json = File.ReadAllText(path);
            var loaded = JsonSerializer.Deserialize<UserSettings>(json);
            if (loaded is null) return new UserSettings();
            loaded.Clamp();
            return loaded;
        }
        catch
        {
            return new UserSettings();
        }
    }

    public void Save(string? path = null)
    {
        path ??= DataFolder.Settings;
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);

        var json = JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true });
        // As a whole: half a file would read as "no settings".
        WholeFile.Write(path, path + ".tmp", json);
    }

    /// Reduces the window size to the screen it opens on.
    public void FitTo(int width, int height)
    {
        WindowWidth = Math.Min(WindowWidth, width);
        WindowHeight = Math.Min(WindowHeight, height);
    }

    private void Clamp()
    {
        if (WindowWidth < MinWidth) WindowWidth = MinWidth;
        if (WindowHeight < MinHeight) WindowHeight = MinHeight;
        if (Theme != "system" && Theme != "light" && Theme != "dark") Theme = "system";
    }
}
