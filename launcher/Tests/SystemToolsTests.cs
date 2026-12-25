using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class SystemToolsTests
{
    [Fact]
    public void TheTools_AreNamedByFullPath_AndExist()
    {
        foreach (var tool in new[] { SystemTools.PowerShell, SystemTools.Explorer })
        {
            Assert.True(Path.IsPathFullyQualified(tool), tool);
            Assert.True(File.Exists(tool), tool);
        }
    }

    [Fact]
    public void NoLauncherCode_StartsAWindowsToolByItsBareName()
    {
        var launcher = Path.Combine(Ui.UiBrowser.RepoRoot, "launcher");
        var files = Directory.EnumerateFiles(launcher, "*.cs", SearchOption.AllDirectories)
            .Select(file => Path.GetRelativePath(launcher, file))
            .Where(file => file.Split(Path.DirectorySeparatorChar)[0] is not ("Tests" or "obj" or "bin"))
            .ToList();
        Assert.Contains(Path.Combine("Headless", "HeadlessBuild.cs"), files);
        Assert.Contains("Program.cs", files);

        // A literal in any of the places that name the program to start.
        var bareName = new Regex(@"(\bFileName\s*=|\bnew\s+ProcessStartInfo\s*\(|\bProcessStartInfo\s+\w+\s*=\s*new\s*\(|\bProcess\.Start\s*\()\s*[$@]*""");
        Assert.DoesNotContain(files, file => bareName.IsMatch(File.ReadAllText(Path.Combine(launcher, file))));
    }
}
