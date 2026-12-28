using System;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Subprocess;

namespace Tiny11Options.Launcher.Gui.Handlers;

public class BuildHandlers : IBridgeHandler
{
    private readonly Bridge.Bridge _bridge;
    private readonly string _resourcesDir;
    private readonly ActivityGate _gate;
    private readonly IChildStarter _starter;

    public BuildHandlers(Bridge.Bridge bridge, string resourcesDir, ActivityGate? gate = null, IChildStarter? starter = null)
    {
        _bridge = bridge;
        _resourcesDir = resourcesDir;
        _gate = gate ?? new ActivityGate();
        _starter = starter ?? new ChildStarter();
    }

    /// Until the build's process has ended and its last output has been dealt with.
    public bool IsBuilding => _activeBuild is not null;

    // Where the last build works. Known from the start, because the copy alone puts gigabytes there before the first
    // mount, and a scratch folder with a random name is never used, and so never cleared, by a later build.
    private (string MountDir, string SourceDir)? _workFolders;

    /// The work folders of the last build, if it left at least one behind. What a cleanup needs.
    public (string MountDir, string SourceDir)? Leftover
        => _workFolders is { } w && (PathValidationHandlers.IsBuildFolder(w.MountDir) || PathValidationHandlers.IsBuildFolder(w.SourceDir)) ? w : null;

    // The page offers a cleanup when the result of a build says that there is something to clean.
    private JsonObject WithLeftover(JsonObject result)
    {
        if (Leftover is { } left)
            result["leftover"] = new JsonObject { ["mountDir"] = left.MountDir, ["sourceDir"] = left.SourceDir };
        return result;
    }

    // While a build writes the ISO, it has this name (Invoke-Tiny11Oscdimg in src/Tiny11.Worker.psm1).
    private string _partialIso = "";
    private DateTime _buildStarted;

    // Stopping the process skips the deletion of that file. Only one that this build has written: a complete ISO that
    // could not get its name is kept under it too, until the next build writes its own.
    private JsonObject WithPartialIso(JsonObject result)
    {
        try
        {
            if (File.Exists(_partialIso) && File.GetLastWriteTimeUtc(_partialIso) >= _buildStarted) result["partialIso"] = _partialIso;
        }
        catch { /* the word that the build was canceled matters more */ }
        return result;
    }

    public IEnumerable<string> HandledTypes => new[] { "start-build", "cancel-build" };

    internal TimeSpan StopPatience { get; set; } = TimeSpan.FromSeconds(15);

    private const string AlreadyBuilding = "a build is already in progress";

    private int _starting;  // 1 from the start request until its process runs or it is refused
    private IChildProcess? _activeBuild;
    private Task _finishing = Task.CompletedTask;
    // Persisted from start-build so CancelAsync / FinishBuildAsync can dismount
    // the source ISO if the build process was killed mid-preflight (before its
    // own try/finally Dismount-Tiny11Source ran). Ending a process bypasses its finally
    // blocks entirely, so without this catch-all the user is left with a phantom
    // virtual drive until they reboot or manually dismount.
    private string _activeSource = "";
    // The dismount a cancel started. The next build waits for it, or it would dismount that build's source.
    private Task _pendingDismount = Task.CompletedTask;

    /// The window waits for it too, or it would end with the launcher. It never fails.
    internal Task PendingDismount => _pendingDismount;

    // A cancel that failed takes the two flags back, and FinishBuildAsync must not read them in between.
    private readonly object _endLock = new();
    private string? _endUnknown;
    private bool _stopFailed;
    private volatile bool _resultSent;  // the page has the build's own result

    /// A cancel has failed, and the build still runs.
    internal bool StopFailed => _stopFailed && IsBuilding;

    /// Replaced in tests, like the unmount below.
    internal Func<bool> BuildLockExists { get; set; } = () => BuildLock.Exists();
    internal Func<string, Task> Unmount { get; set; } = UnmountAsync;
    private string _isoNote = "";  // for a message to the user, when the last unmount was left out

