namespace Tiny11Options.Launcher.Gui;

public enum UpdateStart { Started, AlreadyRunning, JobRunning }

/// Keeps an update apart from builds and cleanups. Installing an update ends the app, and a build or cleanup that is
/// running then goes on without progress or Cancel. So neither may start while the other runs.
public sealed class ActivityGate
{
    public const string UpdateRunning = "An update is being installed. The app restarts when it is done.";
    public const string JobRunning = "An update cannot be installed while a build or cleanup is running.";

    private readonly object _lock = new();
    private int _jobs;
    private bool _updating;

    /// Starts a build or cleanup, unless an update is being installed. Every true needs one EndJob.
    public bool TryBeginJob()
    {
        lock (_lock)
        {
            if (_updating) return false;
            _jobs++;
            return true;
        }
    }

    public void EndJob()
    {
        lock (_lock) _jobs--;
    }

    /// Starts an update, unless there is one already or a job runs. Every Started needs one EndUpdate.
    public UpdateStart TryBeginUpdate()
    {
        lock (_lock)
        {
            if (_updating) return UpdateStart.AlreadyRunning;
            if (_jobs > 0) return UpdateStart.JobRunning;
            _updating = true;
            return UpdateStart.Started;
        }
    }

    public void EndUpdate()
    {
        lock (_lock) _updating = false;
    }
}
