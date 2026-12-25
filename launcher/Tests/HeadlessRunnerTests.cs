using System;
using System.IO;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Headless;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class HeadlessRunnerTests
{
    [Fact]
    public void BuildPwshArgLine_QuotesPathWithSpaces()
    {
        var ps1 = @"C:\Temp\dir with spaces\tiny11maker.ps1";
        var userArgs = new[] { "-Source", @"C:\my iso\win11.iso", "-Edition", "Windows 11 Pro" };

        var argLine = HeadlessRunner.BuildPwshArgLine(ps1, userArgs);

        Assert.Contains(@"""C:\Temp\dir with spaces\tiny11maker.ps1""", argLine);
        Assert.Contains(@"""C:\my iso\win11.iso""", argLine);
        Assert.Contains(@"""Windows 11 Pro""", argLine);
    }

    [Fact]
    public void BuildPwshArgLine_PrependsBypassAndNoProfile()
    {
        var argLine = HeadlessRunner.BuildPwshArgLine(@"C:\foo.ps1", Array.Empty<string>());

        Assert.StartsWith("-ExecutionPolicy Bypass -NoProfile -NonInteractive -WindowStyle Hidden", argLine);
        Assert.Contains("-File", argLine);
    }

    [Fact]
    public void WithoutPaths_TheIsoGoesWhereTheWizardPutsIt_AndNotIntoTheScratchFolder()
    {
        var build = HeadlessRunner.ResolveArguments(new[] { "-Source", "E" }, Path.GetTempPath());
        var output = build.Args[Array.IndexOf(build.Args, "-OutputPath") + 1];

        Assert.Equal(AutoScratchPath.DefaultOutputIso(), output);
        Assert.Equal(AutoScratchPath.DefaultScratchParent(), Path.GetDirectoryName(build.ScratchDir));
        Assert.False(output.StartsWith(AutoScratchPath.DefaultScratchParent(), StringComparison.OrdinalIgnoreCase), output);
    }
}