    // A13 (v1.0.3): optional per-build log writer. Opened in start-build when
    // the Step 1 "Log build output" checkbox is on (logBuildOutput=true in the
    // payload). Gets every marker, and as it came every other line the build
    // prints, stderr included: that is where the scripts' tools report trouble.
    // Closed in FinishBuildAsync. _logLock serializes the writer threads.
    private StreamWriter? _activeLogWriter;
    private readonly object _logLock = new();
    private string? _logPath;  // of the running build's log, when it has one

    // The page shows it with the error. Core names a log of its own.
    private JsonObject WithLogPath(JsonObject error)
    {
        if (_logPath is not null) error["logPath"] ??= _logPath;
        return error;
    }

    /// The tests put a full drive here.
    internal Func<string, FileMode, Stream> OpenLogFile { get; set; } =
        (path, mode) => new FileStream(path, mode, FileAccess.Write, FileShare.Read);

    public async Task<Bridge.BridgeMessage?> HandleAsync(string type, JsonObject? payload)
    {
        if (type == "cancel-build") return await CancelAsync();

        // Taken before the first wait, so a second request cannot get past the check while the first one still prepares.
        if (Interlocked.Exchange(ref _starting, 1) != 0) return Error(AlreadyBuilding);
        try { return await StartAsync(payload); }
        finally { Volatile.Write(ref _starting, 0); }
    }

