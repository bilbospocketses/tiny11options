using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Threading;
using Tiny11Options.Launcher.Subprocess;

namespace Tiny11Options.Launcher.Headless;

// Runs the build script as a child, shows what it writes, and ends it on Ctrl+C.
internal static class HeadlessBuild
{
    // Next to the launcher's own codes, 10 to 13.
    public const int CanceledExitCode = 14;

    // The two folders of a Standard build, see Invoke-Tiny11BuildPipeline.
    private const string SourceFolder = "tiny11";
    private const string MountFolder = "scratchdir";

    private static readonly TimeSpan StopRound = TimeSpan.FromSeconds(5);

    // Returns the child's exit code, or CanceledExitCode after a cancel: when the child and
    // everything it started is gone, or earlier when the user presses Ctrl+C again (`leave`).
    // Throws EndUnknownException when nobody can tell whether it is gone.
    //
    // The build ends with the launcher, also when the terminal is closed. Nobody could follow or
    // cancel it any more, and the next build would collide with it.
    public static int RunChild(string powerShell, string arguments, string workingDirectory,
        TextWriter output, TextWriter error, TextWriter? log, CancellationToken cancel,
        CancellationToken leave = default, IChildStarter? starter = null)
    {
        var show = new Lines(output, error, log);
        var child = Start(starter, powerShell, arguments, workingDirectory, show.Say, show.SayError, endsWithLauncher: true);
        try
        {
            return child.Finished.WaitAsync(cancel).GetAwaiter().GetResult().ExitCode;
        }
        catch (OperationCanceledException)
        {
            show.Say("Canceling the build, and waiting until everything it started has ended. Press Ctrl+C again, or close this terminal, to leave at once, without cleaning up.");
            try
            {
                while (!leave.IsCancellationRequested && !child.Finished.IsCompleted && !child.StopAsync(StopRound).WaitAsync(leave).GetAwaiter().GetResult()) { }
                child.Finished.WaitAsync(leave).GetAwaiter().GetResult();   // its last lines
            }
            catch (OperationCanceledException) { /* CleanUpAfterCancel says what is left */ }
            return CanceledExitCode;
        }
    }

    // The child writes to a hidden console of its own, so what it says has to be read and shown.
    private static IChildProcess Start(IChildStarter? starter, string powerShell, string arguments, string workingDirectory,
        Action<string> onOutput, Action<string> onError, bool endsWithLauncher, string? iso = null)
    {
        var psi = new ProcessStartInfo
        {
            FileName = powerShell,
            Arguments = arguments,
            // tiny11maker.ps1 switches to UTF-8 when it sees the variable.
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            WorkingDirectory = workingDirectory,
        };
        psi.Environment["TINY11OPTIONS_UTF8"] = "1";
        if (iso is not null) psi.Environment["TINY11_ISO"] = iso;
        return (starter ?? new ChildStarter()).Start(psi, onOutput, onError, endsWithLauncher);
    }

    // Lines of the two streams must not mix. A console or a log that cannot be written to must
    // not stop anything.
    private sealed class Lines(TextWriter output, TextWriter error, TextWriter? log)
    {
        private readonly object _lock = new();

        public void Say(string line) => Write(output, line);
        public void SayError(string line) => Write(error, line);

        private void Write(TextWriter console, string line)
        {
            lock (_lock)
            {
                try { console.WriteLine(line); } catch { /* no usable console */ }
                try { log?.WriteLine(line); } catch { /* disk full, or already closed */ }
            }
        }
    }

