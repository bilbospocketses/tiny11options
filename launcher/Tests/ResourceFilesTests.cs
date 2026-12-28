using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using Tiny11Options.Launcher.Extraction;
using Tiny11Options.Launcher.Gui;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public sealed class ResourceFilesTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-extract-").FullName;
    private static readonly Dictionary<string, byte[]> Files = new()
    {
        ["a.ps1"] = Encoding.UTF8.GetBytes("aaa"),
        ["src/b.psm1"] = Encoding.UTF8.GetBytes("bbb"),
    };

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    private string Read(string name) => File.ReadAllText(Path.Combine(_dir, name));

    [Fact]
    public void Sync_WritesWhatIsMissing_AndRepairsWhatWasChanged()
    {
        ResourceFiles.Sync(_dir, Files);
        File.WriteAllText(Path.Combine(_dir, "a.ps1"), "planted");
        File.Delete(Path.Combine(_dir, "src", "b.psm1"));

        ResourceFiles.Sync(_dir, Files);
        Assert.Equal("aaa", Read("a.ps1"));
        Assert.Equal("bbb", Read("src/b.psm1"));
        Assert.Equal(2, Directory.GetFiles(_dir, "*", SearchOption.AllDirectories).Length);
    }

    [Fact]
    public void Sync_LeavesARightFileAlone()
    {
        // Another launcher may be reading it.
        ResourceFiles.Sync(_dir, Files);
        var past = new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc);
        File.SetLastWriteTimeUtc(Path.Combine(_dir, "a.ps1"), past);
        ResourceFiles.Sync(_dir, Files);
        Assert.Equal(past, File.GetLastWriteTimeUtc(Path.Combine(_dir, "a.ps1")));
    }

    [Fact]
    public void TheScripts_AreComplete_AndHoldNoPageFile()
    {
        var names = ResourceFiles.Scripts().Keys.ToArray();
        foreach (var name in new[] { "tiny11maker.ps1", "tiny11maker-from-config.ps1", "tiny11Coremaker-from-config.ps1", "tiny11-cancel-cleanup.ps1",
                                     "tiny11-iso-validate.ps1", "tiny11-profile-validate.ps1", "autounattend.template.xml", "catalog/catalog.json", "src/Tiny11.Worker.psm1" })
            Assert.Contains(name, names);
        Assert.DoesNotContain(names, n => n.StartsWith("ui/") || n.EndsWith(".resources") || n == "test-fixture.txt");
    }

    [Fact]
    public void ThePage_LoadsItsFilesByTheAppVersion()
    {
        var page = ResourceFiles.Page();
        Assert.Equal(new[] { "app.js", "index.html", "style.css" }, page.Keys.Order());
        var html = Encoding.UTF8.GetString(page["index.html"]);
        var query = "?v=" + AppVersion.Current().TrimStart('v');
        Assert.Contains($"href=\"style.css{query}\"", html);
        Assert.Contains($"src=\"app.js{query}\"", html);
    }
}