    private async Task<Bridge.BridgeMessage?> StartAsync(JsonObject? payload)
    {
        // Cleared when the last build's exit has been dealt with, which is later than the exit itself. A build started
        // in between would reset the flags below and receive the old one's "exited with code -1".
        if (_activeBuild is not null) return Error(AlreadyBuilding);

        // PORTED: tiny11maker.ps1:271-278 (legacy `build` worker payload reads).
        // Legacy reads source / imageIndex / scratchDir / outputPath / unmountSource /
        // fastBuild / selections from the JS payload and passes them all to
        // Invoke-Tiny11BuildPipeline. Path C must do the same — the prior scaffold
        // forwarded only Source / OutputIso / Edition and dropped scratchDir,
        // unmountSource, fastBuild, imageIndex on the floor.
        var src = payload?["source"]?.ToString() ?? "";
        var outputIso = payload?["outputIso"]?.ToString() ?? "";
        var scratchDir = payload?["scratchDir"]?.ToString() ?? "";

        // Defense in depth: the UI gates Build ISO on a non-empty output path, but a
        // headless/CLI path or future code change could bypass that. The build scripts
        // ValidateNotNullOrEmpty -OutputIso so pwsh bombs at parameter binding with
        // ParameterArgumentValidationErrorEmptyStringNotAllowed -- surface a friendly
        // error here instead of spawning a doomed subprocess.
        if (string.IsNullOrWhiteSpace(outputIso))
            return Error("Output ISO path is required. Set the Output ISO field on the Build step before clicking Build ISO.");
        if (string.IsNullOrWhiteSpace(src))
            return Error("Source path is required. Choose an ISO or DVD on Step 1 before building.");
        if (PathValidationHandlers.OutputConflict(outputIso, src, scratchDir) is { } conflict)
            return Error(conflict);
        PathValidationHandlers.CreateDefaultOutputFolder(outputIso);

        // Reset per-run flags BEFORE spawning the build process so a prior canceled
        // run's flag state doesn't bleed into this one. Without the reset,
        // _terminalMarkerSeen=true (set by a prior cancel) would persist and
        // FinishBuildAsync would silently skip on a legitimate post-reset crash.
        _terminalMarkerSeen = false;
        _cancelRequested = false;
        _endUnknown = null;
        _stopFailed = false;
        _resultSent = false;
        _activeSource = src;
        var unmountSource = payload?["unmountSource"]?.GetValue<bool>() ?? false;
        var fastBuild = payload?["fastBuild"]?.GetValue<bool>() ?? false;
        var installPostBootCleanup = payload?["installPostBootCleanup"]?.GetValue<bool>() ?? true;
        var coreMode = payload?["coreMode"]?.GetValue<bool>() ?? false;
        _workFolders = PathValidationHandlers.BuildFolders(scratchDir, coreMode);
        _partialIso = outputIso + ".partial";
        _buildStarted = DateTime.UtcNow;
        var enableNet35 = payload?["enableNet35"]?.GetValue<bool>() ?? false;
        // A13 (v1.0.3): Step 1 "Log build output" checkbox + indented "Append to
        // existing log" checkbox. Default is logging ON / append OFF in the UI;
        // we default both to false here so a payload missing the keys (older JS
        // build, malformed message) doesn't surprise-create a log file. JS state
        // always sends both keys.
        var logBuildOutput = payload?["logBuildOutput"]?.GetValue<bool>() ?? false;
        var appendLog = payload?["appendLog"]?.GetValue<bool>() ?? false;

        // JS-side `state.edition` is the integer ImageIndex (set in app.js:527
        // from p.editions[0].index). Treat it as ImageIndex by default; only fall
        // back to -Edition (the human-readable name) if the value isn't numeric.
        var editionRaw = payload?["edition"];
        int imageIndex = 0;
        string editionName = "";
        if (editionRaw is not null)
        {
            if (editionRaw.GetValueKind() == JsonValueKind.Number)
                imageIndex = editionRaw.GetValue<int>();
            else if (int.TryParse(editionRaw.ToString(), out var parsed))
                imageIndex = parsed;
            else
                editionName = editionRaw.ToString();
        }

        string psArgs;
        string? configPath = null;
        if (coreMode)
        {
            psArgs = BuildCoreArgs(_resourcesDir, src, outputIso, scratchDir, imageIndex, editionName, unmountSource, enableNet35, fastBuild, installPostBootCleanup);
        }
        else
        {
            configPath = Path.Combine(_resourcesDir, $"build-config-{Guid.NewGuid():N}.json");
            await File.WriteAllTextAsync(configPath, payload?.ToJsonString() ?? "{}");
            psArgs = BuildStandardArgs(_resourcesDir, configPath, src, outputIso, scratchDir, imageIndex, editionName, unmountSource, fastBuild, installPostBootCleanup);
        }

        await _pendingDismount;
        // Canceled during one of the waits above: the page has its answer, and nothing may start now.
        if (_cancelRequested || !_gate.TryBeginJob())
        {
            TryDelete(configPath);
            return _cancelRequested ? null : Error(ActivityGate.UpdateRunning);
        }

        // A13: open the build log writer BEFORE Process.Start. A failure to open
        // the log file is non-fatal -- we surface a single warning marker on the
        // build-progress stream so the user sees it without aborting the build.
        // Path resolves via BuildLogPathResolver (scratchDir/tiny11build.log,
        // falling back to %TEMP%/tiny11build.log when scratchDir is blank).
        // Defensive: dispose any leaked writer from a prior failed start
        // before opening a fresh one.
        CloseActiveLog(null);
        _logPath = null;
        if (logBuildOutput)
        {
            var logPath = BuildLogPathResolver.Resolve(scratchDir);
            try
            {
                var logDir = Path.GetDirectoryName(logPath);
                if (!string.IsNullOrEmpty(logDir))
                    Directory.CreateDirectory(logDir);
                var mode = appendLog ? FileMode.Append : FileMode.Create;
                _activeLogWriter = new StreamWriter(OpenLogFile(logPath, mode)) { AutoFlush = true };
                _activeLogWriter.WriteLine($"==== tiny11options GUI build started {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====");
                _activeLogWriter.WriteLine($"     source={src}");
                _activeLogWriter.WriteLine($"     output={outputIso}");
                if (!string.IsNullOrWhiteSpace(scratchDir))
                    _activeLogWriter.WriteLine($"     scratch={scratchDir}");
                _activeLogWriter.WriteLine($"     mode={(coreMode ? "Core" : "Standard")}, fastBuild={fastBuild}, postBootCleanup={installPostBootCleanup}, appendLog={appendLog}");
                _logPath = logPath;
            }
            catch (Exception ex)
            {
                // Open, when only the writing failed.
                CloseLogFile(_activeLogWriter);
                _activeLogWriter = null;
                _bridge.SendToJs(new Bridge.BridgeMessage
                {
                    Type = "build-progress",
                    Payload = new JsonObject
                    {
                        ["phase"] = "warning",
                        ["step"] = $"Warning: could not open build log at '{logPath}': {ex.Message} -- build will proceed without logging.",
                        ["percent"] = 0,
                    },
                });
            }
        }

        var psi = new ProcessStartInfo
        {
            FileName = SystemTools.PowerShell,
            Arguments = psArgs,
            WorkingDirectory = _resourcesDir,
        };

        IChildProcess build;
        try
        {
            // The wrapper writes ALL bridge traffic (build-progress, build-complete,
            // build-error) to STDOUT; a single forwarder routes it by `type`.
            // The build ends with the launcher: without a window nobody could
            // follow or cancel it, and the next build would collide with it.
            build = _starter.Start(psi, ForwardJsonLine, line => WriteToLog("[stderr] " + line), endsWithLauncher: true);
        }
        catch
        {
            // The bridge surfaces the exception to JS as handler-error.
            CloseActiveLog(null);
            TryDelete(configPath);
            _gate.EndJob();
            throw;
        }
        _activeBuild = build;
        _finishing = FinishBuildAsync(build, configPath);

        return new Bridge.BridgeMessage { Type = "build-started", Payload = new JsonObject() };
    }

