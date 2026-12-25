using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Subprocess;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// The real thing: Windows PowerShell as the child.
public sealed class ChildProcessTests : IDisposable
{
    private readonly string _script = Path.Combine(Path.GetTempPath(), $"tiny11-child-{Guid.NewGuid():N}.ps1");

    public void Dispose() => File.Delete(_script);

    private ProcessStartInfo Script(string body)
    {
        File.WriteAllText(_script, body);
        return new ProcessStartInfo(SystemTools.PowerShell, "-ExecutionPolicy Bypass -NoProfile -File " + ArgQuoting.QuoteIfNeeded(_script));
    }

    [Fact]
    public async Task AFullErrorStream_DoesNotStopTheChild()
    {
        var psi = Script("$line = 'x' * 100; foreach ($i in 1..3000) { [Console]::Error.WriteLine($line) }; [Console]::WriteLine('done')");
        var lines = new ConcurrentQueue<string>();
        var errors = 0;
        var child = new ChildStarter().Start(psi, lines.Enqueue, _ => Interlocked.Increment(ref errors), endsWithLauncher: true);

        var exit = await child.Finished;
        Assert.Equal(0, exit.ExitCode);
        Assert.Equal("done", Assert.Single(lines));
        Assert.Equal(3000, errors);
        Assert.StartsWith("xxx", exit.Stderr);
    }

    [Fact]
    public async Task TheLastLines_ArriveBeforeTheEndIsReported_EvenWhenTheProcessEndsFirst()
    {
        // The first line is held until the process is gone, and a little longer: the end must not be reported while the
        // later lines are still on their way.
        var psi = Script("[Console]::WriteLine($PID); foreach ($i in 1..5) { [Console]::WriteLine(\"line $i\") }; exit 4");
        var lines = new ConcurrentQueue<string>();
        var started = new TaskCompletionSource<IChildProcess>();
        var reportedEarly = false;
        var child = new ChildStarter().Start(psi, line =>
        {
            if (int.TryParse(line, out var pid))
            {
                try { using var process = Process.GetProcessById(pid); process.WaitForExit(); }
                catch (ArgumentException) { /* it has already ended */ }
                // timing: allow -- an absence window: running out of it is the passing path, and only a too early end is a failure.
                reportedEarly = started.Task.Result.Finished.Wait(TimeSpan.FromMilliseconds(500));
            }
            else lines.Enqueue(line);
        }, _ => { }, endsWithLauncher: false);
        started.SetResult(child);

        Assert.Equal(4, (await child.Finished).ExitCode);
        Assert.False(reportedEarly);
        Assert.Equal(new[] { "line 1", "line 2", "line 3", "line 4", "line 5" }, lines);
    }

    [Fact]
    public async Task ALineThatCannotBeDelivered_DoesNotCostTheNext()
    {
        var psi = Script("[Console]::WriteLine('one'); [Console]::WriteLine('two')");
        var lines = new ConcurrentQueue<string>();
        var child = new ChildStarter().Start(psi, line => { lines.Enqueue(line); throw new InvalidOperationException(); }, _ => { }, endsWithLauncher: false);
        await child.Finished;
        Assert.Equal(new[] { "one", "two" }, lines);
    }

    [Fact]
    public async Task AnErrorText_IsReturned_AlsoWhenAHelperKeepsThePipeOpen()
    {
        // Started this way, the helper gets the child's own output streams.
        var psi = Script(
            $"$info = New-Object System.Diagnostics.ProcessStartInfo '{SystemTools.PowerShell}', '-NoProfile -Command Start-Sleep 600'\n" +
            "$info.UseShellExecute = $false\n" +
            "[Console]::WriteLine([System.Diagnostics.Process]::Start($info).Id)\n" +
            "[Console]::Error.WriteLine('the disk is full')\nexit 3");
        var pid = new TaskCompletionSource<int>();
        var child = new ChildStarter().Start(psi, line => pid.TrySetResult(int.Parse(line)), _ => { }, endsWithLauncher: false);
        using var helper = Process.GetProcessById(await pid.Task);
        try
        {
            var exit = await child.Finished;
            Assert.False(helper.HasExited, "the helper has ended, so this shows nothing");
            Assert.Equal(new ChildExit(3, "the disk is full" + Environment.NewLine), exit);
        }
        finally { helper.Kill(); }
    }

    [Fact]
    public async Task Stop_EndsTheChildAndWhatItStarted()
    {
        var psi = Script($"$p = Start-Process -FilePath '{SystemTools.PowerShell}' -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 3600' -PassThru -NoNewWindow; [Console]::WriteLine($p.Id); Start-Sleep 3600");
        var pid = new TaskCompletionSource<int>();
        var child = new ChildStarter().Start(psi, line => pid.TrySetResult(int.Parse(line)), _ => { }, endsWithLauncher: true);
        using var grandchild = Process.GetProcessById(await pid.Task);

        Assert.True(await child.StopAsync(TimeSpan.FromMinutes(5)));
        await grandchild.WaitForExitAsync();
        await child.Finished;
        Assert.True(await child.StopAsync(TimeSpan.Zero));
    }

    // Ends the child itself. The test says when the last of what it started is gone.
    private sealed class SlowJob : IJob
    {
        private Process? _process;
        public bool IsEmpty { get; set; }
        public bool Closed { get; private set; }
        public void Add(Process process) => _process = process;
        public void Terminate() { _process?.Kill(); _process = null; }
        public void Dispose() => Closed = true;
    }

    [Fact]
    public async Task Stop_IsNotDone_WhileSomethingOfAnEndedChildStillRuns()
    {
        var job = new SlowJob();
        var child = new ChildProcess(Script("Start-Sleep 600"), _ => { }, _ => { }, job);
        Assert.False(await child.StopAsync(TimeSpan.Zero));

        await child.Finished;
        Assert.False(job.Closed, "a closed job cannot tell any more what is left in it");
        Assert.False(await child.StopAsync(TimeSpan.Zero));

        job.IsEmpty = true;
        Assert.True(await child.StopAsync(TimeSpan.Zero));
        Assert.True(job.Closed);
        Assert.True(await child.StopAsync(TimeSpan.Zero));
    }

    [Fact]
    public async Task Arguments_ArriveAsTheyWereGiven()
    {
        File.WriteAllText(_script, "param([string]$Path, [string]$Other, [switch]$Fast) [Console]::WriteLine(\"$Path|$Other|$Fast\")");
        var result = await new PwshRunner().RunAsync(_script, new[] { "-Path", @"D:\my scratch\", "-Other", "a\"b c", "-Fast" }, Path.GetTempPath());
        Assert.Equal(@"D:\my scratch\|a""b c|True", result.Stdout.Trim());
    }
}
