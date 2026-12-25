using System;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Handlers;
using Tiny11Options.Launcher.Gui.Subprocess;
using Tiny11Options.Launcher.Headless;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// Nobody can answer a question of a PowerShell without a window, for example whether to delete a folder that is not empty:
/// it would wait for ever. With -NonInteractive the question is an error.
public sealed class HiddenPowerShellTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-hidden-").FullName;

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    // The switch of powershell.exe. What comes after -File belongs to the script, which can have one of that name.
    private static void AssertAsksNothing(string commandLine)
        => Assert.Contains("-NonInteractive", commandLine[..commandLine.IndexOf(" -File ", StringComparison.Ordinal)].Split(' '));

    [Fact]
    public void ABuild_AsksNothing()
    {
        AssertAsksNothing(BuildHandlers.BuildStandardArgs(_dir, "c.json", "E:", "out.iso", _dir, 1, "", false, false));
        AssertAsksNothing(BuildHandlers.BuildCoreArgs(_dir, "E:", "out.iso", _dir, 1, "", false, false, false));
        AssertAsksNothing(HeadlessRunner.BuildPwshArgLine("tiny11maker.ps1", ["-NonInteractive"]));
    }

    [Fact]
    public void ACleanup_AsksNothing()
    {
        Directory.CreateDirectory(Path.Combine(_dir, "tiny11"));
        AssertAsksNothing(CleanupHandlers.BuildCleanupArgs(_dir, "m", "s"));
        AssertAsksNothing(HeadlessBuild.CleanupArguments(_dir, _dir)!);
    }

    [Fact]
    public async Task ACheck_AsksNothing()
    {
        var script = Path.Combine(_dir, "check.ps1");
        File.WriteAllText(script, "[Environment]::GetCommandLineArgs() -join ' '");
        AssertAsksNothing((await new PwshRunner().RunAsync(script, [], _dir)).Stdout);
    }

    [Fact]
    public void NoOtherCode_StartsAPowerShellThatCouldAsk()
    {
        var launcher = Path.Combine(Ui.UiBrowser.RepoRoot, "launcher");
        var starts = Directory.EnumerateFiles(launcher, "*.cs", SearchOption.AllDirectories)
            .Where(file => Path.GetRelativePath(launcher, file).Split(Path.DirectorySeparatorChar)[0] is not ("Tests" or "obj" or "bin"))
            .SelectMany(file => Regex.Matches(File.ReadAllText(file), "\"(-(NoProfile|ExecutionPolicy)\\b[^\"]*)").Select(m => m.Groups[1].Value))
            .ToList();
        Assert.Contains(starts, start => start.Contains(" -Command "));
        Assert.Contains(starts, start => start.EndsWith("-File "));
        Assert.All(starts, start => Assert.Contains(" -NonInteractive ", start));
    }
}