    private async Task<Bridge.BridgeMessage?> CancelAsync()
    {
        // The flags go first: the moment the process dies, FinishBuildAsync would otherwise report "exited with code -1"
        // over the cancel message.
        _terminalMarkerSeen = true;
        _cancelRequested = true;
        var source = _activeSource;

        if (_activeBuild is { } build)
        {
            var stopped = await build.StopAsync(StopPatience);
            lock (_endLock)
            {
                // Unless it ended at the last moment: FinishBuildAsync then keeps quiet, and leaves the answer to us.
                if (!stopped && !build.Finished.IsCompleted)
                {
                    _terminalMarkerSeen = _resultSent;
                    _cancelRequested = false;
                    _stopFailed = true;
                    return Bridge.BridgeMessage.HandlerError("cancel-build", "The build could not be stopped and is still running. Try again, or close tiny11options, which ends it too.");
                }
            }
            // The answer means that the build has ended: the page starts the cleanup on it.
            await _finishing;
            if (_endUnknown is { } reason) return Bridge.BridgeMessage.HandlerError("cancel-build", reason);
        }

        // Stopping the process skips its own `finally`, so a cancel during the copy leaves the source ISO mounted. Not
        // awaited, so that the page hears about the cancel at once; the next build waits for it.
        _pendingDismount = DismountIso(source);
        return new Bridge.BridgeMessage { Type = "build-error", Payload = Canceled() };
    }

    private JsonObject Canceled() => WithPartialIso(WithLeftover(new JsonObject { ["message"] = "Build canceled by user." }));

