using System;
using System.IO;
using System.Text.RegularExpressions;
using System.Threading;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class BuildLockTests
{
    [Fact]
    public void TheLauncherLooksAtTheLockThatTheScriptsTake()
    {
        var hives = File.ReadAllText(Path.Combine(Ui.UiBrowser.RepoRoot, "src", "Tiny11.Hives.psm1"));
        var ofTheScripts = Regex.Match(hives, @"function Enter-Tiny11BuildLock \{.*?\[string\]\$Name = '([^']+)'", RegexOptions.Singleline).Groups[1].Value;
        Assert.Equal(BuildLock.Name, ofTheScripts);
    }

    [Fact]
    public void ItIsThere_AsLongAsSomebodyHasItOpen()
    {
        var name = $@"Global\tiny11options-test-{Guid.NewGuid():N}";
        Assert.False(BuildLock.Exists(name));
        using (new Mutex(false, name)) Assert.True(BuildLock.Exists(name));
        Assert.False(BuildLock.Exists(name));
    }
}