    // After a cancel: the same script the UI runs, on what the build left in its scratch
    // folder, and the source ISO, which the build would have dismounted itself.
    //
    // Neither has a time limit, because nothing here tells slow from stuck. The way out is Ctrl+C
    // again (`leave`), or closing the terminal: with Start-Process -Wait, the shell may take the
    // second Ctrl+C for itself. What has been started then goes on by itself: a cleanup cut off
    // in the middle leaves more behind than one that nobody watches.
    public static void CleanUpAfterCancel(string powerShell, string scriptDirectory, HeadlessScriptArgs build,
        TextWriter output, TextWriter error, TextWriter? log, CancellationToken leave = default, IChildStarter? starter = null,
        Func<bool>? buildLockExists = null, string? endUnknown = null)
    {
        var show = new Lines(output, error, log);
        var iso = IsIsoFile(build.Source) ? build.Source : null;
        var isoLeft = iso is null ? "" : $" The source ISO may still be mounted: '{iso}'.";
        var foldersLeft = $"Work folders may still be in '{build.ScratchDir}'.";

        if (leave.IsCancellationRequested)
        {
            show.Say($"Left at once, without cleaning up. Windows ends what is still running of the build. {foldersLeft}{isoLeft}");
            return;
        }
        show.Say("Build canceled.");
        if (endUnknown is not null)
        {
            show.SayError($"{endUnknown} So nothing was cleaned up. {foldersLeft}{isoLeft}");
            return;
        }
        if (CleanupArguments(scriptDirectory, build.ScratchDir) is { } arguments)
        {
            show.Say("Cleaning up. This can take a few minutes. Press Ctrl+C again, or close this terminal, to leave at once; the cleanup then goes on by itself, without showing anything.");
            try
            {
                // The script writes one JSON object per line, for the UI.
                var cleanup = Start(starter, powerShell, arguments, scriptDirectory, line => show.Say(DescribeCleanupLine(line)), show.SayError, endsWithLauncher: false);
                if (WaitFor(cleanup, leave) is not { } exit)
                {
                    show.Say($"Left at once. The cleanup of '{build.ScratchDir}' goes on by itself.{isoLeft}");
                    return;
                }
                if (exit.ExitCode != 0)
                    show.SayError($"[cleanup] ERROR: The cleanup failed (exit code {exit.ExitCode}). {foldersLeft}");
            }
            catch (Exception ex) when (IsStartFailure(ex))
            {
                show.SayError($"[cleanup] ERROR: The cleanup could not be started: {ex.Message} {foldersLeft}");
            }
        }
        if (iso is null) return;
        // Our build and our cleanup are gone, so this is somebody else's, and it can be copying from the same ISO.
        if ((buildLockExists ?? (() => BuildLock.Exists()))())
        {
            show.Say($"The source ISO was not unmounted, because another tiny11options build or cleanup is running on this PC: '{iso}'.");
            return;
        }
        show.Say("Unmounting the source ISO. Press Ctrl+C again, or close this terminal, to leave at once; the unmount then goes on by itself.");
        try
        {
            // The path goes in a variable and not into the command, where a quote in it would
            // end the string.
            var unmount = Start(starter, powerShell,
                "-NoProfile -NonInteractive -Command \"Dismount-DiskImage -ImagePath $env:TINY11_ISO -ErrorAction SilentlyContinue | Out-Null\"",
                scriptDirectory, _ => { }, _ => { }, endsWithLauncher: false, iso);
            if (WaitFor(unmount, leave) is null) show.Say($"Left at once.{isoLeft}");
        }
        catch (Exception ex) when (IsStartFailure(ex))
        {
            show.SayError($"The unmount could not be started: {ex.Message}{isoLeft}");
        }
    }

    private static bool IsStartFailure(Exception ex) => ex is System.ComponentModel.Win32Exception or InvalidOperationException;

    // Null when the user did not wait for the end.
    private static ChildExit? WaitFor(IChildProcess child, CancellationToken leave)
    {
        try { return child.Finished.WaitAsync(leave).GetAwaiter().GetResult(); }
        catch (OperationCanceledException) { return null; }
    }

    // Null when the build was canceled before it created anything.
    internal static string? CleanupArguments(string scriptDirectory, string scratchDir)
    {
        var mount = Path.Combine(scratchDir, MountFolder);
        var source = Path.Combine(scratchDir, SourceFolder);
        if (!Directory.Exists(mount) && !Directory.Exists(source)) return null;
        return "-ExecutionPolicy Bypass -NoProfile -NonInteractive -File " + ArgQuoting.QuoteIfNeeded(Path.Combine(scriptDirectory, "tiny11-cancel-cleanup.ps1"))
            + " -MountDir " + ArgQuoting.QuoteIfNeeded(mount)
            + " -SourceDir " + ArgQuoting.QuoteIfNeeded(source);
    }

    // A drive letter is not ours to dismount.
    internal static bool IsIsoFile(string? source) => source?.EndsWith(".iso", StringComparison.OrdinalIgnoreCase) == true;

    internal static string DescribeCleanupLine(string line)
    {
        try
        {
            using var json = JsonDocument.Parse(line);
            var payload = json.RootElement.GetProperty("payload");
            var text = payload.TryGetProperty("message", out var message) ? message.GetString() : payload.GetProperty("step").GetString();
            var failed = json.RootElement.GetProperty("type").GetString() == "cleanup-error";
            return "[cleanup] " + (failed ? "ERROR: " : "") + text;
        }
        catch (Exception ex) when (ex is JsonException or System.Collections.Generic.KeyNotFoundException or InvalidOperationException)
        {
            return "[cleanup] " + line;
        }
    }
}
