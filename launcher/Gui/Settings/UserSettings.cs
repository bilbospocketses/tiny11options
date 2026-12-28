using System;
using System.IO;
using System.Text.Json;

namespace Tiny11Options.Launcher.Gui.Settings;

public class UserSettings
{
    public const int MinWidth = 1000;
    public const int MinHeight = 750;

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
                File.Copy(oldPath, path + ".tmp", overwrite: true);
                File.Move(path + ".tmp", path);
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
        // Written beside the old file and then put in its place, so a crash cannot leave half a file, which would
        // read as "no settings".
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, json);
        File.Move(temporary, path, overwrite: true);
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
