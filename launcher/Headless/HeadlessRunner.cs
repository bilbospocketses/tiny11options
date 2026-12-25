using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Subprocess;
using Tiny11Options.Launcher.Interop;

namespace Tiny11Options.Launcher.Headless;

internal static class HeadlessRunner
{
    private const string PowerShell = "powershell.exe";

    // Resources the headless wrapper needs at runtime alongside tiny11maker.ps1.
    // catalog/** entries are added dynamically from the assembly manifest.
    private static readonly string[] StaticResources = new[]
    {
        "tiny11maker.ps1",
        "tiny11-cancel-cleanup.ps1",
        "autounattend.template.xml",
        "src/Tiny11.Iso.psm1",
        "src/Tiny11.Worker.psm1",
        "src/Tiny11.Catalog.psm1",
        "src/Tiny11.Hives.psm1",
        "src/Tiny11.Selections.psm1",
        "src/Tiny11.Autounattend.psm1",
        "src/Tiny11.Actions.psm1",
        "src/Tiny11.Actions.Registry.psm1",
        "src/Tiny11.Actions.Filesystem.psm1",
        "src/Tiny11.Actions.ProvisionedAppx.psm1",
        "src/Tiny11.Actions.ScheduledTask.psm1",
        "src/Tiny11.PostBoot.psm1",
        "src/Tiny11.Wim.psm1",
    };

    public static int Run(string[] args)
    {
        ConsoleAttach.AttachToParent();
        // Ctrl+C reaches only this process: the build has a hidden console of its own. Without
        // this it would go on by itself, with administrator rights and nobody watching.
        using var cancel = new CancellationTokenSource();
        ConsoleCancelEventHandler onCancel = (_, e) =>
        {
            e.Cancel = true;    // this process stays, to end the build and clean up
            cancel.Cancel();
        };
        Console.CancelKeyPress += onCancel;
        try
        {
            // A13 (v1.0.3): pull --log <path> and --append out of the arg array
            // before forwarding the remainder to tiny11maker.ps1. Headless logging
            // is opt-in -- no --log, no log file (unlike the GUI where the Step 1
            // "Log build output" checkbox is on by default).
            var parsed = HeadlessArgs.Extract(args);
            if (parsed.Error != null)
            {
                Console.Error.WriteLine(parsed.Error);
                return 12;
            }

            string tempDir;
            try
            {
                tempDir = ResolveExtractionDir();
                EmbeddedResources.ExtractTo(tempDir, AllResources());
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[tiny11options] Failed to extract runtime resources: {ex.Message}");
                return 10;
            }

            var ps1Path = Path.Combine(tempDir, "tiny11maker.ps1");
            // The script runs in, and next to, tempDir, which is deleted below. See HeadlessPaths.
            var defaultScratch = AutoScratchPath.Generate();
            var defaultOutput = Path.Combine(Path.GetDirectoryName(defaultScratch)!, "tiny11.iso");
            var build = HeadlessPaths.Resolve(parsed.Remaining, Environment.CurrentDirectory, defaultScratch, defaultOutput);
            var argLine = BuildPwshArgLine(ps1Path, build.Args);

            // A13: open the log writer BEFORE Process.Start so we can fail-fast
            // with exit 13 if the path is unwritable, rather than starting a
            // multi-minute build that has nowhere to log to. Path is resolved
            // against Environment.CurrentDirectory before WorkingDirectory swap
            // (Path.GetFullPath uses CurrentDirectory implicitly).
            StreamWriter? logWriter = null;
            if (parsed.LogPath != null)
            {
                string resolvedLogPath;
                try
                {
                    resolvedLogPath = Path.GetFullPath(parsed.LogPath);
                    var dir = Path.GetDirectoryName(resolvedLogPath);
                    if (!string.IsNullOrEmpty(dir))
                        Directory.CreateDirectory(dir);
                    var mode = parsed.Append ? FileMode.Append : FileMode.Create;
                    var stream = new FileStream(resolvedLogPath, mode, FileAccess.Write, FileShare.Read);
                    logWriter = new StreamWriter(stream) { AutoFlush = true };
                    logWriter.WriteLine($"==== tiny11options headless build started {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====");
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine($"[tiny11options] Failed to open log file '{parsed.LogPath}': {ex.Message}");
                    logWriter?.Dispose();
                    TryCleanup(tempDir);
                    return 13;
                }
            }

            try
            {
                var exitCode = HeadlessBuild.RunChild(PowerShell, argLine, tempDir, Console.Out, Console.Error, logWriter, cancel.Token);
                if (exitCode == HeadlessBuild.CanceledExitCode && cancel.IsCancellationRequested)
                    HeadlessBuild.CleanUpAfterCancel(PowerShell, tempDir, build, Console.Out, Console.Error, logWriter);
                logWriter?.WriteLine($"==== tiny11options headless build finished (exit {exitCode}) {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====");
                return exitCode;
            }
            catch (System.ComponentModel.Win32Exception)
            {
                Console.Error.WriteLine(
                    "[tiny11options] powershell.exe is required but was not found on PATH. " +
                    "Install Windows PowerShell 5.1 (built into Windows) or PowerShell 7+.");
                return 11;
            }
            finally
            {
                logWriter?.Dispose();
                TryCleanup(tempDir);
            }
        }
        finally
        {
            Console.CancelKeyPress -= onCancel;
            ConsoleAttach.Detach();
        }
    }

    public static string BuildPwshArgLine(string ps1Path, string[] userArgs)
    {
        var sb = new StringBuilder();
        sb.Append("-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File ");
        sb.Append(ArgQuoting.QuoteIfNeeded(ps1Path));
        foreach (var a in userArgs)
        {
            sb.Append(' ');
            sb.Append(ArgQuoting.QuoteIfNeeded(a));
        }
        return sb.ToString();
    }

    private static string ResolveExtractionDir()
    {
        var tempPath = Path.Combine(Path.GetTempPath(), $"tiny11options-{Environment.ProcessId}");
        try
        {
            Directory.CreateDirectory(tempPath);
            var probe = Path.Combine(tempPath, ".write-probe");
            File.WriteAllText(probe, "");
            File.Delete(probe);
            return tempPath;
        }
        catch
        {
            // %TEMP% non-writable - fall back to %LOCALAPPDATA%
            var fallback = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "tiny11options", "runtime", $"{Environment.ProcessId}");
            Directory.CreateDirectory(fallback);
            return fallback;
        }
    }

    private static void TryCleanup(string dir)
    {
        try { if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true); }
        catch { /* non-fatal: %TEMP% reaped at reboot */ }
    }

    internal static IEnumerable<string> AllResources()
    {
        foreach (var r in StaticResources) yield return r;

        var asm = typeof(HeadlessRunner).Assembly;
        foreach (var name in asm.GetManifestResourceNames()
                                 .Where(n => n.StartsWith("catalog/", StringComparison.OrdinalIgnoreCase)))
        {
            yield return name;
        }
    }
}
