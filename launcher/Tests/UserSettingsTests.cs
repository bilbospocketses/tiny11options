using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using Tiny11Options.Launcher.Gui.Settings;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public sealed class UserSettingsTests : IDisposable
{
    private static string TempPath() =>
        Path.Combine(Path.GetTempPath(), $"tiny11-settings-{Guid.NewGuid():N}.json");

    [Fact]
    public void Load_ReturnsDefaults_WhenFileMissing()
    {
        var path = TempPath();
        var s = UserSettings.Load(path);
        Assert.NotNull(s);
        Assert.Equal(1200, s.WindowWidth);
        Assert.Equal(900, s.WindowHeight);
    }

    [Fact]
    public void Save_ThenLoad_RoundTrips()
    {
        var path = TempPath();
        try
        {
            var original = new UserSettings { WindowWidth = 1500, WindowHeight = 1000, Theme = "dark" };
            original.Save(path);

            var loaded = UserSettings.Load(path);
            Assert.Equal(1500, loaded.WindowWidth);
            Assert.Equal(1000, loaded.WindowHeight);
            Assert.Equal("dark", loaded.Theme);
        }
        finally { if (File.Exists(path)) File.Delete(path); }
    }

    [Fact]
    public void Load_ReturnsDefaults_WhenJsonCorrupt()
    {
        var path = TempPath();
        try
        {
            File.WriteAllText(path, "{ corrupt json");
            var s = UserSettings.Load(path);
            Assert.Equal(1200, s.WindowWidth);
        }
        finally { if (File.Exists(path)) File.Delete(path); }
    }

    [Fact]
    public void LastProfilePath_RoundTrips()
    {
        var path = TempPath();
        try
        {
            var original = new UserSettings { LastProfilePath = "C:\\foo\\bar.json" };
            original.Save(path);

            var loaded = UserSettings.Load(path);
            Assert.Equal("C:\\foo\\bar.json", loaded.LastProfilePath);
        }
        finally { if (File.Exists(path)) File.Delete(path); }
    }

    [Fact]
    public void LastProfilePath_DefaultsToEmpty_WhenFileMissing()
    {
        var path = TempPath();
        var s = UserSettings.Load(path);
        Assert.Equal("", s.LastProfilePath);
    }

    [Fact]
    public void Load_ClampsBelowMinimumWindowSize()
    {
        var path = TempPath();
        try
        {
            File.WriteAllText(path, JsonSerializer.Serialize(new { WindowWidth = 200, WindowHeight = 200 }));
            var s = UserSettings.Load(path);
            Assert.Equal((640, 480), (s.WindowWidth, s.WindowHeight));
        }
        finally { if (File.Exists(path)) File.Delete(path); }
    }

    [Fact]
    public void ASizeThatFitsASmallScreen_IsKept()
    {
        var path = TempPath();
        try
        {
            // The work area of a 1920 x 1080 screen at 200%, less a little.
            new UserSettings { WindowWidth = 900, WindowHeight = 490 }.Save(path);
            var s = UserSettings.Load(path);
            Assert.Equal((900, 490), (s.WindowWidth, s.WindowHeight));
        }
        finally { if (File.Exists(path)) File.Delete(path); }
    }

    [Fact]
    public void FitTo_ReducesTheSizeToTheScreen_AndNeverEnlargesIt()
    {
        var s = new UserSettings { WindowWidth = 3800, WindowHeight = 900 };
        s.FitTo(1920, 1040);
        Assert.Equal((1920, 900), (s.WindowWidth, s.WindowHeight));
    }

    [Fact]
    public void Save_ReplacesTheFileAsAWhole()
    {
        var path = TempPath();
        try
        {
            new UserSettings { WindowWidth = 1500 }.Save(path);
            new UserSettings { WindowWidth = 1600 }.Save(path);
            Assert.Equal(1600, UserSettings.Load(path).WindowWidth);
            Assert.False(File.Exists(path + ".tmp"));

            // A save that cannot finish leaves the old settings as they were.
            Directory.CreateDirectory(path + ".tmp");
            Assert.ThrowsAny<Exception>(() => new UserSettings { WindowWidth = 1700 }.Save(path));
            Assert.Equal(1600, UserSettings.Load(path).WindowWidth);
        }
        finally
        {
            File.Delete(path);
            if (Directory.Exists(path + ".tmp")) Directory.Delete(path + ".tmp");
        }
    }

    // --- where the app keeps them ---

    [Fact]
    public void WhatTheAppKeeps_IsNotInTheInstallFolder()
    {
        InstallFolder.AssertDoesNotHold(DataFolder.Settings);
        InstallFolder.AssertDoesNotHold(DataFolder.Browser);
        Assert.Equal(Path.GetDirectoryName(DataFolder.Settings), Path.GetDirectoryName(DataFolder.Browser));
    }

    [Fact]
    public void NoOtherCode_ChoosesAPlaceForWhatTheAppKeeps()
    {
        var launcher = Path.Combine(Ui.UiBrowser.RepoRoot, "launcher");
        var files = Directory.EnumerateFiles(launcher, "*.cs", SearchOption.AllDirectories)
            .Where(file => Path.GetRelativePath(launcher, file).Split(Path.DirectorySeparatorChar)[0] is not ("Tests" or "obj" or "bin"))
            .Where(file => File.ReadAllText(file).Contains("SpecialFolder.LocalApplicationData"))
            .Select(Path.GetFileName).Order();
        Assert.Equal(new[] { "AutoScratchPath.cs", "DataFolder.cs" }, files);
    }

    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-settings-").FullName;
    public void Dispose() => Directory.Delete(_dir, recursive: true);

    private string InDataFolder => Path.Combine(_dir, "data", "settings.json");

    // As an older version left it.
    private string InInstallFolder()
    {
        var path = Path.Combine(_dir, "installed", "settings.json");
        new UserSettings { WindowWidth = 1500, LastProfilePath = @"D:\p.json" }.Save(path);
        return path;
    }

    [Fact]
    public void TheSettingsOfAnOlderVersion_AreTakenOverOnce()
    {
        var old = InInstallFolder();
        var loaded = UserSettings.Load(InDataFolder, old);
        Assert.Equal((1500, @"D:\p.json"), (loaded.WindowWidth, loaded.LastProfilePath));
        Assert.Equal(File.ReadAllText(old), File.ReadAllText(InDataFolder));  // also when the app is never closed properly
        Assert.Equal(new[] { InDataFolder }, Directory.GetFileSystemEntries(Path.GetDirectoryName(InDataFolder)!));

        new UserSettings { WindowWidth = 1600 }.Save(InDataFolder);
        Assert.Equal(1600, UserSettings.Load(InDataFolder, old).WindowWidth);
        File.Delete(old);
        Assert.Equal(1600, UserSettings.Load(InDataFolder, old).WindowWidth);
    }

    [Fact]
    public void SettingsThatCannotBeCopied_AreStillUsed_AndTheNextStartTriesAgain()
    {
        var old = InInstallFolder();
        File.WriteAllText(Path.Combine(_dir, "data"), "a file where the folder should be");
        Assert.Equal(1500, UserSettings.Load(InDataFolder, old).WindowWidth);

        File.Delete(Path.Combine(_dir, "data"));
        Directory.CreateDirectory(InDataFolder + ".tmp");  // stops the copy half-way
        Assert.Equal(1500, UserSettings.Load(InDataFolder, old).WindowWidth);
        Assert.False(File.Exists(InDataFolder));

        Directory.Delete(InDataFolder + ".tmp");
        UserSettings.Load(InDataFolder, old);
        Assert.True(File.Exists(InDataFolder));
    }

    [Fact]
    public void WithoutAnySettings_TheDefaultsAreUsed_AndNothingIsWritten()
    {
        Assert.Equal(1200, UserSettings.Load(InDataFolder, Path.Combine(_dir, "installed", "settings.json")).WindowWidth);
        Assert.Empty(Directory.GetFileSystemEntries(_dir));
    }

    // --- the browser data, which hold the theme ---

    private string NewBrowserFolder => Path.Combine(_dir, "data", "webview2-userdata");

    private string OldBrowserFolder(string content = "the theme")
    {
        var folder = Path.Combine(_dir, "installed", "webview2-userdata");
        Directory.CreateDirectory(Path.Combine(folder, "Default"));
        File.WriteAllText(Path.Combine(folder, "Default", "storage"), content);
        return folder;
    }

    private static string ContentOf(string folder) => File.ReadAllText(Path.Combine(folder, "Default", "storage"));

    [Fact]
    public void TheBrowserDataOfAnOlderVersion_AreMovedOnce()
    {
        var old = OldBrowserFolder();
        Assert.Equal(NewBrowserFolder, DataFolder.ChooseBrowserFolder(NewBrowserFolder, old));
        Assert.Equal("the theme", ContentOf(NewBrowserFolder));
        Assert.False(Directory.Exists(old));
        Assert.Equal(NewBrowserFolder, DataFolder.ChooseBrowserFolder(NewBrowserFolder, old));
        Assert.Equal("the theme", ContentOf(NewBrowserFolder));
    }

    [Fact]
    public void BrowserDataThatCannotBeMoved_AreUsedWhereTheyAre_AndTheNextStartMovesThem()
    {
        var old = OldBrowserFolder();
        File.WriteAllText(Path.Combine(_dir, "data"), "a file where the folder should be");
        Assert.Equal(old, DataFolder.ChooseBrowserFolder(NewBrowserFolder, old));
        Assert.Equal("the theme", ContentOf(old));

        File.Delete(Path.Combine(_dir, "data"));
        Assert.Equal(NewBrowserFolder, DataFolder.ChooseBrowserFolder(NewBrowserFolder, old));
        Assert.Equal("the theme", ContentOf(NewBrowserFolder));
    }

    [Fact]
    public void WithBrowserDataInBothPlaces_TheNewOnesAreUsed_AndNeitherChanges()
    {
        var old = OldBrowserFolder("old");
        Directory.CreateDirectory(Path.Combine(NewBrowserFolder, "Default"));
        File.WriteAllText(Path.Combine(NewBrowserFolder, "Default", "storage"), "new");
        Assert.Equal(NewBrowserFolder, DataFolder.ChooseBrowserFolder(NewBrowserFolder, old));
        Assert.Equal(("new", "old"), (ContentOf(NewBrowserFolder), ContentOf(old)));
    }

    [Fact]
    public void WithoutAnyBrowserData_TheNewPlaceIsUsed()
    {
        Assert.Equal(NewBrowserFolder, DataFolder.ChooseBrowserFolder(NewBrowserFolder, Path.Combine(_dir, "installed", "webview2-userdata")));
        Assert.Empty(Directory.GetFileSystemEntries(_dir));
    }
}
