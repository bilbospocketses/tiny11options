using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// The commands for a cleanup by hand, as a user gets them: copied off the page and run in Windows PowerShell.
internal static class RecoveryCommands
{
    public static string ProgramData { get; set; } = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);

    /// Lets a system without junctions and Windows permissions put its own links in their place.
    public static Func<string, string> Adapt { get; set; } = commands => commands;

    public static int LinkedMountLength => ProgramData.Length + @"\t11-12345678\l\mount".Length;

    public static async Task<string> FromPageAsync(UiPage ui, string mount, string source)
    {
        await ui.StartBuildAsync();
        await ui.SendAsync("build-progress", new { phase = "mount-state", mountActive = true, mountDir = mount, sourceDir = source });
        await ui.SendAsync("build-error", new { message = "Boom" });
        return await ui.Page.Locator(".cleanup-cmd").InnerTextAsync();
    }

    /// The lock that the commands share with the builds.
    public const string BuildLock = @"Global\tiny11options-build";

    /// Runs with a lock of its own, so that a build another test runs at the same time makes no difference. `goes` are the
    /// folders of LeftLinks that the commands have to remove.
    public static async Task<string> RunAsync(string scriptPath, string script, string? lockName = null, params string[] goes)
    {
        script = script.Replace(BuildLock, lockName ?? NewLockName());
        var before = Links();
        // With a byte order mark: without one, Windows PowerShell reads the file in the ANSI code page.
        await File.WriteAllTextAsync(scriptPath, $"$env:ProgramData = '{ProgramData}'\n" + Adapt(script), new UTF8Encoding(true));
        var result = await GuardedScript.RunAsync(scriptPath);
        Assert.Equal("", result.Stderr.Trim());
        // Whatever happened, no link may stay behind, and none may go but these.
        Assert.Equal(before.Except(goes), Links());
        return result.Stdout;
    }

    public static string NewLockName() => $@"Global\tiny11-test-{Guid.NewGuid():N}";

    private static string[] Links() => Directory.GetDirectories(ProgramData, "t11-*").Order().ToArray();
}
