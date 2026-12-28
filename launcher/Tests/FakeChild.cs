using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Subprocess;

namespace Tiny11Options.Launcher.Tests;

/// Stands in for powershell.exe: the test plays the script.
internal sealed class FakeStarter : IChildStarter
{
    public List<FakeChild> Children { get; } = new();
    public FakeChild Child => Children.Last();
    public bool Fails { get; set; }
    public Exception Failure { get; set; } = new InvalidOperationException("no powershell");
    public Action<FakeChild>? OnStart { get; set; }

    public IChildProcess Start(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
    {
        if (Fails) throw Failure;
        Children.Add(new FakeChild(psi, onStdout, onStderr, endsWithLauncher));
        OnStart?.Invoke(Child);
        return Child;
    }
}

internal sealed class FakeChild : IChildProcess
{
    private readonly TaskCompletionSource<ChildExit> _finished = new();

    public FakeChild(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
    {
        StartInfo = psi;
        Stdout = onStdout;
        Stderr = onStderr;
        EndsWithLauncher = endsWithLauncher;
    }

    public ProcessStartInfo StartInfo { get; }
    public Action<string> Stdout { get; }
    public Action<string> Stderr { get; }
    public bool EndsWithLauncher { get; }
    public bool CanBeStopped { get; set; } = true;
    public Action? OnStop { get; set; }
    /// How long the next stop takes to answer.
    public Task StopTakes { get; set; } = Task.CompletedTask;

    public Task<ChildExit> Finished => _finished.Task;

    public void Exit(int code, string stderr = "") => _finished.SetResult(new ChildExit(code, stderr));
    public void EndUnknown(Exception reason) => _finished.SetException(reason);
    public void ExitIfRunning() => _finished.TrySetResult(new ChildExit(-1, ""));

    public async Task<bool> StopAsync(TimeSpan patience)
    {
        OnStop?.Invoke();
        await StopTakes;
        if (CanBeStopped) _finished.TrySetResult(new ChildExit(-1, ""));
        return CanBeStopped;
    }
}
