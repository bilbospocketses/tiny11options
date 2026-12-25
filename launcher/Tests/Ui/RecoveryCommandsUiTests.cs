using System;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// Takes the commands off the page and runs them in PowerShell, on real folders, with stand-ins for the system tools.
public sealed class RecoveryCommandsUiTests : UiTest, IDisposable
{
    // Characters that PowerShell treats specially in one kind of string or path or another.
    private readonly string _root = Path.Combine(Path.GetTempPath(), $"tiny11-recovery-{Guid.NewGuid():N}", "iso[1] $tmp it's\u2019");
    private readonly string _mount;
    private readonly string _source;
    private readonly string _outside;

    public RecoveryCommandsUiTests(UiBrowser browser) : base(browser)
    {
        _mount = Path.Combine(_root, "mount");
        _source = Path.Combine(_root, "source");
        _outside = Path.Combine(_root, "Users");
        foreach (var dir in new[] { Path.Combine(_mount, "Windows"), _source, _outside }) Directory.CreateDirectory(dir);
        File.WriteAllText(Path.Combine(_mount, "Windows", "a.dll"), "");
        File.WriteAllText(Path.Combine(_source, "install.wim"), "");
        File.WriteAllText(Path.Combine(_outside, "mine.txt"), "");
        File.WriteAllText(_mount + ".tiny11", "");
        File.WriteAllText(_source + ".tiny11", "");
        Directory.CreateSymbolicLink(Path.Combine(_mount, "Documents and Settings"), _outside);
    }

    public void Dispose() => Directory.Delete(Path.GetDirectoryName(_root)!, recursive: true);

    // The calls are written in ASCII, because the console's code page cannot carry every character of the path.
    private const string Tools = """
        function Say($name, $rest) { [Console]::WriteLine(("call $name $($rest -join ' ')" -replace [string][char]0x2019, '\u2019')) }
        function reg { Say 'reg' $args }
        function dism { Say 'dism' $args }
        function LinkCheck { if (Test-Path -LiteralPath (Join-Path $mount 'Documents and Settings')) { Say 'saw a link' } }
        function takeown { LinkCheck; Say 'takeown' $args }
        function icacls { LinkCheck; Say 'icacls' $args }
        function cmd { '[J,N]?' }

        """;

    private async Task<string> RunCommandsAsync(string extraTools)
    {
        var commands = "";
        await RunAsync(async ui =>
        {
            await ui.StartBuildAsync();
            await ui.SendAsync("build-progress", new { phase = "mount-state", mountActive = true, mountDir = _mount, sourceDir = _source });
            await ui.SendAsync("build-error", new { message = "Boom" });
            commands = await ui.Page.Locator(".cleanup-cmd").InnerTextAsync();
        });

        var script = Path.Combine(Path.GetDirectoryName(_root)!, "commands.ps1");
        // With a byte order mark: without one, Windows PowerShell reads the file in the ANSI code page.
        await File.WriteAllTextAsync(script, Tools + extraTools + "\n" + commands, new System.Text.UTF8Encoding(true));
        var result = await GuardedScript.RunAsync(script);
        Assert.Equal("", result.Stderr.Trim());
        return result.Stdout;
    }

    [Fact]
    public async Task WithNothingMounted_BothFoldersAndTheirMarkersGo_AndLinksAreNotFollowed()
    {
        var output = await RunCommandsAsync("function Get-WindowsImage { [pscustomobject]@{ Path = 'Z:\\other' } }");

        Assert.Equal(new[] { "Users" }, Directory.GetFileSystemEntries(_root).Select(Path.GetFileName));
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
        Assert.Contains("Cleanup complete.", output);

        var calls = output.Split('\n').Select(l => l.TrimEnd('\r')).Where(l => l.StartsWith("call ")).ToArray();
        Assert.Equal(new[] { "zCOMPONENTS", "zDEFAULT", "zNTUSER", "zSOFTWARE", "zSYSTEM" }.Select(k => $@"call reg unload HKLM\{k}"), calls[..5]);
        Assert.Equal(new[]
        {
            $"call dism /unmount-image /mountdir:{_mount} /discard",
            "call dism /cleanup-mountpoints",
            $"call takeown /F {_mount} /A /R /SKIPSL /D J",
            $"call icacls {_mount} /grant *S-1-5-32-544:F /T /C /L",
        }.Select(call => call.Replace("\u2019", "\\u2019")), calls[5..]);
    }

