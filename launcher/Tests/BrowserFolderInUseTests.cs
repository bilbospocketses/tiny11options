using System;
using System.IO;
using Tiny11Options.Launcher.Gui.Settings;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// By itself, because only Windows refuses to rename a folder with an open file in it.
public sealed class BrowserFolderInUseTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-browser-").FullName;
    public void Dispose() => Directory.Delete(_dir, recursive: true);

    [Fact]
    public void WhileASecondWindowUsesTheOldBrowserData_TheyStay_AndTheNextStartMovesThem()
    {
        var folder = Path.Combine(_dir, "data", "webview2-userdata");
        var old = Path.Combine(_dir, "installed", "webview2-userdata");
        Directory.CreateDirectory(old);
        File.WriteAllText(Path.Combine(old, "storage"), "the theme");

        using (new FileStream(Path.Combine(old, "storage"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        {
            Assert.Equal(old, DataFolder.ChooseBrowserFolder(folder, old));
            Assert.False(Directory.Exists(folder), "An empty new folder would stop the move for ever.");
        }
        Assert.Equal(folder, DataFolder.ChooseBrowserFolder(folder, old));
        Assert.Equal("the theme", File.ReadAllText(Path.Combine(folder, "storage")));
    }
}
