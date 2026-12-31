using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading.Tasks;
using Microsoft.Win32;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// The commands for a cleanup by hand with the real takeown, icacls and folder links, on folders that administrators may
/// only read, as in a Windows image. Only the registry and DISM have stand-ins. Needs administrator rights.
public sealed class RecoveryCommandsRealToolsTests : UiTest, IDisposable
{
    private const string Tools = "function reg { }\nfunction dism { }\nfunction Get-WindowsImage { }\n";

    private readonly string _root;
    private readonly string _scratch;
    private readonly string _mount;
    private readonly string _source;
    private readonly string _outside;

    public RecoveryCommandsRealToolsTests(UiBrowser browser) : base(browser)
    {
        _root = Directory.CreateTempSubdirectory("t11 [1] ").FullName;
        // As long as the default scratch folder of a user name of 20 characters: the mount folder has 87.
        _scratch = Path.Combine(_root, "s").PadRight(81, 's');
        _mount = Path.Combine(_scratch, "mount");
        _source = Path.Combine(_scratch, "source");
        _outside = Path.Combine(_root, "Users");
        foreach (var dir in new[] { _mount, _source, _outside }) Directory.CreateDirectory(dir);
        foreach (var dir in new[] { _mount, _source }) File.WriteAllText(dir + ".tiny11", "ours");
        File.WriteAllText(Path.Combine(_source, "install.wim"), "");
        File.WriteAllText(Path.Combine(_outside, "mine.txt"), "host data");
    }

