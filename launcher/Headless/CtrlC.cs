using System;
using System.Threading;

namespace Tiny11Options.Launcher.Headless;

// The first Ctrl+C cancels the build. The next one leaves at once, whatever is still going on.
internal sealed class CtrlC : IDisposable
{
    private readonly CancellationTokenSource _cancel = new();
    private readonly CancellationTokenSource _leave = new();
    private int _presses;

    public CancellationToken Cancel => _cancel.Token;
    public CancellationToken Leave => _leave.Token;

    public void Press()
    {
        if (Interlocked.Increment(ref _presses) == 1) _cancel.Cancel();
        else _leave.Cancel();
    }

    public void Dispose()
    {
        _cancel.Dispose();
        _leave.Dispose();
    }
}
