using System;
using System.IO;
using System.Text.Json;
using Tiny11Options.Launcher.Gui.Settings;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class UserSettingsTests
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
            Assert.True(s.WindowWidth >= 1000);
            Assert.True(s.WindowHeight >= 750);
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
}
