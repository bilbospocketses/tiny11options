using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Extraction;
using Tiny11Options.Launcher.Headless;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

// Runs real PowerShell children, with small scripts in place of the build.
public class HeadlessBuildTests : IDisposable
{
    // The launcher uses Windows PowerShell. The variable is for running these tests elsewhere.
    private static readonly string PowerShell =
        Environment.GetEnvironmentVariable("TINY11_TEST_POWERSHELL") ?? "powershell.exe";

    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-headless-").FullName;

    public void Dispose()
    {
        try { Directory.Delete(_dir, recursive: true); } catch { /* a child may still be closing */ }
    }

    // Hands over the first line that starts with a given text, the moment it is written.
    private sealed class LineSignal(string start) : StringWriter
    {
        private readonly TaskCompletionSource<string> _line = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public Task<string> Line => _line.Task;

        public override void WriteLine(string? value)
        {
            base.WriteLine(value);
            if (value?.StartsWith(start) == true) _line.TrySetResult(value);
        }
    }

    private string Script(string body)
    {
        var path = Path.Combine(_dir, "child.ps1");
        File.WriteAllText(path, body);
        return "-NoProfile -ExecutionPolicy Bypass -File \"" + path + "\"";
    }

    [Fact]
    public void Output_ReachesTheConsole_WithoutALog()
    {
        var output = new StringWriter();
        var error = new StringWriter();
        var exit = HeadlessBuild.RunChild(PowerShell, Script("Write-Output 'to stdout'; [Console]::Error.WriteLine('to stderr'); exit 3"),
            _dir, output, error, log: null, CancellationToken.None);

        Assert.Equal(3, exit);
        Assert.Contains("to stdout", output.ToString());
        Assert.Contains("to stderr", error.ToString());
    }

    [Fact]
    public void Output_ReachesTheConsoleAndTheLog()
    {
        var output = new StringWriter();
        var log = new StringWriter();
        HeadlessBuild.RunChild(PowerShell, Script("Write-Output 'one line'; [Console]::Error.WriteLine('an error')"),
            _dir, output, new StringWriter(), log, CancellationToken.None);

        Assert.Contains("one line", output.ToString());
        Assert.Contains("one line", log.ToString());
        Assert.Contains("an error", log.ToString());
    }

    [Fact]
    public void ALotOfStderr_DoesNotBlockTheChild()
    {
        // Far more than a pipe holds: the child would wait forever for someone to read it.
        var error = new StringWriter();
        var exit = HeadlessBuild.RunChild(PowerShell, Script("1..4000 | ForEach-Object { [Console]::Error.WriteLine('x' * 100) }; exit 0"),
            _dir, new StringWriter(), error, log: null, CancellationToken.None);

        Assert.Equal(0, exit);
        Assert.True(error.ToString().Length >= 400_000);
    }

    [Fact]
    public void AccentsInPaths_SurviveOnTheWay()
    {
        // The same switch as in tiny11maker.ps1.
        var output = new StringWriter();
        HeadlessBuild.RunChild(PowerShell,
            Script("if ($env:TINY11OPTIONS_UTF8 -eq '1') { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false }; Write-Output ('Jos' + [char]0xE9)"),
            _dir, output, new StringWriter(), log: null, CancellationToken.None);

        Assert.Contains("Jos\u00e9", output.ToString());
    }

    [Fact]
    public async Task Cancel_EndsTheChildAndItsOwnChildren_AndReportsIt()
    {
        // The grandchild stands for DISM or robocopy, which outlive a killed PowerShell.
        var script = Script(
            $"$child = Start-Process -PassThru -FilePath '{PowerShell}' -ArgumentList '-NoProfile -Command Start-Sleep 600'\n" +
            "Write-Output \"pids $PID $($child.Id)\"\n" +
            "Start-Sleep 600");
        using var cancel = new CancellationTokenSource();
        var output = new LineSignal("pids ");
        var run = Task.Run(() => HeadlessBuild.RunChild(PowerShell, script, _dir, output, new StringWriter(), null, cancel.Token));

        await Task.WhenAny(output.Line, run);
        Assert.False(run.IsCompleted, "the child ended before it was canceled");
        var children = (await output.Line).Split(' ').Skip(1).Select(id => Process.GetProcessById(int.Parse(id))).ToArray();
        cancel.Cancel();

        Assert.Equal(HeadlessBuild.CanceledExitCode, await run);
        foreach (var p in children) await p.WaitForExitAsync();     // ends only when they are gone
    }

