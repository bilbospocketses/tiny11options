using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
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

    // Returns the child's exit code, or CanceledExitCode after a cancel, when the child and
    // everything it started is gone.
    //
    // Both streams are always read here: without redirection the child writes to a hidden
    // console of its own and the user sees nothing, and a stream that nobody reads blocks
    // the child once the pipe is full.
    public static int RunChild(string powerShell, string arguments, string workingDirectory,
        TextWriter output, TextWriter error, TextWriter? log, CancellationToken cancel,
        Action<ProcessStartInfo>? configure = null)
    {
        var psi = new ProcessStartInfo
        {
            FileName = powerShell,
            Arguments = arguments,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            // tiny11maker.ps1 switches to UTF-8 when it sees the variable.
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            CreateNoWindow = true,
            WorkingDirectory = workingDirectory,
        };
        psi.Environment["TINY11OPTIONS_UTF8"] = "1";
        configure?.Invoke(psi);

        using var child = WindowsPowerShell.Start(psi) ?? throw new InvalidOperationException("Process.Start returned null");
        var writeLock = new object();
        var readers = Task.WhenAll(
            CopyLines(child.StandardOutput, output, log, writeLock),
            CopyLines(child.StandardError, error, log, writeLock));

        try
        {
            child.WaitForExitAsync(cancel).GetAwaiter().GetResult();
        }
        catch (OperationCanceledException)
        {
            // The whole tree: DISM and robocopy go on by themselves when only PowerShell ends.
            try { child.Kill(entireProcessTree: true); }
            catch (Exception ex) when (ex is InvalidOperationException or AggregateException or System.ComponentModel.Win32Exception)
            {
                // It, or a part of it, was already ending.
            }
            child.WaitForExit();
            return CanceledExitCode;
        }

        // What is still in the pipes. Bounded, because a program the build left running could
        // hold them open.
        readers.Wait(TimeSpan.FromSeconds(10));
        return child.ExitCode;
    }

    private static Task CopyLines(StreamReader source, TextWriter console, TextWriter? log, object writeLock) => Task.Run(async () =>
    {
        try
        {
            while (await source.ReadLineAsync() is { } line)
            {
                // Lines of the two streams must not mix. A console or a log that cannot be
                // written to must not stop the reading.
                lock (writeLock)
                {
                    try { console.WriteLine(line); } catch { /* no usable console */ }
                    try { log?.WriteLine(line); } catch { /* disk full, or already closed */ }
                }
            }
        }
        catch { /* the pipe is gone */ }
    });

    // After a cancel: the same script the UI runs, on what the build left in its scratch
    // folder, and the source ISO, which the build would have dismounted itself.
    public static void CleanUpAfterCancel(string powerShell, string scriptDirectory, HeadlessScriptArgs build,
        TextWriter output, TextWriter error, TextWriter? log)
    {
        void Say(string text)
        {
            try { output.WriteLine(text); } catch { /* no usable console */ }
            try { log?.WriteLine(text); } catch { /* log-side never fatal */ }
        }

        Say("Build canceled.");
        if (CleanupArguments(scriptDirectory, build.ScratchDir) is { } cleanup)
        {
            Say("Cleaning up. This can take a few minutes; Ctrl+C has no effect until it is done.");
            // The script writes one JSON object per line, for the UI.
            using var lines = new CleanupLines(Say);
            RunChild(powerShell, cleanup, scriptDirectory, lines, error, null, CancellationToken.None);
        }
        if (IsIsoFile(build.Source))
        {
            // The path goes in a variable and not into the command, where a quote in it would
            // end the string.
            RunChild(powerShell,
                "-NoProfile -NonInteractive -Command \"Dismount-DiskImage -ImagePath $env:TINY11_ISO -ErrorAction SilentlyContinue | Out-Null\"",
                scriptDirectory, TextWriter.Null, TextWriter.Null, null, CancellationToken.None,
                psi => psi.Environment["TINY11_ISO"] = build.Source);
        }
    }

    // Null when the build was canceled before it created anything.
    internal static string? CleanupArguments(string scriptDirectory, string scratchDir)
    {
        var mount = Path.Combine(scratchDir, MountFolder);
        var source = Path.Combine(scratchDir, SourceFolder);
        if (!Directory.Exists(mount) && !Directory.Exists(source)) return null;
        return "-ExecutionPolicy Bypass -NoProfile -File " + ArgQuoting.QuoteIfNeeded(Path.Combine(scriptDirectory, "tiny11-cancel-cleanup.ps1"))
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

    private sealed class CleanupLines(Action<string> say) : StringWriter
    {
        public override void WriteLine(string? value) => say(DescribeCleanupLine(value ?? ""));
    }
}
