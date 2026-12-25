using System;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Subprocess;

namespace Tiny11Options.Launcher.Gui.Handlers;

// Handles the "Run cleanup automatically" button on the Build cancelled /
// Build failed UI. Spawns powershell.exe against tiny11-cancel-cleanup.ps1
// with -MountDir and -SourceDir from the JS payload (which JS got from the
// mount-state build-progress marker the pipeline emits at install.wim mount).
//
// Mirrors BuildHandlers' forwarder pattern: stdout is parsed line-by-line as
// JSON markers (cleanup-progress / cleanup-complete / cleanup-error) and
// forwarded via Bridge.SendToJs. No cancel flow -- the cleanup script is
// bounded (10-30 seconds typical), so we don't expose a "cancel the cleanup"
// path. For the same reason it does not end with the launcher, as a build does:
// a cleanup that is left alone finishes by itself.
public class CleanupHandlers : IBridgeHandler
{
    private readonly Bridge.Bridge _bridge;
    private readonly string _resourcesDir;
    private readonly ActivityGate _gate;
    private readonly IChildStarter _starter;

    public CleanupHandlers(Bridge.Bridge bridge, string resourcesDir, ActivityGate? gate = null, IChildStarter? starter = null)
    {
        _bridge = bridge;
        _resourcesDir = resourcesDir;
        _gate = gate ?? new ActivityGate();
        _starter = starter ?? new ChildStarter();
    }

    /// The last cleanup that was started. True when it reported success.
    public Task<bool> Running { get; private set; } = Task.FromResult(true);

    public IEnumerable<string> HandledTypes => new[] { "start-cleanup" };

    public Task<Bridge.BridgeMessage?> HandleAsync(string type, JsonObject? payload)
    {
        var mountDir = payload?["mountDir"]?.ToString() ?? "";
        var sourceDir = payload?["sourceDir"]?.ToString() ?? "";
        // The ISO of the last finished build, empty when there is none. The PS
        // script refuses to wipe a target that contains it.
        var outputIso = IsoToProtect(payload?["outputIso"]?.ToString() ?? "");

        if (string.IsNullOrWhiteSpace(mountDir) || string.IsNullOrWhiteSpace(sourceDir))
        {
            return Reply(new Bridge.BridgeMessage
            {
                Type = "cleanup-error",
                Payload = new JsonObject { ["message"] = "start-cleanup requires mountDir and sourceDir in the payload." },
            });
        }

        var psArgs = BuildCleanupArgs(_resourcesDir, mountDir, sourceDir, outputIso);
        var psi = new ProcessStartInfo
        {
            FileName = SystemTools.PowerShell,
            Arguments = psArgs,
            WorkingDirectory = _resourcesDir,
        };

        if (!Running.IsCompleted) return Reply(Error("A cleanup is already running."));
        if (!_gate.TryBeginJob()) return Reply(Error(ActivityGate.UpdateRunning));
        // A second run (Retry cleanup) must not see the first one's marker, or a crash would never reach the page.
        _terminalMarkerSeen = false;
        _succeeded = false;
        IChildProcess cleanup;
        try
        {
            cleanup = _starter.Start(psi, ForwardJsonLine, _ => { }, endsWithLauncher: false);
        }
        catch
        {
            _gate.EndJob();
            throw;
        }
        Running = FinishAsync(cleanup);
        return Reply(new Bridge.BridgeMessage { Type = "cleanup-started", Payload = new JsonObject() });
    }

    private static Task<Bridge.BridgeMessage?> Reply(Bridge.BridgeMessage message) => Task.FromResult<Bridge.BridgeMessage?>(message);

    private async Task<bool> FinishAsync(IChildProcess cleanup)
    {
        try
        {
            var exit = await cleanup.Finished;
            if (!_terminalMarkerSeen)
            {
                _bridge.SendToJs(new Bridge.BridgeMessage
                {
                    Type = "cleanup-error",
                    Payload = new JsonObject
                    {
                        ["message"] = string.IsNullOrWhiteSpace(exit.Stderr)
                            ? $"Cleanup process exited with code {exit.ExitCode} and no output"
                            : exit.Stderr.Trim(),
                    },
                });
            }
        }
        catch { /* the page is gone */ }
        finally { _gate.EndJob(); }
        return _succeeded;
    }

    private volatile bool _succeeded;

    // `volatile`: ForwardJsonLine writes it on the stdout reader's thread and
    // FinishAsync reads it on another. Without it a duplicate "exit code N"
    // cleanup-error could follow the script's own. d637289 review consistency fix.
    private volatile bool _terminalMarkerSeen;

    private void ForwardJsonLine(string line)
    {
        try
        {
            var node = JsonNode.Parse(line) as JsonObject;
            var t = node?["type"]?.ToString();
            if (t is "cleanup-progress" or "cleanup-complete" or "cleanup-error")
            {
                if (t is "cleanup-complete" or "cleanup-error") _terminalMarkerSeen = true;
                if (t is "cleanup-complete") _succeeded = true;
                // DeepClone the payload so the new BridgeMessage owns it cleanly
                // (same reason as BuildHandlers.ForwardJsonLine -- otherwise
                // System.Text.Json throws "node already has a parent" when the
                // payload is re-serialized inside SendToJs).
                var payloadClone = node!["payload"]?.DeepClone() as JsonObject;
                try { _bridge.SendToJs(new Bridge.BridgeMessage { Type = t, Payload = payloadClone }); }
                catch { /* SendToJs must not crash the read loop */ }
            }
        }
        catch { /* malformed line -- ignore */ }
    }

    // The script judges the path alone, and tells the user to move the ISO out and try again. Once it has been moved
    // there is nothing left to protect, and naming the old path would make every retry fail.
    internal static string IsoToProtect(string outputIso) => File.Exists(outputIso) ? outputIso : "";

    // Extracted for testability: builds the powershell.exe -Arguments string.
    // Callers that need to unit-test the routing can invoke this directly via
    // reflection without spawning a real process.
    internal static string BuildCleanupArgs(string resourcesDir, string mountDir, string sourceDir, string outputIso = "")
    {
        var script = Path.Combine(resourcesDir, "tiny11-cancel-cleanup.ps1");
        var args = new System.Text.StringBuilder("-ExecutionPolicy Bypass -NoProfile -NonInteractive -File ");
        args.Append(ArgQuoting.QuoteIfNeeded(script));
        args.Append(" -MountDir ").Append(ArgQuoting.QuoteIfNeeded(mountDir));
        args.Append(" -SourceDir ").Append(ArgQuoting.QuoteIfNeeded(sourceDir));
        if (!string.IsNullOrWhiteSpace(outputIso))
        {
            args.Append(" -OutputIso ").Append(ArgQuoting.QuoteIfNeeded(outputIso));
        }
        return args.ToString();
    }

    private static Bridge.BridgeMessage Error(string msg)
        => Bridge.BridgeMessage.HandlerError("start-cleanup", msg);
}
