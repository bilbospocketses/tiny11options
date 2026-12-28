using System;
using System.ComponentModel;
using System.IO;
using System.Threading.Channels;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Headless;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

// What Ctrl+C does in each phase, and what becomes of the exit code, with the test in the place
// of PowerShell.
public sealed class HeadlessCancelTests : IDisposable
{
    private readonly string _scratch = Directory.CreateTempSubdirectory("tiny11-ctrlc-").FullName;
    private readonly FakeStarter _starter = new();
    private readonly CtrlC _ctrlC = new();
    private readonly StringWriter _output = new();
    private readonly StringWriter _error = new();
    private readonly StringWriter _log = new();
    private Func<bool> _anotherBuildRuns = () => false;

    private readonly Channel<FakeChild> _started = Channel.CreateUnbounded<FakeChild>();

    public HeadlessCancelTests()
    {
        Directory.CreateDirectory(Path.Combine(_scratch, "tiny11"));
        _starter.OnStart = child => _started.Writer.TryWrite(child);
    }

    public void Dispose()
    {
        _ctrlC.Dispose();
        Directory.Delete(_scratch, recursive: true);
    }

    private Task<int> Build(string source = @"D:\win.iso", TextWriter? log = null, TextWriter? error = null) => Task.Run(() =>
        HeadlessRunner.Build("powershell.exe", "", _scratch, new HeadlessScriptArgs([], _scratch, source), _output, error ?? _error, log ?? _log, _ctrlC, _starter, () => _anotherBuildRuns()));

    // Nothing here takes time, so a run that says nothing for minutes hangs.
    private static Task<int> EndAsync(Task<int> run) => run.WaitAsync(TimeSpan.FromMinutes(2));

    private async Task<FakeChild> NextChildAsync(Task run)
    {
        var next = _started.Reader.ReadAsync().AsTask();
        if (await Task.WhenAny(next, run).WaitAsync(TimeSpan.FromMinutes(2)) == run)
        {
            await run;
            Assert.Fail("It ended without starting another child");
        }
        return await next;
    }

    [Fact]
    public async Task OnlyTheBuildEndsWithTheLauncher_AndTheCleanupWaitsForItsEnd()
    {
        var run = Build();
        var build = await NextChildAsync(run);
        Assert.True(build.EndsWithLauncher);
        // The first try does not get everything to end.
        var tries = 0;
        build.CanBeStopped = false;
        build.OnStop = () =>
        {
            Assert.Single(_starter.Children);
            build.CanBeStopped = ++tries == 2;
        };
        _ctrlC.Press();

        var cleanup = await NextChildAsync(run);
        Assert.Equal(2, tries);
        Assert.Contains("tiny11-cancel-cleanup.ps1", cleanup.StartInfo.Arguments);
        Assert.False(cleanup.EndsWithLauncher);
        Assert.DoesNotContain("Unmounting", _output.ToString());
        cleanup.Exit(0);

        var unmount = await NextChildAsync(run);
        Assert.Contains("Dismount-DiskImage", unmount.StartInfo.Arguments);
        Assert.Equal(@"D:\win.iso", unmount.StartInfo.Environment["TINY11_ISO"]);
        Assert.False(unmount.EndsWithLauncher);
        unmount.Exit(0);

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.Empty(_error.ToString());
        Assert.Contains("finished (exit 14)", _log.ToString());
        // With Start-Process -Wait, the shell may take the second Ctrl+C for itself.
        Assert.Equal(3, _output.ToString().Split("Press Ctrl+C again, or close this terminal, to leave at once").Length - 1);
    }

    [Fact]
    public async Task TheIso_IsLeftToAnotherBuild_AndThatIsSaid()
    {
        var run = Build();
        await NextChildAsync(run);
        _ctrlC.Press();
        var cleanup = await NextChildAsync(run);
        // The cleanup takes the same lock, so only what is there after it counts.
        _anotherBuildRuns = () => cleanup.Finished.IsCompleted;
        cleanup.Exit(0);

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.Equal(2, _starter.Children.Count);
        foreach (var text in new[] { _output.ToString(), _log.ToString() })
        {
            var line = Assert.Single(text.Split('\n'), l => l.Contains("was not unmounted"));
            Assert.Equal(@"The source ISO was not unmounted, because another tiny11options build or cleanup is running on this PC: 'D:\win.iso'.", line.TrimEnd());
            Assert.DoesNotContain("Unmounting", text);
        }
    }

    [Fact]
    public async Task WhenNobodyKnowsWhetherAllHasEnded_NothingIsCleanedUp_AndThatIsSaid()
    {
        var run = Build();
        var build = await NextChildAsync(run);
        build.CanBeStopped = false;
        build.OnStop = () => build.EndUnknown(new EndUnknownException(new InvalidOperationException("The handle is invalid.")));
        _ctrlC.Press();

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.Single(_starter.Children);
        foreach (var text in new[] { _error.ToString(), _log.ToString() })
            Assert.Contains($"has ended (The handle is invalid.). It has been told to end all of it. So nothing was cleaned up. Work folders may still be in '{_scratch}'. The source ISO may still be mounted: 'D:\\win.iso'.", text);
        Assert.Contains("finished (exit 14)", _log.ToString());
    }

    [Fact]
    public async Task ASecondCtrlC_WhileTheBuildStops_LeavesWithoutCleaningUp()
    {
        var run = Build();
        var build = await NextChildAsync(run);
        var tries = 0;
        build.CanBeStopped = false;
        build.OnStop = () => { if (++tries == 3) _ctrlC.Press(); };
        _ctrlC.Press();

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.Single(_starter.Children);
        Assert.Contains($"Left at once, without cleaning up. Windows ends what is still running of the build. Work folders may still be in '{_scratch}'. The source ISO may still be mounted: 'D:\\win.iso'.", _output.ToString());
        Assert.Contains("finished (exit 14)", _log.ToString());
    }

