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
using Tiny11Options.Launcher.Subprocess;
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
    public async Task Cancel_AlsoEndsAProgramWhoseOwnParentIsGone()
    {
        // As when a script starts a tool that starts another one and ends: nothing leads from the
        // build to that last one any more.
        var middle = Path.Combine(_dir, "middle.ps1");
        var id = Path.Combine(_dir, "id.txt");
        File.WriteAllText(middle,
            $"$last = Start-Process -PassThru -FilePath '{PowerShell}' -ArgumentList '-NoProfile -Command Start-Sleep 600'\n" +
            $"Set-Content -LiteralPath '{id}' -Value $last.Id");
        var script = Script(
            $"$middle = Start-Process -PassThru -FilePath '{PowerShell}' -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File \"{middle}\"'\n" +
            "$middle.WaitForExit()\n" +
            $"Write-Output \"last $(Get-Content -LiteralPath '{id}')\"\n" +
            "Start-Sleep 600");
        using var cancel = new CancellationTokenSource();
        var output = new LineSignal("last ");
        var run = Task.Run(() => HeadlessBuild.RunChild(PowerShell, script, _dir, output, new StringWriter(), null, cancel.Token));

        await Task.WhenAny(output.Line, run);
        Assert.False(run.IsCompleted, "the child ended before it was canceled");
        using var last = Process.GetProcessById(int.Parse((await output.Line).Split(' ')[1]));
        try
        {
            cancel.Cancel();
            Assert.Equal(HeadlessBuild.CanceledExitCode, await run);
            // timing: allow -- the program was already ended and has no work left: only its exit signal is waited for.
            Assert.True(last.WaitForExit(TimeSpan.FromMinutes(2)), "it still runs, and the cleanup would start under it");
        }
        finally { last.Kill(); }
    }

    [Fact]
    public void AFailedCleanup_IsReported_AndItsErrorsReachTheLog()
    {
        var scratch = Path.Combine(_dir, "scratch");
        Directory.CreateDirectory(Path.Combine(scratch, "scratchdir"));
        File.WriteAllText(Path.Combine(_dir, "tiny11-cancel-cleanup.ps1"), "[Console]::Error.WriteLine('it broke'); exit 5");
        var error = new StringWriter();
        var log = new StringWriter();

        HeadlessBuild.CleanUpAfterCancel(PowerShell, _dir, new HeadlessScriptArgs(Array.Empty<string>(), scratch, "E:"), new StringWriter(), error, log);

        foreach (var text in new[] { error.ToString(), log.ToString() })
        {
            Assert.Contains("it broke", text);
            Assert.Contains("[cleanup] ERROR: The cleanup failed (exit code 5).", text);
        }
    }

    // Starts what it is given as ChildProcess does, but leaves the two streams to the test.
    private sealed class UnreadStarter : IChildStarter, IChildProcess
    {
        private readonly TaskCompletionSource<Process> _started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public Task<Process> Started => _started.Task;
        public Task<ChildExit> Finished { get; } = new TaskCompletionSource<ChildExit>().Task;
        public Task<bool> StopAsync(TimeSpan patience) => throw new InvalidOperationException("Nothing may stop the cleanup.");

        public IChildProcess Start(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
        {
            Assert.False(endsWithLauncher);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            _started.SetResult(WindowsPowerShell.Start(psi)!);
            return this;
        }
    }

    // What a script writes to its counter file. Null while the file is not there yet, is being
    // written, or cannot be read: that says nothing about the script.
    private static int? ReadCounter(string path)
    {
        try
        {
            // Shared, so that the script can write at the same moment.
            using var reader = new StreamReader(new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
            return int.TryParse(reader.ReadToEnd(), out var count) ? count : null;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return null; }
    }

    // As long as the counter moves, the script may take as long as it needs.
    private static void WaitWhileItCounts(Process script, string counter)
    {
        var window = TimeSpan.FromMinutes(2);
        int? seen = null;
        var unknown = 0;
        // timing: allow -- a no-progress window: it starts again each time the counter has moved.
        while (!script.WaitForExit(window))
        {
            if (ReadCounter(counter) is { } now)
            {
                Assert.True(now != seen, $"It hangs: its counter stayed at {now} for {window.TotalMinutes} minutes.");
                seen = now;
                unknown = 0;
            }
            else
            {
                Assert.True(++unknown < 2, $"Its counter could not be read twice in a row, {window.TotalMinutes} minutes apart. The last value was {seen?.ToString() ?? "none"}.");
            }
        }
    }

    [Fact]
    public async Task ACleanupWhoseLauncherIsGone_FinishesItsWork()
    {
        // What a second Ctrl+C, and closing the terminal, leave it with: both of its streams are
        // closed at the other end, and it goes on writing to them.
        var scratch = Path.Combine(_dir, "scratch");
        Directory.CreateDirectory(Path.Combine(scratch, "scratchdir"));
        var go = Path.Combine(_dir, "go.txt");
        var last = Path.Combine(_dir, "last.txt");
        var counter = Path.Combine(_dir, "counter.txt");
        File.WriteAllText(Path.Combine(_dir, "tiny11-cancel-cleanup.ps1"),
            "param([string]$MountDir, [string]$SourceDir)\n" +
            "$ErrorActionPreference = 'Continue'\n" +
            $"function Count($n) {{ [System.IO.File]::WriteAllText('{counter}', \"$n\") }}\n" +
            "try {\n" +
            "    [Console]::WriteLine('started')\n" +
            $"    while (-not (Test-Path -LiteralPath '{go}')) {{ Start-Sleep -Milliseconds 50 }}\n" +
            "    foreach ($i in 1..100) { Count $i; [Console]::WriteLine('m' * 5000); [Console]::Error.WriteLine('e' * 5000) }\n" +
            "    Write-Error 'an error of PowerShell itself'; Count 101\n" +
            "    Write-Warning 'a warning'; Count 102\n" +
            "    Write-Output 'plain output'; Count 103\n" +
            $"    Set-Content -LiteralPath '{last}' -Value 'all done'\n" +
            $"}} catch {{ Set-Content -LiteralPath '{last}' -Value \"stopped: $_\"; exit 1 }}\n" +
            "exit 0");

        using var leave = new CancellationTokenSource();
        var starter = new UnreadStarter();
        var run = Task.Run(() => HeadlessBuild.CleanUpAfterCancel(PowerShell, _dir, new HeadlessScriptArgs(Array.Empty<string>(), scratch, "E:"),
            new StringWriter(), new StringWriter(), null, leave.Token, starter));
        if (await Task.WhenAny(starter.Started, run) == run) await run;
        using var cleanup = await starter.Started;
        try
        {
            Assert.Equal("started", await cleanup.StandardOutput.ReadLineAsync());
            leave.Cancel();
            await run;
            cleanup.StandardOutput.Dispose();
            cleanup.StandardError.Dispose();
            File.WriteAllText(go, "");

            // Also the proof that both streams were closed: it writes far more than a pipe holds, so
            // with a stream still open, and nobody reading, it would stop counting.
            WaitWhileItCounts(cleanup, counter);
            Assert.Equal("all done", File.ReadAllText(last).Trim());
            Assert.Equal(0, cleanup.ExitCode);
        }
        finally { cleanup.Kill(); }
    }

    [Fact]
    public void AnOutputPathWithASpaceAndAClosingBackslash_ReachesTheScriptAsOneArgument()
    {
        // On a command line, a backslash before the closing quote can swallow the quote and the arguments after it.
        var script = Path.Combine(_dir, "my script.ps1");
        File.WriteAllText(script, "param([string]$OutputPath, [string]$Edition, [string]$ScratchDir, [switch]$NonInteractive)\n" +
            "foreach ($value in $OutputPath, $Edition, $ScratchDir, \"$NonInteractive\") { [Console]::WriteLine(\"[$value]\") }");
        var output = new StringWriter();
        var error = new StringWriter();

        var args = HeadlessRunner.ResolveArguments(["-OutputPath", @"my isos\", "-Edition", "Windows 11 Pro", "-ScratchDir", "s"], _dir).Args;
        Assert.Equal(0, HeadlessBuild.RunChild(PowerShell, HeadlessRunner.BuildPwshArgLine(script, args), _dir, output, error, null, CancellationToken.None));
        Assert.Equal("", error.ToString());
        Assert.Equal(new[] { $"[{Path.Combine(_dir, @"my isos\")}]", "[Windows 11 Pro]", $"[{Path.Combine(_dir, "s")}]", "[True]" },
            output.ToString().Split(Environment.NewLine, StringSplitOptions.RemoveEmptyEntries));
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
