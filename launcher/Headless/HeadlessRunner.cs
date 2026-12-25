using System;
using System.IO;
using System.Text;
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
        // Ctrl+C reaches only this process: the build has a hidden console of its own.
        using var ctrlC = new CtrlC();
        ConsoleCancelEventHandler onCancel = (_, e) =>
        {
            e.Cancel = true;    // this process stays, to end the build and clean up
            ctrlC.Press();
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
            TextWriter? logWriter = null;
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
                    // After a second Ctrl+C the last line is written while others can still come in.
                    logWriter = TextWriter.Synchronized(new StreamWriter(stream) { AutoFlush = true });
                    logWriter.WriteLine($"==== tiny11options headless build started {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====");
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine($"[tiny11options] Failed to open log file '{parsed.LogPath}': {ex.Message}");
                    CloseLog(logWriter);
                    return 13;
                }
            }

            return Build(SystemTools.PowerShell, argLine, scripts, build, Console.Out, Console.Error, logWriter, ctrlC);
        }
        catch (Exception ex)
        {
            return Unexpected(ex, Console.Error, null);
        }
        finally
        {
            Console.CancelKeyPress -= onCancel;
            ConsoleAttach.Detach();
        }
    }

    /// Runs the build, and after a cancel the cleanup. Closes the log.
    internal static int Build(string powerShell, string argLine, string scripts, HeadlessScriptArgs build,
        TextWriter output, TextWriter error, TextWriter? log, CtrlC ctrlC, IChildStarter? starter = null)
    {
        string? lastLine = null;
        try
        {
            var exitCode = HeadlessBuild.RunChild(powerShell, argLine, scripts, output, error, log, ctrlC.Cancel, ctrlC.Leave, starter);
            if (exitCode == HeadlessBuild.CanceledExitCode && ctrlC.Cancel.IsCancellationRequested)
                HeadlessBuild.CleanUpAfterCancel(powerShell, scripts, build, output, error, log, ctrlC.Leave, starter);
            lastLine = $"==== tiny11options headless build finished (exit {exitCode}) {DateTime.Now:yyyy-MM-dd HH:mm:ss} ====";
            return exitCode;
        }
        catch (System.ComponentModel.Win32Exception ex)
        {
            error.WriteLine($"[tiny11options] Windows PowerShell could not be started ({powerShell}): {ex.Message}");
            return 11;
        }
        catch (Exception ex)
        {
            return Unexpected(ex, error, log);
        }
        finally
        {
            CloseLog(log, lastLine);
        }
    }

    // For what no other exit code stands for. Without a console, or with a full log drive, the
    // exit code is all that is left, so nothing here may cost it.
    private static int Unexpected(Exception ex, TextWriter error, TextWriter? log)
    {
        try { error.WriteLine($"[tiny11options] Unexpected error: {ex.Message}"); } catch { /* no usable console */ }
        try { log?.WriteLine($"[tiny11options] Unexpected error: {ex}"); } catch { /* disk full */ }
        return 1;
    }

    // On a full drive the last line fails, and closing the log fails once more, because that
    // tries to write what is left. Neither may cost the exit code.
    private static void CloseLog(TextWriter? log, string? lastLine = null)
    {
        try { if (lastLine is not null) log?.WriteLine(lastLine); } catch { /* it is only the log */ }
        try { log?.Dispose(); } catch { /* it is only the log */ }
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