    [Fact]
    public void CleanupCommand_NamesTheTwoFoldersOfAStandardBuild()
    {
        var scratch = Path.Combine(_dir, "my scratch");
        Directory.CreateDirectory(Path.Combine(scratch, "tiny11"));

        var line = HeadlessBuild.CleanupArguments(_dir, scratch);

        Assert.NotNull(line);
        Assert.Contains("\"" + Path.Combine(scratch, "scratchdir") + "\"", line);
        Assert.Contains("\"" + Path.Combine(scratch, "tiny11") + "\"", line);
        Assert.Contains("tiny11-cancel-cleanup.ps1", line);
    }

    [Fact]
    public void AfterACancel_TheCleanupScriptRuns_AndWhatItSaysIsShownAndLogged()
    {
        var scratch = Path.Combine(_dir, "my scratch");
        Directory.CreateDirectory(Path.Combine(scratch, "scratchdir"));
        // In place of the real one, which would run DISM: it answers with what it was given.
        File.WriteAllText(Path.Combine(_dir, "tiny11-cancel-cleanup.ps1"),
            "param([string]$MountDir, [string]$SourceDir)\n" +
            "[Console]::WriteLine((@{ type = 'cleanup-complete'; payload = @{ message = \"$MountDir + $SourceDir\" } } | ConvertTo-Json -Compress))");
        var output = new StringWriter();
        var log = new StringWriter();

        HeadlessBuild.CleanUpAfterCancel(PowerShell, _dir, new HeadlessScriptArgs(Array.Empty<string>(), scratch, "E:"), output, new StringWriter(), log);

        var expected = "[cleanup] " + Path.Combine(scratch, "scratchdir") + " + " + Path.Combine(scratch, "tiny11");
        Assert.Contains("Build canceled.", output.ToString());
        Assert.Contains(expected, output.ToString());
        Assert.Contains(expected, log.ToString());
    }

    [Fact]
    public void NoCleanup_WhenTheBuildHadNotCreatedAnything()
    {
        Assert.Null(HeadlessBuild.CleanupArguments(_dir, Path.Combine(_dir, "scratch")));
    }

    [Theory]
    [InlineData("{\"type\":\"cleanup-progress\",\"payload\":{\"step\":\"Removing C:\\\\Jos\\u00e9\",\"percent\":60}}", "[cleanup] Removing C:\\Jos\u00e9")]
    [InlineData("{\"type\":\"cleanup-error\",\"payload\":{\"message\":\"REBOOT REQUIRED\",\"stackTrace\":\"at x\"}}", "[cleanup] ERROR: REBOOT REQUIRED")]
    [InlineData("{\"type\":\"cleanup-complete\",\"payload\":{\"message\":\"Cleanup complete.\"}}", "[cleanup] Cleanup complete.")]
    [InlineData("not a marker", "[cleanup] not a marker")]
    public void CleanupMarkers_AreShownAsText(string line, string expected)
    {
        Assert.Equal(expected, HeadlessBuild.DescribeCleanupLine(line));
    }

    [Theory]
    [InlineData(@"C:\isos\Win11.iso", true)]
    [InlineData(@"C:\isos\WIN11.ISO", true)]
    [InlineData("E:", false)]
    [InlineData("E", false)]
    [InlineData(null, false)]
    public void OnlyAnIsoFile_IsDismounted(string? source, bool dismounted)
    {
        Assert.Equal(dismounted, HeadlessBuild.IsIsoFile(source));
    }

    [Fact]
    public void EverythingTheCleanupLoads_IsExtracted()
    {
        var names = ResourceFiles.Scripts().Keys.ToHashSet();
        foreach (var needed in new[] { "tiny11-cancel-cleanup.ps1", "src/Tiny11.Hives.psm1", "src/Tiny11.Wim.psm1", "src/Tiny11.Actions.Filesystem.psm1" })
            Assert.Contains(needed, names);
    }
}