    private async Task FinishBuildAsync(IChildProcess build, string? configPath)
    {
        int? exitCode = null;
        try
        {
            var exit = await build.Finished;
            exitCode = exit.ExitCode;
            lock (_endLock)
            {
                if (_cancelRequested || _terminalMarkerSeen) return;
            }

            // It ended without saying how, whatever its exit code: a parse error, a module that did not load, a crash.
            // Its own `finally` may not have run either, so the source ISO can still be mounted.
            await DismountSourceIsoIfApplicable();
            var message = string.IsNullOrWhiteSpace(exit.Stderr)
                ? $"Build process exited with code {exit.ExitCode} and no output"
                : exit.Stderr.Trim();
            _bridge.SendToJs(new Bridge.BridgeMessage
            {
                Type = "build-error",
                // After a cancel that took too long, this is its late success.
                Payload = _stopFailed ? Canceled() : WithLogPath(WithLeftover(new JsonObject { ["message"] = message + _isoNote })),
            });
        }
        catch (EndUnknownException ex)
        {
            _endUnknown = ex.Message;
            // First that the cancel failed, or the page would start the cleanup that was to follow it.
            TrySend(Bridge.BridgeMessage.HandlerError("cancel-build", ex.Message));
            TrySend(new Bridge.BridgeMessage { Type = "build-error", Payload = WithLogPath(WithLeftover(new JsonObject { ["message"] = ex.Message })) });
        }
        catch { /* the page is gone; the rest still has to happen */ }
        finally
        {
            CloseActiveLog(exitCode);
            TryDelete(configPath);
            _activeSource = "";
            _activeBuild = null;
            _gate.EndJob();
        }
    }

    private void TrySend(Bridge.BridgeMessage message)
    {
        try { _bridge.SendToJs(message); } catch { /* the page is gone */ }
    }

    // The config holds the user's paths, and nothing reads it after the build.
    private static void TryDelete(string? path)
    {
        try { if (path is not null) File.Delete(path); } catch { /* a leftover does no harm */ }
    }

    // `volatile`: written by the cancel handler on the WebView2 message-pump
    // thread, read by FinishBuildAsync and ForwardJsonLine on pool threads.
    private volatile bool _terminalMarkerSeen;
    private volatile bool _cancelRequested;

    private void ForwardJsonLine(string line)
    {
        try
        {
            JsonObject? node = null;
            try { node = JsonNode.Parse(line) as JsonObject; } catch (System.Text.Json.JsonException) { }
            var t = node?["type"]?.ToString();
            if (t is not ("build-progress" or "build-complete" or "build-error"))
            {
                // Not ours: a tool's own output, or a plain warning. The page cannot show it, but the log must have it.
                if (!string.IsNullOrWhiteSpace(line)) WriteToLog(line);
            }
            else
            {
                if (t is "build-complete" or "build-error") _terminalMarkerSeen = true;
                // Race guard against the d637289-flagged double-emit case: when the
                // wrapper script writes a build-error to stdout milliseconds before
                // our Kill arrives (e.g. the pipeline's own catch fired on a
                // different abort path), the cancel handler has already sent its
                // own "Build canceled by user." build-error. Suppress this
                // stdout-sourced one so JS doesn't receive two back-to-back
                // build-errors. Reviewer marked 🟡 not 🔴 because the later cancel
                // message wins in JS rendering, so the behavior was correct but
                // the cause-of-failure ordering was reversed on screen. Note we
                // still set _terminalMarkerSeen above before this gate -- that
                // protects FinishBuildAsync from firing a spurious
                // post-exit message. build-progress / build-complete are NOT
                // gated: surplus progress is harmless, and build-complete with
                // _cancelRequested=true means the script raced past our Kill and
                // actually finished -- surfacing the success is fine.
                if (t is "build-error" && _cancelRequested) return;
                if (t is not "build-progress") _resultSent = true;
                // A13: tee a human-readable form of the marker to the build log
                // BEFORE the SendToJs dispatch (so a SendToJs exception below
                // doesn't silently drop the log line). Skip when no log is open.
                var payloadForLog = node!["payload"] as JsonObject;
                WriteToLog(BuildLogMessage(t, payloadForLog));
                if (payloadForLog?["mountDir"]?.ToString() is { Length: > 0 } mountDir
                    && payloadForLog["sourceDir"]?.ToString() is { Length: > 0 } sourceDir)
                    _workFolders = (mountDir, sourceDir);
                // DeepClone the payload so the new BridgeMessage owns it cleanly.
                // Without the clone, node["payload"] is still parented under `node`
                // and System.Text.Json throws "node already has a parent" when
                // re-serializing inside Bridge.SendToJs. Throw inside this Task.Run
                // reader is unobserved, which would silently drop the marker.
                var payloadClone = node["payload"]?.DeepClone() as JsonObject;
                // By now the pipeline's own cleanup has run, so what is still there stays there.
                if (t is not "build-progress") payloadClone = WithLeftover(payloadClone ?? new JsonObject());
                if (t is "build-error") payloadClone = WithLogPath(payloadClone!);
                try { _bridge.SendToJs(new Bridge.BridgeMessage { Type = t, Payload = payloadClone }); }
                catch { /* SendToJs must not crash the read loop */ }
            }
        }
        catch { /* a marker of an unexpected shape must not stop the reader */ }
    }

