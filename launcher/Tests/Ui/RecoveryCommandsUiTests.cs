using System;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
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

    // Another thread of the same PowerShell, which is still there, asks for the lock after the commands.
    private const string AskForLock = "\n$other = [powershell]::Create(); $null = $other.AddScript('(New-Object Threading.Mutex($false, \"" + RecoveryCommands.BuildLock
        + "\")).WaitOne(0)'); $asked = $other.BeginInvoke(); \"lock free: $($other.EndInvoke($asked))\"";

    private async Task<string> RunCommandsAsync(string extraTools, string? lockName = null, params string[] goes)
    {
        var commands = "";
        await RunAsync(async ui => commands = await RecoveryCommands.FromPageAsync(ui, _mount, _source));
        return await RecoveryCommands.RunAsync(Path.Combine(Path.GetDirectoryName(_root)!, "commands.ps1"), Tools + extraTools + "\n" + commands + AskForLock, lockName, goes);
    }

    private void AssertNothingWasChanged(string output)
    {
        Assert.Contains("STOPPED", output);
        Assert.Contains("Nothingwaschanged", string.Concat(output.Split()));
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.Empty(Calls(output));
        Assert.True(File.Exists(Path.Combine(_mount, "Windows", "a.dll")));
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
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
        Assert.Contains("lock free: True", output);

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
    [InlineData("mount")]
    [InlineData("source")]
    public async Task AFolderWithoutAMarker_IsLeftAlone(string folder)
    {
        File.Delete(Path.Combine(_root, folder + ".tiny11"));
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        AssertNothingWasChanged(output);
        Assert.Contains("wasnotcreatedbythisversion", string.Concat(output.Split()));
        Assert.Contains("lock free: True", output);
    }

    [Fact]
    public async Task ASecondTry_WhenTheMountFolderIsGone_FinishesTheRest()
    {
        Directory.Delete(_mount, recursive: true);
        File.Delete(_mount + ".tiny11");
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(new[] { "Users" }, Directory.GetFileSystemEntries(_root).Select(Path.GetFileName));
    }

    // A mutex belongs to a thread, so one thread has to take it and give it back, or end without doing so.
    private static Thread TakeLock(Mutex mutex, ManualResetEventSlim? giveBack)
    {
        using var taken = new ManualResetEventSlim();
        var thread = new Thread(() =>
        {
            mutex.WaitOne();
            taken.Set();
            if (giveBack is null) return;
            giveBack.Wait();
            mutex.ReleaseMutex();
        });
        thread.Start();
        taken.Wait();
        return thread;
    }

    [Fact]
    public async Task WhileABuildRuns_NothingIsTouched()
    {
        var name = RecoveryCommands.NewLockName();
        using var mutex = new Mutex(false, name);
        using var buildEnds = new ManualResetEventSlim();
        var build = TakeLock(mutex, buildEnds);
        try
        {
            var output = await RunCommandsAsync("function Get-WindowsImage { }", name);
            AssertNothingWasChanged(output);
            Assert.Contains("abuildoracleanupoftiny11optionsisrunning", string.Concat(output.Split()));
        }
        finally
        {
            buildEnds.Set();
            build.Join();
        }
    }

    [Fact]
    public async Task AfterABuildThatWasKilled_TheCommandsRun()
    {
        var name = RecoveryCommands.NewLockName();
        using var mutex = new Mutex(false, name);
        TakeLock(mutex, giveBack: null).Join();
        var output = await RunCommandsAsync("function Get-WindowsImage { }", name);
        Assert.Contains("Cleanup complete.", output);
        Assert.Contains("lock free: True", output);
    }

    [Fact]
    public async Task ALinkThatLeadsToAnotherFolder_IsNotUsed()
    {
        // New-Item in Windows PowerShell can take "iso[1]" for a wildcard and find "iso1", with a folder "mount" of the user's.
        var other = Path.Combine(Path.GetDirectoryName(_root)!, "other");
        Directory.CreateDirectory(Path.Combine(other, "mount"));
        var keep = Path.Combine(other, "mount", "keep.txt");
        File.WriteAllText(keep, "data of the user");
        var output = await RunCommandsAsync($$"""
            function Get-WindowsImage { }
            function New-Item { param($ItemType, $Path, $Target, $ErrorAction) Microsoft.PowerShell.Management\New-Item -ItemType $ItemType -Path $Path -Target '{{other}}' }
            """);
        Assert.True(File.Exists(keep));
        Assert.Contains(Ascii($"call takeown /F {_mount} /A /R /SKIPSL /D J"), output);
        Assert.False(Directory.Exists(_mount));
        Assert.Contains("Cleanup complete.", output);
    }

    [Fact]
    public async Task AMountFolderThatIsALinkAndStays_StopsEverything()
    {
        Directory.Delete(_mount, recursive: true);
        Directory.CreateSymbolicLink(_mount, _outside);
        var output = await RunCommandsAsync("""
            function Get-WindowsImage { }
            function Get-Item { param($LiteralPath, [switch]$Force, $ErrorAction)
                $item = Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
                if ($LiteralPath -eq $mount) { $item | Add-Member -Force -MemberType ScriptMethod -Name Delete -Value { throw 'Access is denied.' } }
                $item }
            """);
        Assert.Contains("STOPPED", output);
        Assert.Contains("isalinktoanotherfolder", string.Concat(output.Split()));
        Assert.DoesNotContain("call takeown", output);
        Assert.DoesNotContain("Cleanup complete.", output);
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
        Assert.True(File.Exists(Path.Combine(_source, "install.wim")));
    }

    [Fact]
    public async Task AMountInAFolderWhoseNameOnlyBeginsTheSame_DoesNotStopTheCleanup()
    {
        var output = await RunCommandsAsync("function Get-WindowsImage { [pscustomobject]@{ Path = $mount + '2' }; [pscustomobject]@{ Path = $source + '2\\mount' } }");
        Assert.Contains("Cleanup complete.", output);
    }

    [Theory]
    [InlineData("function Get-WindowsImage { [pscustomobject]@{ Path = $mount + '\\' } }", "still lists an image mounted")]
    [InlineData("function Get-WindowsImage { [pscustomobject]@{ Path = $mount.Replace('\\', '/') + '/' } }", "still lists an image mounted")]
    [InlineData("function Get-WindowsImage { [pscustomobject]@{ Path = $mount + '\\nested\\mount' } }", "belongs to another build")]
    [InlineData("function Get-WindowsImage { [pscustomobject]@{ Path = $source + '\\nested\\scratchdir' } }", "belongs to another build")]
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

    // A place in or around the scratch folder, with the separators of this system.
    private string At(string below) => Path.GetFullPath(Path.Combine(_root, below));

    [Theory]
    [InlineData("mount")]
    [InlineData("mount/Program Files (x86)/Microsoft")]
    [InlineData("MOUNT/Windows")]
    [InlineData("source")]
    [InlineData("source/sources")]
    [InlineData("")]  // the scratch folder itself
    public async Task TheShortLinkOfAKilledBuild_IsRemoved_WhenItLeadsToAWorkFolder_IntoOne_OrToTheFolderAroundThem(string leadsTo)
    {
        using var left = new LeftLinks();
        var folder = left.Add(At(leadsTo));
        var output = await RunCommandsAsync("function Get-WindowsImage { }", goes: folder);
        Assert.Contains("Cleanup complete.", output);
        Assert.DoesNotContain("whichabuildleft", string.Concat(output.Split()));
        Assert.True(File.Exists(Path.Combine(_outside, "mine.txt")));
    }

    [Theory]
    [InlineData("mount2")]
    [InlineData("mount2/Windows")]
    [InlineData("source.old/sources")]
    [InlineData("Users")]
    [InlineData("..")]
    public async Task AShortLinkToAnotherFolder_BelongsToAnotherBuild_AndStays(string leadsTo)
    {
        using var left = new LeftLinks();
        var folder = left.Add(At(leadsTo));
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(At(leadsTo), new DirectoryInfo(Path.Combine(folder, "l")).LinkTarget);
    }

    [Theory]
    [InlineData("O:MED:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)")]                         // another owner
    [InlineData("O:BAD:(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)")]                          // takes the rights of ProgramData too
    [InlineData("O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;BU)")]  // one more group
    public async Task AFolderWithAnotherOwnerOrOtherRights_IsNotOfABuild_AndStays(string sddl)
    {
        using var left = new LeftLinks();
        var folder = left.Add(_mount, sddl);
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(_mount, new DirectoryInfo(Path.Combine(folder, "l")).LinkTarget);
    }

    [Fact]
    public async Task AFolderWhoseRightsCannotBeRead_Stays()
    {
        using var left = new LeftLinks();
        var folder = left.Add(_mount);
        var output = await RunCommandsAsync($$"""
            function Get-WindowsImage { }
            function Get-ChildItem { param($LiteralPath, [switch]$Directory, [switch]$Force, $ErrorAction)
                foreach ($item in Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters) {
                    if ($item.Name -eq '{{Path.GetFileName(folder)}}') { Say 'found'; $item | Add-Member -Force -MemberType ScriptMethod -Name GetAccessControl -Value { throw 'Access is denied.' } }
                    $item } }
            """);
        Assert.Contains("call found", output);
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(_mount, new DirectoryInfo(Path.Combine(folder, "l")).LinkTarget);
    }

    [Fact]
    public async Task AFolderWithAnotherKindOfName_Stays()
    {
        using var left = new LeftLinks();
        var folders = new[] { LeftLinks.NewName() + "0", LeftLinks.NewName()[..^1], LeftLinks.NewName()[..^1] + "g" }.Select(name => left.Add(_mount, name: name)).ToArray();
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Contains("Cleanup complete.", output);
        Assert.All(folders, folder => Assert.Equal(_mount, new DirectoryInfo(Path.Combine(folder, "l")).LinkTarget));
    }

    [Fact]
    public async Task ALinkInThePlaceOfTheFolder_Stays_AndSoDoesWhatItLeadsTo()
    {
        using var left = new LeftLinks();
        var real = Path.Combine(_outside, "real");
        left.AddLinkTo(real, _mount);
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(_mount, new DirectoryInfo(Path.Combine(real, "l")).LinkTarget);
    }

    [Fact]
    public async Task AFolderWithSomethingElseInIt_Stays_WithAWarning_AndTheRestIsCleanedUp()
    {
        using var left = new LeftLinks();
        var folder = left.Add(_mount);
        File.WriteAllText(Path.Combine(folder, "keep.txt"), "data of the user");
        var output = await RunCommandsAsync("function Get-WindowsImage { }");
        Assert.Equal("data of the user", File.ReadAllText(Path.Combine(folder, "keep.txt")));
        Assert.Contains($"{folder},whichabuildleft,couldnotberemoved.", string.Concat(output.Split()));
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(new[] { "Users" }, Directory.GetFileSystemEntries(_root).Select(Path.GetFileName));
    }

    [Fact]
    public async Task AShortLinkThatCannotBeRemoved_GivesAWarning_AndTheRestIsCleanedUp()
    {
        using var left = new LeftLinks();
        var folders = new[] { left.Add(_mount), left.Add(_mount) }.Order().ToArray();
        // The first one refuses. It also says whether the marker files are still there at that time.
        var output = await RunCommandsAsync($$"""
            function Get-WindowsImage { }
            function Get-Item { param($LiteralPath, [switch]$Force, $ErrorAction)
                $item = Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
                if ($LiteralPath -like '*{{Path.GetFileName(folders[0])}}?l') { $item | Add-Member -Force -MemberType ScriptMethod -Name Delete -Value { Say "markers $(Test-Path -LiteralPath "$mount.tiny11") $(Test-Path -LiteralPath "$source.tiny11")"; throw 'Access is denied.' } }
                $item }
            """, goes: folders[1]);
        Assert.Contains("call markers True True", output);
        Assert.Contains($"{folders[0]},whichabuildleft,couldnotberemoved.", string.Concat(output.Split()));
        Assert.Contains("Accessisdenied.", string.Concat(output.Split()));
        Assert.Contains("Cleanup complete.", output);
        Assert.Equal(new[] { "Users" }, Directory.GetFileSystemEntries(_root).Select(Path.GetFileName));
    }

    [Fact]
    public async Task WhileTheImageMayStillBeMounted_TheShortLinkOfAKilledBuildStaysToo()
    {
        using var left = new LeftLinks();
        left.Add(_mount);
        var output = await RunCommandsAsync("function Get-WindowsImage { [pscustomobject]@{ Path = $mount } }");
        Assert.Contains("Nothingwasdeleted", string.Concat(output.Split()));
        Assert.DoesNotContain("Cleanup complete.", output);
    }
}
