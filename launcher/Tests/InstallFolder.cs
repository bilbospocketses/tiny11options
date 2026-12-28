using System;
using System.IO;
using System.Text.RegularExpressions;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// Velopack installs into %LOCALAPPDATA%\<packId>. An uninstall, and Setup.exe when the app is already there, delete that
/// whole folder.
internal static class InstallFolder
{
    public static void AssertDoesNotHold(string path)
    {
        var release = File.ReadAllText(Path.Combine(Ui.UiBrowser.RepoRoot, ".github", "workflows", "release.yml"));
        var packId = Regex.Match(release, "'--packId', '([^']+)'").Groups[1].Value;
        Assert.NotEqual("", packId);

        var install = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), packId) + Path.DirectorySeparatorChar;
        Assert.False(path.StartsWith(install, StringComparison.OrdinalIgnoreCase), $"{path} is in {install}");
    }
}