    // A13: render a JSON marker as one log line. build-progress carries
    // {phase, step, percent} plus optional mount-state fields; build-complete
    // carries {outputPath}; build-error carries {message}. Anything else gets
    // a generic "[type] <json>" rendering so we never silently drop content.
    private static string BuildLogMessage(string type, JsonObject? payload)
    {
        if (payload is null) return $"[{type}]";
        switch (type)
        {
            case "build-progress":
                var phase = payload["phase"]?.ToString() ?? "";
                var step = payload["step"]?.ToString() ?? "";
                var pctNode = payload["percent"];
                var pct = pctNode is null ? "" : $" {pctNode}%";
                return string.IsNullOrEmpty(phase) ? step : $"[{phase}]{pct} {step}";
            case "build-complete":
                var outputPath = payload["outputPath"]?.ToString() ?? "(unknown)";
                return $"[build-complete] output={outputPath}";
            case "build-error":
                var message = payload["message"]?.ToString() ?? payload.ToJsonString();
                return $"[build-error] {message}";
            default:
                return $"[{type}] {payload.ToJsonString()}";
        }
    }

    // A13: thread-safe write to the active build log. Silent no-op when no
    // log is open. The lock serializes against CloseActiveLog and against
    // the other stream's reader; the inner try/catch
    // swallows transient write failures (disk full, writer racing dispose)
    // so the read loop / cancel handler never crashes the launcher over a
    // log-side issue.
    private void WriteToLog(string text)
    {
        var writer = _activeLogWriter;
        if (writer is null) return;
        lock (_logLock)
        {
            if (_activeLogWriter is null) return;
            try { _activeLogWriter.WriteLine(text); } catch { /* log-side never fatal */ }
        }
    }

    // A13: write a build-end footer and dispose the writer. Called from
    // FinishBuildAsync (single owner of the lifecycle).
    // Passing exitCode null indicates "ended without a known exit code"
    // (e.g. canceled before Process.Start succeeded).
    private void CloseActiveLog(int? exitCode)
    {
        lock (_logLock)
        {
            var writer = _activeLogWriter;
            if (writer is null) return;
            _activeLogWriter = null;
            try
            {
                string status = _cancelRequested
                    ? "canceled by user"
                    : exitCode is null
                        ? "ended (no exit code captured)"
                        : exitCode == 0
                            ? "completed successfully"
                            : $"failed (exit {exitCode})";
                writer.WriteLine($"==== tiny11options GUI build {status} {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====");
                writer.WriteLine();
            }
            catch { /* disk full: it still has to be closed */ }
            CloseLogFile(writer);
        }
    }

    // On a full drive this fails too, because it first tries to write what is left. The file is closed all the same.
    private static void CloseLogFile(StreamWriter? writer)
    {
        try { writer?.Dispose(); } catch { /* log-side never fatal */ }
    }

