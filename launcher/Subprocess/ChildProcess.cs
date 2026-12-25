using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Tiny11Options.Launcher.Subprocess;

public sealed record ChildExit(int ExitCode, string Stderr);

public interface IChildProcess
{
    /// Completes when the process has ended and everything it wrote has been handed over.
    Task<ChildExit> Finished { get; }

    /// Ends the process and everything it started. False when something is still running after `patience`.
    Task<bool> StopAsync(TimeSpan patience);
}

/// The seam that lets tests put a scripted child in place of powershell.exe.
public interface IChildStarter
{
    /// The two callbacks run on background threads, one line at a time per stream. With endsWithLauncher, Windows also
    /// ends the child when the launcher itself goes away.
    IChildProcess Start(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher);
}

public sealed class ChildStarter : IChildStarter
{
    public IChildProcess Start(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
        => new ChildProcess(psi, onStdout, onStderr, endsWithLauncher);
}

internal sealed class ChildProcess : IChildProcess
{
    private const int KeptStderr = 16 * 1024;
    private static readonly TimeSpan QuietAfterExit = TimeSpan.FromSeconds(10);

    private readonly Process _process;
    private readonly JobObject? _job;
    private long _lines;

    public ChildProcess(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
    {
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;

        _job = endsWithLauncher ? new JobObject() : null;
        try
        {
            _process = WindowsPowerShell.Start(psi) ?? throw new InvalidOperationException($"{psi.FileName} could not be started.");
        }
        catch
        {
            _job?.Dispose();
            throw;
        }
        try
        {
            _job?.Add(_process);
        }
        catch
        {
            // Not holding on to it means not being able to stop it later.
            _process.Kill(entireProcessTree: true);
            _process.Dispose();
            _job!.Dispose();
            throw;
        }

        // Both streams are read from the start. A child that fills an unread pipe waits for ever.
        var stderr = new StringBuilder();
        var streams = Task.WhenAll(
            ReadAsync(_process.StandardOutput, onStdout),
            ReadAsync(_process.StandardError, line =>
            {
                if (stderr.Length < KeptStderr) stderr.AppendLine(line);
                onStderr(line);
            }));
        Finished = FinishAsync(streams, stderr);
    }

    public Task<ChildExit> Finished { get; }

    private Task ReadAsync(StreamReader stream, Action<string> onLine) => Task.Run(async () =>
    {
        while (await stream.ReadLineAsync() is { } line)
        {
            Interlocked.Increment(ref _lines);
            // A line that cannot be delivered must not cost the lines after it.
            try { onLine(line); } catch { }
        }
    });

    private async Task<ChildExit> FinishAsync(Task streams, StringBuilder stderr)
    {
        await _process.WaitForExitAsync();
        // The last lines are usually still on their way. A helper that outlives the child can hold the pipes open for
        // ever, so the wait ends once nothing has come for a while.
        long seen;
        do
        {
            seen = Interlocked.Read(ref _lines);
            await Task.WhenAny(streams, Task.Delay(QuietAfterExit));
        } while (!streams.IsCompleted && Interlocked.Read(ref _lines) != seen);

        var result = new ChildExit(_process.ExitCode, streams.IsCompleted ? stderr.ToString() : "");
        _job?.Dispose();
        _process.Dispose();
        return result;
    }

    public async Task<bool> StopAsync(TimeSpan patience)
    {
        if (Finished.IsCompleted) return true;
        var deadline = Stopwatch.StartNew();
        try
        {
            if (_job is null) _process.Kill(entireProcessTree: true);
            else _job.Terminate();

            while (!_process.HasExited || _job is { IsEmpty: false })
            {
                if (deadline.Elapsed > patience) return false;
                await Task.Delay(50);
            }
            return true;
        }
        // Either FinishAsync has just let go of the process, because it ended, or Windows refused.
        catch (Exception) { return await Task.WhenAny(Finished, Task.Delay(patience)) == Finished; }
    }
}
