using System;
using System.Diagnostics;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Subprocess;

namespace Tiny11Options.Launcher.Tests;

/// A job in which something outlives the child. Terminate ends the child itself, and the test says when the rest is gone.
internal sealed class SlowJob : IJob
{
    private Process? _child;
    private bool _isEmpty;

    /// Ends with the child, whatever else the job holds.
    public Task ChildEnded { get; private set; } = Task.CompletedTask;
    public int Terminations { get; private set; }
    public bool Closed { get; private set; }
    public Exception? Refusal { get; set; }
    public Exception? CannotTell { get; set; }

    public bool IsEmpty
    {
        get => CannotTell is null ? _isEmpty : throw CannotTell;
        set => _isEmpty = value;
    }

    public void Add(Process process)
    {
        // Its own handle, because ChildProcess closes the one it has.
        _child = Process.GetProcessById(process.Id);
        ChildEnded = _child.WaitForExitAsync();
    }

    public void Terminate()
    {
        if (Closed) throw new ObjectDisposedException(nameof(SlowJob));
        Terminations++;
        if (Refusal is not null) throw Refusal;
        if (!_child!.HasExited) _child.Kill();
    }

    public void Dispose() => Closed = true;
}
