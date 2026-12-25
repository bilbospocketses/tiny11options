using System;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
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
        await RunAsync(async ui => commands = await RecoveryCommands.FromPageAsync(ui, _mount, _source));
        return await RecoveryCommands.RunAsync(Path.Combine(Path.GetDirectoryName(_root)!, "commands.ps1"), Tools + extraTools + "\n" + commands);
    }

    // The calls of the system tools, with M for the mount folder when they reach it through the link.
    private static string[] Calls(string output) => output.Split('\n').Select(line => line.TrimEnd('\r')).Where(line => line.StartsWith("call "))
        .Select(call => Regex.Replace(call, @"\S*t11-[0-9a-f]{8}[\\/]l[\\/]mount([\\/])?", match => match.Groups[1].Success ? "M/" : "M"))
        .ToArray();

    private static string Ascii(string path) => path.Replace("\u2019", "\\u2019");

    [Fact]
    public async Task WithNothingMounted_BothFoldersAndTheirMarkersGo_AndLinksAreNotFollowed()
    {
        var output = await RunCommandsAsync("function Get-WindowsImage { [pscustomobject]@{ Path = 'Z:\\other' } }");

        Assert.Equal(new[] { "Users" }, Directory.GetFileSystemEntries(_root).Select(Path.GetFileName));
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
        Assert.Contains("Cleanup complete.", output);

        var calls = Calls(output);
        Assert.Equal(new[] { "zCOMPONENTS", "zDEFAULT", "zNTUSER", "zSOFTWARE", "zSYSTEM" }.Select(k => $@"call reg unload HKLM\{k}"), calls[..5]);
        Assert.Equal(new[]
        {
            $"call dism /unmount-image /mountdir:{_mount} /discard",
            "call dism /cleanup-mountpoints",
            "call takeown /F M /A /R /SKIPSL /D J",
            "call icacls M /grant *S-1-5-32-544:F /T /C /L",
        }.Select(Ascii), calls[5..]);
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

    private void MakeLockedFolder()
    {
        var locked = Directory.CreateDirectory(Path.Combine(_mount, "locked")).FullName;
        Directory.CreateSymbolicLink(Path.Combine(locked, "All Users"), _outside);
        File.CreateSymbolicLink(Path.Combine(locked, "file link"), Path.Combine(_outside, "mine.txt"));
    }

    [Fact]
    public async Task ALinkInAFolderThatCannotBeListed_GoesBeforeAnythingRecursive()
    {
        MakeLockedFolder();
        var output = await RunCommandsAsync(LockedFolder(opens: true));
        var tools = Calls(output).Where(l => l.StartsWith("call takeown") || l.StartsWith("call icacls") || l.StartsWith("call link")).ToArray();
        Assert.Equal(new[]
        {
            // The one folder, while the link is still there, and only then the whole tree.
            "call link behind the lock ",
            "call takeown /F M/locked /A",
            "call link behind the lock ",
            "call icacls M/locked /grant *S-1-5-32-544:F",
            "call takeown /F M /A /R /SKIPSL /D J",
            "call icacls M /grant *S-1-5-32-544:F /T /C /L",
        }, tools);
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
    public async Task WithoutALink_TheRealPathIsUsed()
    {
        var output = await RunCommandsAsync("function Get-WindowsImage { }\nfunction New-Item { throw 'refused' }");
        Assert.Contains(Ascii($"call takeown /F {_mount} /A /R /SKIPSL /D J"), output);
        Assert.False(Directory.Exists(_mount));
        Assert.Contains("Cleanup complete.", output);
    }

    // A folder in the mount folder whose path through the link has this many characters.
    private string MakeDeepFolder(int length)
    {
        var below = length - RecoveryCommands.LinkedMountLength - 1;
        var deep = _mount;
        while (below > 0)
        {
            var name = new string('d', below is > 100 and < 200 ? below / 2 : Math.Min(below, 100));
            deep = Path.Combine(deep, name);
            below -= name.Length + 1;
        }
        Directory.CreateDirectory(deep);
        File.WriteAllText(Path.Combine(deep, "c.dll"), "");
        Assert.True(deep.Length > 260, $"The real path has only {deep.Length} characters");
        return deep;
    }

    // Windows allows a folder 247 characters: 260 less room for a short file name in it.
    [Fact]
    public async Task AFolderThatIsShortEnoughThroughTheLink_IsDeleted()
    {
        MakeDeepFolder(247);
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.False(Directory.Exists(_mount));
        Assert.Contains("Cleanup complete.", output);
    }

    [Fact]
    public async Task AFolderThatIsStillTooLong_StopsEverything_AndSaysWhatCanDeleteIt()
    {
        var deep = MakeDeepFolder(248);
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Contains("STOPPED", output);
        Assert.Contains("istoolongforthesecommands", string.Concat(output.Split()));
        Assert.Contains("Thecleanupbuttonintiny11options", string.Concat(output.Split()));
        Assert.DoesNotContain("/SKIPSL", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.True(File.Exists(Path.Combine(deep, "c.dll")));
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
        Assert.True(File.Exists(_mount + ".tiny11"));
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
    }

    [Fact]
    public async Task AMountFolderThatStays_KeepsTheSourceFolderAndBothMarkers()
    {
        var output = await RunCommandsAsync("""
            function Get-WindowsImage { }
            function Remove-Item { param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction)
                if (-not $LiteralPath.EndsWith('mount')) { Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters } }
            """);
        Assert.Contains("STOPPED", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
        Assert.True(File.Exists(_mount + ".tiny11"));
        Assert.True(File.Exists(_source + ".tiny11"));
    }
}