    [Theory]
    [InlineData("function Get-WindowsImage { [pscustomobject]@{ Path = $mount + '\\' } }", "still lists an image mounted")]
    [InlineData("function Get-WindowsImage { throw 'no DISM' }", "does not say what is mounted")]
    public async Task WhileTheImageMayStillBeMounted_NothingIsTouched(string getWindowsImage, string warning)
    {
        var output = await RunCommandsAsync(getWindowsImage);
        Assert.Contains("STOPPED", output);
        // PowerShell wraps a warning at the width of its window.
        Assert.Contains(string.Concat(warning.Split(' ')), string.Concat(output.Split()));
        Assert.DoesNotContain("call takeown", output);
        Assert.DoesNotContain("call icacls", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.Equal(5, Directory.GetFileSystemEntries(_root).Length);
        Assert.True(File.Exists(Path.Combine(_mount, "Windows", "a.dll")));
    }

    // A folder that Windows does not let us list, with a link inside. `opens` is whether taking it over helps.
    private static string LockedFolder(bool opens) => $$"""
        function Get-WindowsImage { }
        function takeown { LinkCheck; Say 'takeown' $args; if ($args -notcontains '/R') { $global:opened = ${{(opens ? "true" : "false")}} } }
        function Get-ChildItem { param($LiteralPath, [switch]$Directory, [switch]$Force, $ErrorAction)
            if ($LiteralPath.EndsWith('locked') -and -not $global:opened) {
                if ($ErrorAction -eq 'SilentlyContinue') { return }
                throw 'Access is denied'
            }
            Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters }
        function LinkCheck { if (Test-Path -LiteralPath (Join-Path (Join-Path $mount 'locked') 'All Users')) { Say 'link behind the lock' } }
        """;

    private string MakeLockedFolder()
    {
        var locked = Directory.CreateDirectory(Path.Combine(_mount, "locked")).FullName;
        Directory.CreateSymbolicLink(Path.Combine(locked, "All Users"), _outside);
        File.CreateSymbolicLink(Path.Combine(locked, "file link"), Path.Combine(_outside, "mine.txt"));
        return locked;
    }

    [Fact]
    public async Task ALinkInAFolderThatCannotBeListed_GoesBeforeAnythingRecursive()
    {
        var locked = MakeLockedFolder();
        var output = await RunCommandsAsync(LockedFolder(opens: true));
        var tools = output.Split('\n').Select(l => l.TrimEnd('\r')).Where(l => l.StartsWith("call takeown") || l.StartsWith("call icacls") || l.StartsWith("call link")).ToArray();
        Assert.Equal(new[]
        {
            // The one folder, while the link is still there, and only then the whole tree.
            "call link behind the lock ",
            $"call takeown /F {locked} /A",
            "call link behind the lock ",
            $"call icacls {locked} /grant *S-1-5-32-544:F",
            $"call takeown /F {_mount} /A /R /SKIPSL /D J",
            $"call icacls {_mount} /grant *S-1-5-32-544:F /T /C /L",
        }.Select(call => call.Replace("\u2019", "\\u2019")), tools);
        Assert.False(Directory.Exists(_mount));
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
        Assert.Contains("Cleanup complete.", output);
    }

    [Fact]
    public async Task AFolderThatStaysUnlistable_StopsEverything()
    {
        MakeLockedFolder();
        var output = await RunCommandsAsync(LockedFolder(opens: false));
        Assert.Contains("STOPPED", output);
        Assert.DoesNotContain("/SKIPSL", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.True(File.Exists(Path.Combine(_mount, "Windows", "a.dll")));
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
    }

    [Fact]
    public async Task AMountFolderThatStays_KeepsTheSourceFolderAndBothMarkers()
    {
        var output = await RunCommandsAsync("""
            function Get-WindowsImage { }
            function Remove-Item { param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction)
                if ($LiteralPath -ne $mount) { Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters } }
            """);
        Assert.Contains("STOPPED", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
        Assert.True(File.Exists(_mount + ".tiny11"));
        Assert.True(File.Exists(_source + ".tiny11"));
    }
}
