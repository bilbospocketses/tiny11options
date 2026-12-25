using System;
using System.IO;
using System.Threading.Channels;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Headless;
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
        HeadlessRunner.Build("powershell.exe", "", _scratch, new HeadlessScriptArgs([], _scratch, source), _output, error ?? _error, log ?? _log, _ctrlC, _starter));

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

    // Everything that reaches the drive fails. A file keeps what it could not write, so closing it fails once more.
    private sealed class FullDrive : MemoryStream
    {
        public override void Write(byte[] buffer, int offset, int count) => throw new IOException("There is not enough space on the disk.");
        public override void Write(ReadOnlySpan<byte> buffer) => throw new IOException("There is not enough space on the disk.");
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public async Task AFullLogDrive_KeepsTheExitCodeOfTheBuild(int code)
    {
        var log = new StreamWriter(new BufferedStream(new FullDrive())) { AutoFlush = true };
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

    [Fact]
    public async Task AnUnexpectedErrorThatCannotBeShownOrLogged_StillGives1()
    {
        _starter.Fails = true;
        var log = new StreamWriter(new BufferedStream(new FullDrive())) { AutoFlush = true };
        Assert.Equal(1, await EndAsync(Build(log: log, error: new NoConsole())));
    }
}
