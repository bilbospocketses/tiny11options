using System;
using System.IO;
using System.Text;
using System.Threading;
using Tiny11Options.Launcher.Extraction;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Subprocess;
using Tiny11Options.Launcher.Interop;

namespace Tiny11Options.Launcher.Headless;

internal static class HeadlessRunner
{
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

            string scripts;
            try
            {
                // Shared with the wizard and with other runs, so it is not deleted afterwards.
                scripts = ProtectedResources.ExtractScripts();
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[tiny11options] Failed to extract runtime resources: {ex.Message}");
                return 10;
            }

            var ps1Path = Path.Combine(scripts, "tiny11maker.ps1");
            var build = ResolveArguments(parsed.Remaining, Environment.CurrentDirectory);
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
                    return 13;
                }
            }

            try
            {
                var exitCode = HeadlessBuild.RunChild(SystemTools.PowerShell, argLine, scripts, Console.Out, Console.Error, logWriter, cancel.Token);
                if (exitCode == HeadlessBuild.CanceledExitCode && cancel.IsCancellationRequested)
                    HeadlessBuild.CleanUpAfterCancel(SystemTools.PowerShell, scripts, build, Console.Out, Console.Error, logWriter);
                logWriter?.WriteLine($"==== tiny11options headless build finished (exit {exitCode}) {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====");
                return exitCode;
            }
            catch (System.ComponentModel.Win32Exception ex)
            {
                Console.Error.WriteLine($"[tiny11options] Windows PowerShell could not be started ({SystemTools.PowerShell}): {ex.Message}");
                return 11;
            }
            finally
            {
                logWriter?.Dispose();
            }
        }
        finally
        {
            Console.CancelKeyPress -= onCancel;
            ConsoleAttach.Detach();
        }
    }

    /// The arguments for the script, with the same default places as the wizard.
    internal static HeadlessScriptArgs ResolveArguments(string[] args, string callerDirectory) =>
        HeadlessPaths.Resolve(args, callerDirectory, AutoScratchPath.Generate(), AutoScratchPath.DefaultOutputIso());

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
}