    // Extracted for testability: builds the powershell.exe -Arguments string for
    // the standard (non-Core) build path. Callers that need to unit-test routing
    // logic can invoke this via reflection without spawning a real process.
    internal static string BuildStandardArgs(
        string resourcesDir,
        string configPath,
        string src,
        string outputIso,
        string scratchDir,
        int imageIndex,
        string editionName,
        bool unmountSource,
        bool fastBuild,
        bool installPostBootCleanup = true)
    {
        var script = Path.Combine(resourcesDir, "tiny11maker-from-config.ps1");
        var args = new System.Text.StringBuilder("-ExecutionPolicy Bypass -NoProfile -NonInteractive -File ");
        args.Append(ArgQuoting.QuoteIfNeeded(script));
        args.Append(" -ConfigPath ").Append(ArgQuoting.QuoteIfNeeded(configPath));
        args.Append(" -Source ").Append(ArgQuoting.QuoteIfNeeded(src));
        args.Append(" -OutputIso ").Append(ArgQuoting.QuoteIfNeeded(outputIso));
        if (imageIndex > 0) args.Append(" -ImageIndex ").Append(imageIndex);
        if (!string.IsNullOrEmpty(editionName)) args.Append(" -Edition ").Append(ArgQuoting.QuoteIfNeeded(editionName));
        if (!string.IsNullOrEmpty(scratchDir)) args.Append(" -ScratchDir ").Append(ArgQuoting.QuoteIfNeeded(scratchDir));
        if (unmountSource) args.Append(" -UnmountSource");
        if (fastBuild) args.Append(" -FastBuild");
        if (!installPostBootCleanup) args.Append(" -NoPostBootCleanup");
        return args.ToString();
    }

    // Extracted for testability: builds the powershell.exe -Arguments string for
    // the Core build path. No -ConfigPath, no selections — Core has no catalog.
    // -FastBuild is honored (since 2026-05-11): when set, Phase 20 /Compress:max
    // and Phase 22 /Compress:recovery skip, saving ~20-40 min per build at the
    // cost of a larger ISO.
    internal static string BuildCoreArgs(
        string resourcesDir,
        string src,
        string outputIso,
        string scratchDir,
        int imageIndex,
        string editionName,
        bool unmountSource,
        bool enableNet35,
        bool fastBuild,
        bool installPostBootCleanup = true)
    {
        var script = Path.Combine(resourcesDir, "tiny11Coremaker-from-config.ps1");
        var args = new System.Text.StringBuilder("-ExecutionPolicy Bypass -NoProfile -NonInteractive -File ");
        args.Append(ArgQuoting.QuoteIfNeeded(script));
        args.Append(" -Source ").Append(ArgQuoting.QuoteIfNeeded(src));
        args.Append(" -OutputIso ").Append(ArgQuoting.QuoteIfNeeded(outputIso));
        if (imageIndex > 0) args.Append(" -ImageIndex ").Append(imageIndex);
        if (!string.IsNullOrEmpty(editionName)) args.Append(" -Edition ").Append(ArgQuoting.QuoteIfNeeded(editionName));
        if (!string.IsNullOrEmpty(scratchDir)) args.Append(" -ScratchDir ").Append(ArgQuoting.QuoteIfNeeded(scratchDir));
        if (enableNet35) args.Append(" -EnableNet35");
        if (unmountSource) args.Append(" -UnmountSource");
        if (fastBuild) args.Append(" -FastBuild");
        if (!installPostBootCleanup) args.Append(" -NoPostBootCleanup");
        return args.ToString();
    }

    private static Bridge.BridgeMessage Error(string msg)
        => Bridge.BridgeMessage.HandlerError("start-build", msg);

