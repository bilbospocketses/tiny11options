using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;

namespace Tiny11Options.Launcher.Extraction;

/// Puts the launcher's embedded files on disk, where PowerShell and WebView2 can use them:
/// %ProgramData%\tiny11options\{resources,ui}\<version>. See ProtectedFolder for why there. The folders are shared by all
/// launchers of a version, windowed and headless, and stay between runs, so nobody deletes them after use.
internal static class ProtectedResources
{
    private const string InUse = ".in-use";

    // Open for as long as this launcher runs.
    private static readonly List<FileStream> Holds = new();

    /// Returns the folder that holds tiny11maker.ps1, the other scripts, src\ and catalog\.
    public static string ExtractScripts() => Extract("resources", ResourceFiles.Scripts());

    /// Returns the folder that holds index.html.
    public static string ExtractPage() => Extract("ui", ResourceFiles.Page());

    private static string Extract(string kind, IReadOnlyDictionary<string, byte[]> files)
    {
        var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "tiny11options");
        var version = typeof(ProtectedResources).Assembly.GetName().Version?.ToString() ?? "dev";

        using var mutex = new Mutex(false, @"Global\tiny11options-extract");
        // Only to keep two launchers that start together out of each other's way. Going on without it is safe, because
        // every file is replaced as a whole, so whoever holds it for long does not stop the launcher.
        bool owned;
        try { owned = mutex.WaitOne(TimeSpan.FromSeconds(30)); }
        catch (AbandonedMutexException) { owned = true; }
        try
        {
            ProtectedFolder.Ensure(root);
            var folder = Path.Combine(root, kind, version);
            ResourceFiles.Sync(folder, files);
            Holds.Add(Hold(folder));
            RemoveOthers(folder);
            return folder;
        }
        finally
        {
            if (owned) mutex.ReleaseMutex();
        }
    }

    internal static FileStream Hold(string folder)
        => new(Path.Combine(folder, InUse), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite);

    /// Deletes the folders of other versions, except where a launcher of that version is running: Windows does not let
    /// go of the file it holds open.
    internal static void RemoveOthers(string current)
    {
        foreach (var other in Directory.GetDirectories(Path.GetDirectoryName(current)!))
        {
            if (string.Equals(other, current, StringComparison.OrdinalIgnoreCase)) continue;
            try
            {
                File.Delete(Path.Combine(other, InUse));
                Directory.Delete(other, recursive: true);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { /* in use; the next start tries again */ }
        }
    }
}
