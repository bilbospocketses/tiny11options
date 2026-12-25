using System;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Handlers;

namespace Tiny11Options.Launcher.Gui;

/// Decides what closing the window does while a build runs. Every way to close it ends up in the window's Closing event,
/// the page's own Close button included, so none of them gets past this.
internal sealed class CloseGuard
{
    private readonly BuildHandlers _build;
    private readonly CleanupHandlers _cleanup;
    private readonly Bridge.Bridge _bridge;
    private readonly Func<bool> _askToCancel;
    private readonly Action _close;
    private bool _ending;

    public CloseGuard(BuildHandlers build, CleanupHandlers cleanup, Bridge.Bridge bridge, Func<bool> askToCancel, Action close)
    {
        _build = build;
        _cleanup = cleanup;
        _bridge = bridge;
        _askToCancel = askToCancel;
        _close = close;
    }

    /// False: the window stays open. If the user agreed to cancel the build, it closes by itself once that is done.
    public bool MayClose()
    {
        if (_ending) return false;
        // The page has said so after the failed cancel. Asking and trying again each time would keep the window for ever.
        if (_build.StopFailed) return true;
        // After a cancel the source ISO is unmounted in the background, and that would end with the window.
        if (!_build.IsBuilding && _build.PendingDismount.IsCompleted) return true;
        if (!_build.IsBuilding || _askToCancel())
        {
            _ending = true;
            _ = EndBuildAndCloseAsync();
        }
        return false;
    }

    private async Task EndBuildAndCloseAsync()
    {
        // Out of the Closing event first: a window cannot be closed from inside it.
        await Task.Yield();
        var done = false;
        try
        {
            done = await EndBuildAsync();
            if (done) await _build.PendingDismount;
        }
        catch (Exception ex) { _bridge.SendToJs(Bridge.BridgeMessage.HandlerError("cancel-build", ex.Message)); }
        finally { _ending = false; }
        if (done) _close();
    }

    // The page gets the same messages as for its own Cancel button, so it shows what is going on. After a failure the
    // window stays open with the reason; closing it again then goes through, unless the build still runs.
    private async Task<bool> EndBuildAsync()
    {
        if (!_build.IsBuilding) return true;  // it ended while the question was open
        var canceled = await _build.HandleAsync("cancel-build", null);
        _bridge.SendToJs(canceled!);
        // Also when the build has ended, but perhaps not everything it started: then nothing may be cleaned up under it.
        if (_build.IsBuilding || canceled!.Type == "handler-error") return false;
        if (_build.Leftover is not { } left) return true;

        // The script can wait up to 15 seconds for the build lock before it reports anything.
        _bridge.SendToJs(new Bridge.BridgeMessage
        {
            Type = "cleanup-progress",
            Payload = new JsonObject { ["step"] = "Starting cleanup", ["percent"] = 0 },
        });
        Bridge.BridgeMessage? started;
        try
        {
            started = await _cleanup.HandleAsync("start-cleanup", new JsonObject
            {
                ["mountDir"] = left.MountDir,
                ["sourceDir"] = left.SourceDir,
            });
        }
        // Under the cleanup's name, or the page would stay on "Starting cleanup".
        catch (Exception ex) { started = Bridge.BridgeMessage.HandlerError("start-cleanup", ex.Message); }
        if (started!.Type == "cleanup-started") return await _cleanup.Running;
        _bridge.SendToJs(started);
        return false;
    }
}