    [Fact]
    public async Task ASecondCtrlC_DuringTheCleanup_LeavesItRunning()
    {
        var run = Build();
        await NextChildAsync(run);
        _ctrlC.Press();
        var cleanup = await NextChildAsync(run);
        var stopped = false;
        cleanup.OnStop = () => stopped = true;
        _ctrlC.Press();

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.False(stopped);
        Assert.Equal(2, _starter.Children.Count);
        Assert.Contains($"Left at once. The cleanup of '{_scratch}' goes on by itself. The source ISO may still be mounted: 'D:\\win.iso'.", _output.ToString());
        Assert.Contains("finished (exit 14)", _log.ToString());
    }

    [Fact]
    public async Task ASecondCtrlC_DuringTheUnmount_Leaves()
    {
        var run = Build();
        await NextChildAsync(run);
        _ctrlC.Press();
        (await NextChildAsync(run)).Exit(0);
        await NextChildAsync(run);
        _ctrlC.Press();

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.Contains("Left at once. The source ISO may still be mounted: 'D:\\win.iso'.", _output.ToString());
    }

    [Fact]
    public async Task ACleanupThatCannotBeStarted_IsReported()
    {
        var run = Build(source: "E:");
        var build = await NextChildAsync(run);
        build.OnStop = () => _starter.Fails = true;
        _ctrlC.Press();

        Assert.Equal(HeadlessBuild.CanceledExitCode, await EndAsync(run));
        Assert.Contains($"[cleanup] ERROR: The cleanup could not be started: no powershell Work folders may still be in '{_scratch}'.", _error.ToString());
        Assert.Contains("could not be started", _log.ToString());
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public async Task AFullLogDrive_KeepsTheExitCodeOfTheBuild(int code)
    {
        var log = new StreamWriter(new FullDrive().Open()) { AutoFlush = true };
        var run = Build(log: log);
        var build = await NextChildAsync(run);
        build.Stdout("a line");
        build.Exit(code);
        Assert.Equal(code, await EndAsync(run));
        Assert.Contains("a line", _output.ToString());
    }

    [Fact]
    public async Task AnUnexpectedError_IsShownAndLogged_AndGives1()
    {
        _starter.Fails = true;
        Assert.Equal(1, await EndAsync(Build()));
        Assert.Contains("[tiny11options] Unexpected error: no powershell", _error.ToString());
        Assert.Contains("[tiny11options] Unexpected error: System.InvalidOperationException: no powershell", _log.ToString());
    }

    private sealed class NoConsole : StringWriter
    {
        public override void WriteLine(string? value) => throw new IOException("The handle is invalid.");
    }

    private const string NoPowerShell = "[tiny11options] Windows PowerShell could not be started (powershell.exe): The system cannot find the file specified.";

    [Fact]
    public async Task WindowsPowerShellThatCannotBeStarted_IsShownAndLogged_AndGives11()
    {
        (_starter.Fails, _starter.Failure) = (true, new Win32Exception(2, "The system cannot find the file specified."));
        Assert.Equal(11, await EndAsync(Build()));
        Assert.Equal(NoPowerShell, _error.ToString().TrimEnd());
        Assert.Equal(NoPowerShell, _log.ToString().TrimEnd());
    }

    [Fact]
    public async Task WindowsPowerShellThatCannotBeStarted_StillGives11_WhenThatCannotBeShownOrLogged()
    {
        (_starter.Fails, _starter.Failure) = (true, new Win32Exception(2, "The system cannot find the file specified."));
        Assert.Equal(11, await EndAsync(Build(error: new NoConsole())));
        Assert.Equal(NoPowerShell, _log.ToString().TrimEnd());

        using var again = new HeadlessCancelTests();
        (again._starter.Fails, again._starter.Failure) = (_starter.Fails, _starter.Failure);
        Assert.Equal(11, await EndAsync(again.Build(log: new StreamWriter(new FullDrive().Open()) { AutoFlush = true })));
        Assert.Equal(NoPowerShell, again._error.ToString().TrimEnd());
    }

    [Theory]
    [InlineData(12, "--log requires a file path argument")]
    [InlineData(10, "Failed to extract runtime resources: no room")]
    [InlineData(13, "Failed to open log file '")]
    [InlineData(1, "Unexpected error: ")]
    public void ARunThatEndsBeforeTheBuild_KeepsItsExitCode_WithAndWithoutAConsole(int code, string message)
    {
        // For 13, a folder is where the log file should be.
        var args = code switch { 12 => new[] { "--log" }, 13 => new[] { "--log", _scratch }, _ => Array.Empty<string>() };
        string Scripts() => code switch { 10 => throw new IOException("no room"), 1 => null!, _ => _scratch };

        Assert.Equal(code, HeadlessRunner.Run(args, _output, _error, _ctrlC, Scripts));
        Assert.StartsWith("[tiny11options] " + message, _error.ToString());
        Assert.Equal(code, HeadlessRunner.Run(args, _output, new NoConsole(), _ctrlC, Scripts));
    }

    [Fact]
    public async Task AnUnexpectedErrorThatCannotBeShownOrLogged_StillGives1()
    {
        _starter.Fails = true;
        var log = new StreamWriter(new FullDrive().Open()) { AutoFlush = true };
        Assert.Equal(1, await EndAsync(Build(log: log, error: new NoConsole())));
    }
}