    public void Dispose()
    {
        try { Directory.Delete(_root, recursive: true); }
        // What a failed test has left locked. An error here would cover up the one that matters.
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException) { }
    }

    private static void Icacls(params string[] args)
    {
        var psi = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "icacls.exe"), args)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true,
        };
        using var icacls = Process.Start(psi)!;
        var said = icacls.StandardOutput.ReadToEnd();
        icacls.WaitForExit();
        Assert.True(icacls.ExitCode == 0, said);
    }

    /// Puts a folder "Windows" into the mount folder, with a file whose path has this many characters below the mount
    /// folder, and a link out of it. Everything belongs to SYSTEM, and administrators may only read. icacls cannot work at
    /// the real place, so it is made and locked at a short one and then moved as a whole.
    private string MakeLockedTree(int below)
    {
        var target = Path.Combine(_mount, "Windows");
        var stage = Path.Combine(Path.GetPathRoot(_mount)!, "u");
        Assert.False(Path.Exists(stage), stage + " is in the way");
        var folder = stage;
        var left = below - "\\Windows".Length - 21;  // 21 for the file: a separator and its name
        while (left > 0)
        {
            var name = new string('d', left is > 60 and < 120 ? left / 2 : Math.Min(left - 1, 60));
            folder = Path.Combine(folder, name);
            left -= name.Length + 1;
        }
        Directory.CreateDirectory(folder);
        var file = Path.Combine(folder, new string('g', 20));
        File.WriteAllText(file, "x");
        // On some drives, what a new item gets from its folder is not marked as inherited (actions/runner-images#15256).
        // /inheritance:r leaves such an entry, and /grant:r replaces only those of the accounts it names, so "Authenticated
        // Users: modify" would let the control below delete the file. Here it is so on every drive, and /reset has to take
        // it away, from the top down.
        Icacls(stage, "/grant", "*S-1-5-11:(OI)(CI)M");
        Icacls(file, "/grant", "*S-1-5-11:M");
        // What to lock is listed before there is a link, because .NET would go through it.
        var items = Directory.GetFileSystemEntries(stage, "*", SearchOption.AllDirectories).ToList();
        foreach (var item in items.OrderBy(i => i.Length).Prepend(stage)) Icacls(item, "/reset", "/L");
        Icacls(stage, "/setowner", "*S-1-5-18", "/T", "/L", "/C");
        var link = Path.Combine(stage, "Documents and Settings");
        Directory.CreateSymbolicLink(link, _outside);
        Icacls(link, "/reset", "/L");
        Icacls(link, "/setowner", "*S-1-5-18", "/L");

        // Each item by itself, the deepest first: icacls does not pass the rights of a folder on to what is in it.
        foreach (var item in items.Append(link).OrderByDescending(i => i.Length).Append(stage))
            Icacls(item, "/inheritance:r", "/grant:r", "*S-1-5-18:F", "*S-1-5-32-544:RX", "/L");

        // The control: without taking it over, it does not go.
        Assert.Throws<UnauthorizedAccessException>(() => File.Delete(file));
        Directory.Move(stage, target);
        var moved = target + file[stage.Length..];
        Assert.Equal(_mount.Length + below, moved.Length);
        Assert.True(File.Exists(moved));
        return moved;
    }

    private async Task<string> RunCommandsAsync(params string[] goes)
    {
        // With long paths on, a pass would prove nothing. CI switches them off, as on a user's PC.
        Assert.Equal(0, Registry.GetValue(@"HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\FileSystem", "LongPathsEnabled", 0));
        var commands = "";
        await RunAsync(async ui => commands = await RecoveryCommands.FromPageAsync(ui, _mount, _source));
        return await RecoveryCommands.RunAsync(Path.Combine(_root, "commands.ps1"), Tools + commands, goes: goes);
    }

    private static IdentityReference? Owner(string folder) => new DirectoryInfo(folder).GetAccessControl().GetOwner(typeof(SecurityIdentifier));

    [Fact]
    public async Task ALockedFolderBeyond260Characters_IsDeleted_AndWhatALinkInItLeadsToIsNot()
    {
        var owner = Owner(_outside);
        var file = MakeLockedTree(below: 215);
        Assert.True(file.Length > 300, $"Only {file.Length} characters");

        var output = await RunCommandsAsync();
        Assert.Contains("Cleanup complete.", output);
        Assert.Empty(Directory.GetFileSystemEntries(_scratch));
        Assert.Equal("host data", File.ReadAllText(Path.Combine(_outside, "mine.txt")));
        Assert.Equal(owner, Owner(_outside));
    }

    [Theory]
    [InlineData(@"mount\Program Files (x86)\Microsoft")]
    [InlineData("")]  // the scratch folder itself
    public async Task TheShortLinkOfAKilledBuild_IsRemoved_WhenItLeadsIntoTheMountFolder_OrToTheScratchFolder(string leadsTo)
    {
        using var left = new LeftLinks();
        var folder = left.Add(Path.GetFullPath(Path.Combine(_scratch, leadsTo)));
        MakeLockedTree(below: 100);

        var output = await RunCommandsAsync(goes: folder);
        Assert.Contains("Cleanup complete.", output);
        Assert.DoesNotContain("whichabuildleft", string.Concat(output.Split()));
        Assert.Empty(Directory.GetFileSystemEntries(_scratch));
        Assert.Equal("host data", File.ReadAllText(Path.Combine(_outside, "mine.txt")));
    }

    [Fact]
    public async Task AWholeImage_IsTooDeep_AndTheScriptsCanDeleteItAsTheCommandsSay()
    {
        var file = MakeLockedTree(below: 254);
        var output = await RunCommandsAsync();
        Assert.Contains("istoolongforthesecommands", string.Concat(output.Split()));
        Assert.True(File.Exists(file));
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));

        // What the cleanup button and the next build call for each work folder.
        var script = Path.Combine(_root, "scripts.ps1");
        var module = Path.Combine(UiBrowser.RepoRoot, "src", "Tiny11.Wim.psm1");
        File.WriteAllText(script, $"$ErrorActionPreference = 'Stop'\nImport-Module '{module}' -DisableNameChecking\nRemove-Tiny11WorkDir -Path '{_mount}'\nRemove-Tiny11WorkDir -Path '{_source}'\n'end'");
        var result = await GuardedScript.RunAsync(script);
        Assert.True(result.Stdout.Trim() == "end", $"The scripts said:\n{result.Stdout}\n{result.Stderr}");
        Assert.Empty(Directory.GetFileSystemEntries(_scratch));
        Assert.Equal("host data", File.ReadAllText(Path.Combine(_outside, "mine.txt")));
    }
}
