using System;
using System.IO;
using System.Linq;
using Tiny11Options.Launcher.Gui.Settings;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class WholeFileTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-whole-").FullName;
    public void Dispose() => Directory.Delete(_dir, recursive: true);

    [Fact]
    public void AFileIsWritten_AndReplaced_AndNothingElseIsLeft()
    {
        var path = Path.Combine(_dir, "profile.json");
        WholeFile.Write(path, "a much longer first text");
        WholeFile.Write(path, "é");
        Assert.Equal(new byte[] { 0xC3, 0xA9 }, File.ReadAllBytes(path));  // UTF-8 without a byte order mark
        Assert.Equal(new[] { path }, Directory.GetFileSystemEntries(_dir));
    }

    [Fact]
    public void AWriteThatCannotFinish_LeavesTheOldFile()
    {
        var path = Path.Combine(_dir, "profile.json");
        WholeFile.Write(path, "old");
        var blocked = Path.Combine(_dir, "blocked");
        Directory.CreateDirectory(blocked);
        Assert.ThrowsAny<Exception>(() => WholeFile.Write(path, blocked, "new"));
        Assert.Equal("old", File.ReadAllText(path));
    }

    [Fact]
    public void AFileThatCannotTakeItsPlace_IsNotLeftBeside()
    {
        var path = Path.Combine(_dir, "a folder");
        Directory.CreateDirectory(path);
        Assert.ThrowsAny<Exception>(() => WholeFile.Write(path, "new"));
        Assert.Equal(new[] { path }, Directory.GetFileSystemEntries(_dir));
    }

    // A folder stands in for a file that another program has open: both refuse the rename until they are gone.
    [Fact]
    public void APlaceThatIsTakenForAMoment_IsTriedAgain()
    {
        var path = Path.Combine(_dir, "profile.json");
        Directory.CreateDirectory(path);
        var pauses = 0;
        WholeFile.Write(path, Path.Combine(_dir, "new.tmp"), "new", () => { if (++pauses == 2) Directory.Delete(path); });
        Assert.Equal((2, "new"), (pauses, File.ReadAllText(path)));
        Assert.Equal(new[] { path }, Directory.GetFileSystemEntries(_dir));
    }

    [Fact]
    public void AFileNameAsLongAsWindowsAllows_CanBeWritten()
    {
        var path = Path.Combine(_dir, new string('p', 250) + ".json");
        WholeFile.Write(path, "new");
        Assert.Equal("new", File.ReadAllText(path));
    }

    // The config file of one build and the unpacked resources are the app's own and are made anew each time.
    [Fact]
    public void NoOtherCode_WritesTextStraightIntoAFile()
    {
        var launcher = Path.Combine(Ui.UiBrowser.RepoRoot, "launcher");
        var files = Directory.EnumerateFiles(launcher, "*.cs", SearchOption.AllDirectories)
            .Where(file => Path.GetRelativePath(launcher, file).Split(Path.DirectorySeparatorChar)[0] is not ("Tests" or "obj" or "bin"))
            .Where(file => File.ReadAllText(file).Contains("File.WriteAll"))
            .Select(Path.GetFileName).Order();
        Assert.Equal(new[] { "BuildHandlers.cs", "ResourceFiles.cs" }, files);
    }
}
