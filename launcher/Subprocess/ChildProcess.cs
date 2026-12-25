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

/// What ChildProcess needs of a JobObject.
internal interface IJob : IDisposable
{
    void Add(Process process);
    void Terminate();
    bool IsEmpty { get; }
}

public sealed class ChildStarter : IChildStarter
{
    public IChildProcess Start(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
        => new ChildProcess(psi, onStdout, onStderr, endsWithLauncher ? new JobObject() : null);
}

internal sealed class ChildProcess : IChildProcess
{
    private const int KeptStderr = 16 * 1024;
    private static readonly TimeSpan QuietAfterExit = TimeSpan.FromSeconds(10);

    private readonly Process _process;
    private readonly IJob? _job;
    private long _lines;

    // StopAsync asks the job whether it is empty, also after the process itself has ended. So the job is closed by
    // whichever of the two comes last: a closed job cannot tell whether what it held is gone.
    private readonly object _release = new();
    private bool _stopping;
    private bool _ended;
    private bool _jobClosed;

    /// The job, if there is one, belongs to this object from here on.
    public ChildProcess(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, IJob? job)
    {
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;

        _job = job;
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
                lock (stderr) if (stderr.Length < KeptStderr) stderr.AppendLine(line);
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

        // A helper that holds the pipe can still be writing to it.
        string errors;
        lock (stderr) errors = stderr.ToString();
        var result = new ChildExit(_process.ExitCode, errors);
        lock (_release)
        {
            _process.Dispose();
            _ended = true;
            if (!_stopping) CloseJob();
        }
        return result;
    }

    private void CloseJob()
    {
        _job?.Dispose();
        _jobClosed = true;
    }

    private bool IsGone()
    {
        lock (_release)
        {
            if (!_ended && !_process.HasExited) return false;
            if (!_jobClosed && _job is { IsEmpty: false }) return false;
            CloseJob();
            return true;
        }
    }

    public async Task<bool> StopAsync(TimeSpan patience)
    {
        var deadline = Stopwatch.StartNew();
        try
        {
            lock (_release)
            {
                if (_ended && _jobClosed) return true;
                _stopping = true;
                if (_job is null) _process.Kill(entireProcessTree: true);
                else if (!_jobClosed) _job.Terminate();
            }
            while (!IsGone())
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