    // Catch-all dismount for the source ISO when a build was killed or crashed
    // before its own try/finally Dismount-Tiny11Source could run. Only acts on
    // .iso file paths -- a bare drive letter source means the user mounted the
    // ISO externally and we have no business unmounting it. Idempotent: if the
    // ISO isn't currently attached, Dismount-DiskImage with SilentlyContinue
    // returns without error. 10s timeout cap so a hung Dismount can't wedge
    // any caller indefinitely.
    //
    // d637289 code-review item: this previously ran synchronously on the
    // WebView2 message-pump thread when invoked from the cancel handler, so
    // a 10s timeout would freeze the UI for up to 10s. Now: the active-source
    // check is synchronous (captures _activeSource into a local), but the
    // shell-out runs on the thread pool via Task.Run. Caller chooses whether
    // to await (background-thread callers like FinishBuildAsync) or
    // fire-and-forget (UI-thread cancel handler).
    //
    // start-build awaits the cancel's dismount (_pendingDismount), so a build
    // started right after a cancel cannot have its own source dismounted.
    private Task DismountSourceIsoIfApplicable() => DismountIso(_activeSource);

    private Task DismountIso(string src)
    {
        _isoNote = "";
        // Pre-checks run sync to avoid spinning up a Task for the common
        // no-op case (no active source / non-.iso).
        //
        // COUPLED CONSTRAINT (d637289 review item): the EndsWith(".iso") filter
        // is correct ONLY because the upstream `Resolve-Tiny11Source` in
        // `src/Tiny11.Iso.psm1` rejects file paths that don't match `*.iso`.
        // If validate-iso is ever loosened to accept `.img` or extension-less
        // files (Windows Setup media on USB is sometimes `.img`), this filter
        // must be updated to match -- otherwise the user's mounted source will
        // stay attached after a build cancel. The paired Pester test in
        // `tests/Tiny11.Iso.Tests.ps1` ("rejects non-.iso file paths like .img")
        // locks in the upstream side; both sides must change together.
        if (string.IsNullOrWhiteSpace(src)) return Task.CompletedTask;
        if (!src.EndsWith(".iso", StringComparison.OrdinalIgnoreCase)) return Task.CompletedTask;
        if (!File.Exists(src)) return Task.CompletedTask;

        // Our own build is gone, so this is somebody else's, and it can be copying from the same ISO. It has to be asked
        // before the page hears of the end: the cleanup it then starts takes the same lock.
        if (BuildLockExists())
        {
            _isoNote = $"\n\nThe source ISO was not unmounted, because another tiny11options build or cleanup is running on this PC: '{src}'.";
            return Task.CompletedTask;
        }
        return Unmount(src);
    }

    private static Task UnmountAsync(string iso) => Task.Run(() =>
        {
            try
            {
                using var p = WindowsPowerShell.Start(DismountStartInfo(iso));
                if (p is null) return;
                if (!p.WaitForExit(10_000))
                {
                    try { p.Kill(entireProcessTree: true); } catch { }
                }
            }
            catch
            {
                // Never crash on dismount failure -- leaving the ISO mounted is
                // worse UX but recoverable; throwing here would surface as an
                // unobserved Task exception (or block the caller if awaited).
            }
        });

    // The path goes in through the environment, never into the command text: PowerShell also reads the typographic quotes
    // as quotes, so a file name could end the string and run as administrator. -ErrorAction SilentlyContinue makes the
    // not-currently-attached case a no-op.
    internal static ProcessStartInfo DismountStartInfo(string iso)
    {
        const string command = "Dismount-DiskImage -ImagePath $env:TINY11_ISO -ErrorAction SilentlyContinue | Out-Null";
        var psi = new ProcessStartInfo
        {
            FileName = SystemTools.PowerShell,
            Arguments = $"-NoProfile -NonInteractive -Command {ArgQuoting.QuoteIfNeeded(command)}",
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.Environment["TINY11_ISO"] = iso;
        return psi;
    }
}
