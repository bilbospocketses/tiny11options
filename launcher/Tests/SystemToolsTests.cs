using System.IO;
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
        foreach (var file in Directory.EnumerateFiles(Path.Combine(launcher, "Gui"), "*.cs", SearchOption.AllDirectories))
            Assert.DoesNotMatch("FileName\\s*=\\s*\"", File.ReadAllText(file));
    }
}
