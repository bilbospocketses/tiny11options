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
        # The real one where there is one. Elsewhere a PowerShell drive does the same for PowerShell's own commands.
        function subst {
            Say 'subst' $args
            if (Get-Command subst.exe -ErrorAction SilentlyContinue) { subst.exe @args; return }
            $name = $args[0].TrimEnd(':')
            if ($args[1] -eq '/D') { Remove-PSDrive -Name $name -Scope Global }
            else { New-PSDrive -Name $name -PSProvider FileSystem -Root $args[1] -Scope Global | Out-Null }
            $global:LASTEXITCODE = 0
        }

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

        // Whatever happened, no drive letter may stay behind.
        var letters = Calls(result.Stdout).Where(call => call.StartsWith("call subst ")).ToArray();
        Assert.Equal(letters.Count(call => !call.EndsWith(" /D")), letters.Count(call => call.EndsWith(" /D")));
        return result.Stdout;
    }

    // The calls of the system tools, with Z: for whichever letter was free. The stand-in drive keeps the real paths.
    private string[] Calls(string output) => output.Split('\n').Select(line => line.TrimEnd('\r')).Where(line => line.StartsWith("call "))
        .Select(call => Regex.Replace(call.Replace(Ascii(_mount) + Path.DirectorySeparatorChar, @"Z:\"), @"\b[G-Z]:(?=[\\ ])", "Z:"))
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
            $"call subst Z: {_mount}",
            @"call takeown /F Z:\ /A /R /SKIPSL /D J",
            @"call icacls Z:\ /grant *S-1-5-32-544:F /T /C /L",
            "call subst Z: /D",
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
            @"call takeown /F Z:\locked /A",
            "call link behind the lock ",
            @"call icacls Z:\locked /grant *S-1-5-32-544:F",
            @"call takeown /F Z:\ /A /R /SKIPSL /D J",
            @"call icacls Z:\ /grant *S-1-5-32-544:F /T /C /L",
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
    public async Task WithoutADriveLetter_TheRealPathIsUsed()
    {
        var output = await RunCommandsAsync("function Get-WindowsImage { }\nfunction subst { $global:LASTEXITCODE = 1 }");
        Assert.Contains(Ascii($"call takeown /F {_mount} /A /R /SKIPSL /D J"), output);
        Assert.False(Directory.Exists(_mount));
        Assert.Contains("Cleanup complete.", output);
    }

    [Fact]
    public async Task AFolderTooDeepForWindowsPowerShell_IsDeletedToo()
    {
        // As WinSxS below the default scratch folder. The part inside the mount folder alone stays under 260 characters.
        var deep = Path.Combine(_mount, "Windows", "WinSxS", new string('a', 100), new string('b', 100));
        Directory.CreateDirectory(deep);
        File.WriteAllText(Path.Combine(deep, "c.dll"), "");
        Assert.True(deep.Length > 260, $"Only {deep.Length} characters");
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.False(Directory.Exists(_mount));
        Assert.Contains("Cleanup complete.", output);
    }

    [Fact]
    public async Task AMountFolderThatStays_KeepsTheSourceFolderAndBothMarkers()
    {
        var output = await RunCommandsAsync("""
            function Get-WindowsImage { }
            function Remove-Item { param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction)
                if (-not $LiteralPath.EndsWith('Windows') -and $LiteralPath -ne $mount) { Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters } }
            """);
        Assert.Contains("STOPPED", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
        Assert.True(File.Exists(_mount + ".tiny11"));
        Assert.True(File.Exists(_source + ".tiny11"));
    }
}
