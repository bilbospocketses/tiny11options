using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Bridge;

namespace Tiny11Options.Launcher.Gui.Handlers;

public class PathValidationHandlers : IBridgeHandler
{
    public IEnumerable<string> HandledTypes => new[] { "validate-scratch", "validate-output" };

    public async Task<BridgeMessage?> HandleAsync(string type, JsonObject? payload)
    {
        var path = payload?["path"]?.ToString() ?? "";

        BridgeMessage response;

        if (type == "validate-scratch")
        {
            // Off the window's thread: a network share that is offline can take a long time to say so.
            var (valid, message) = await Task.Run(() => ValidateScratchPath(path));
            response = new BridgeMessage
            {
                Type = "validated-scratch",
                Payload = new JsonObject
                {
                    ["path"]    = path,
                    ["valid"]   = valid,
                    ["message"] = message,
                },
            };
        }
        else // validate-output
        {
            var (valid, message, exists) = await Task.Run(() =>
            {
                var result = ValidateOutputPath(path);
                return (result.Valid, result.Message, result.Valid && File.Exists(path.Trim()));
            });
            response = new BridgeMessage
            {
                Type = "validated-output",
                Payload = new JsonObject
                {
                    ["path"]    = path,
                    ["valid"]   = valid,
                    ["message"] = message,
                    ["exists"]  = exists,
                },
            };
        }

        return response;
    }

    // The folders a build makes for itself in the scratch folder, and deletes: tiny11 and scratchdir in Standard mode,
    // source and mount in Core mode. A build puts a marker file beside each one it makes, so without the marker the
    // folder is the user's. Same rule as Assert-Tiny11WorkDir in src/Tiny11.Wim.psm1.
    private static readonly string[] WorkFolders = { "tiny11", "scratchdir", "source", "mount" };

    /// The two that a build in this mode uses, or null when the script picks the scratch folder itself.
    internal static (string MountDir, string SourceDir)? BuildFolders(string scratchDir, bool coreMode)
    {
        if (string.IsNullOrWhiteSpace(scratchDir)) return null;
        var scratch = scratchDir.Trim();
        return coreMode
            ? (Path.Combine(scratch, "mount"), Path.Combine(scratch, "source"))
            : (Path.Combine(scratch, "scratchdir"), Path.Combine(scratch, "tiny11"));
    }

    private static bool HasMarker(string workFolder) => File.Exists(workFolder + ".tiny11");

    /// A folder that a build made and that is still there. The cleanup script deletes no other.
    internal static bool IsBuildFolder(string workFolder) => HasMarker(workFolder) && Directory.Exists(workFolder);

    private static bool IsSomeoneElses(string workFolder)
    {
        if (HasMarker(workFolder)) return false;
        return File.Exists(workFolder) || (Directory.Exists(workFolder) && Directory.EnumerateFileSystemEntries(workFolder).Any());
    }

    /// Why the build must not read or write its ISO there, or null.
    internal static string? OutputConflict(string outputIso, string source, string scratchDir)
    {
        var output = Path.GetFullPath(outputIso.Trim());
        // Null for a drive letter.
        var iso = source.EndsWith(".iso", StringComparison.OrdinalIgnoreCase) ? Path.GetFullPath(source) : null;
        if (string.Equals(output, iso, StringComparison.OrdinalIgnoreCase))
            return $"The output ISO '{output}' is the source ISO '{iso}', which the build would overwrite. Choose another name for the output ISO.";
        if (string.IsNullOrWhiteSpace(scratchDir)) return null;
        foreach (var name in WorkFolders)
        {
            var folder = Path.GetFullPath(Path.Combine(scratchDir.Trim(), name));
            if (iso?.StartsWith(folder + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) == true)
                return $"The source ISO '{iso}' is inside '{folder}', a folder the build deletes. Move the ISO to another folder, or choose another scratch folder.";
            if (string.Equals(Path.TrimEndingDirectorySeparator(output), folder, StringComparison.OrdinalIgnoreCase))
                return $"The output path is {folder}, a folder that the build deletes. Choose another folder and add a file name, such as tiny11.iso.";
            if (output.StartsWith(folder + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                return $"The output ISO is inside {folder}, a folder that the build deletes. Choose another folder for the output ISO.";
        }
        return null;
    }

    // The prefilled paths lie in folders that only the first build creates. A path in one of them is fine while it is
    // missing; any other missing folder is more likely a typing error.
    private static bool IsDefaultFolder(string folder, string? defaultFolder)
    {
        var defaults = defaultFolder is null
            ? new[] { AutoScratchPath.DefaultScratchParent(), AutoScratchPath.DefaultOutputFolder() }
            : new[] { defaultFolder };
        return defaults.Any(d => string.Equals(Path.GetFullPath(folder), Path.GetFullPath(d), StringComparison.OrdinalIgnoreCase));
    }

    // Neither pipeline creates the folder of the output ISO, only that of the scratch directory.
    internal static void CreateDefaultOutputFolder(string outputIso, string? defaultFolder = null)
    {
        var parent = Path.GetDirectoryName(outputIso);
        if (!string.IsNullOrEmpty(parent) && IsDefaultFolder(parent, defaultFolder)) Directory.CreateDirectory(parent);
    }

    private static string? NearestExisting(string? folder)
    {
        while (!string.IsNullOrEmpty(folder) && !Directory.Exists(folder)) folder = Path.GetDirectoryName(folder);
        return folder;
    }

    internal static (bool Valid, string Message) ValidateScratchPath(string path, string? defaultFolder = null)
    {
        path = (path ?? "").Trim();
        if (string.IsNullOrEmpty(path)) return (false, "Scratch directory is required.");
        path = Path.TrimEndingDirectorySeparator(path);
        if (!LooksLikeWindowsPath(path)) return (false, "Not a valid Windows path format (expected drive-letter path like C:\\path or UNC \\\\server\\share).");

        try
        {
            // Parent-dir-exists check. Path.GetDirectoryName returns null for root paths
            // like "C:\\" -- that's fine, no parent to check.
            var parent = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(parent) && !Directory.Exists(parent))
            {
                if (!IsDefaultFolder(parent, defaultFolder)) return (false, $"Parent directory does not exist: {parent}");
                parent = NearestExisting(parent);
            }
            // If the path itself exists, it must be a directory (not a file).
            if (File.Exists(path))
            {
                return (false, "Path exists but is a file, not a directory.");
            }
            foreach (var name in WorkFolders)
            {
                var folder = Path.Combine(path, name);
                if (IsSomeoneElses(folder))
                    return (false, $"{folder} already exists and was not created by this version of tiny11options, and the build needs that name for a folder it deletes. An older version may have left it there: look into it, and delete it if you do not need it, or choose another scratch directory.");
            }

            // Writability probe. Probe the parent (or the path itself if it already
            // exists as a directory). If the parent isn't usable as a probe target
            // (e.g. drive-root edge case), skip rather than block -- the existence
            // checks above already covered the structural correctness.
            var probeTarget = !string.IsNullOrEmpty(parent) && Directory.Exists(parent)
                ? parent
                : (Directory.Exists(path) ? path : null);
            if (probeTarget != null)
            {
                var (writable, writeMsg) = ProbeWritable(probeTarget);
                if (!writable) return (false, writeMsg);
            }

            return (true, "");
        }
        catch (Exception ex)
        {
            return (false, $"Invalid path: {ex.Message}");
        }
    }

    internal static (bool Valid, string Message) ValidateOutputPath(string path, string? defaultFolder = null)
    {
        path = (path ?? "").Trim();
        if (string.IsNullOrEmpty(path)) return (false, "Output ISO path is required.");
        if (Path.EndsInDirectorySeparator(path)) return (false, "Path is a folder, not a file location. Add a file name, such as tiny11.iso.");
        if (!LooksLikeWindowsPath(path)) return (false, "Not a valid Windows path format (expected drive-letter path like C:\\file.iso or UNC \\\\server\\share\\file.iso).");

        try
        {
            var parent = Path.GetDirectoryName(path);
            if (string.IsNullOrEmpty(parent))
            {
                // Root-level file like "C:\\file.iso" -- parent is "C:\\" which always exists.
                // No further check needed.
            }
            else if (!Directory.Exists(parent))
            {
                if (!IsDefaultFolder(parent, defaultFolder)) return (false, $"Output directory does not exist: {parent}");
                parent = NearestExisting(parent);
            }
            // Path itself must NOT be an existing directory (we'd be writing to a file).
            if (Directory.Exists(path))
            {
                return (false, "Path is an existing directory, not a file location.");
            }

            // Writability probe on the output's parent directory.
            if (!string.IsNullOrEmpty(parent) && Directory.Exists(parent))
            {
                var (writable, writeMsg) = ProbeWritable(parent);
                if (!writable) return (false, writeMsg);
            }
            else if (string.IsNullOrEmpty(parent))
            {
                // Root-level file like "C:\\file.iso" -- probe drive root.
                var driveRoot = Path.GetPathRoot(path);
                if (!string.IsNullOrEmpty(driveRoot) && Directory.Exists(driveRoot))
                {
                    var (writable, writeMsg) = ProbeWritable(driveRoot);
                    if (!writable) return (false, writeMsg);
                }
            }

            return (true, "");
        }
        catch (Exception ex)
        {
            return (false, $"Invalid path: {ex.Message}");
        }
    }

    private static bool LooksLikeWindowsPath(string path)
    {
        if (string.IsNullOrEmpty(path)) return false;
        if (path.Length >= 3 && char.IsLetter(path[0]) && path[1] == ':' && (path[2] == '\\' || path[2] == '/')) return true;
        if (path.StartsWith(@"\\")) return true;
        return false;
    }

    // v1.0.9 smoke 2: write-probe for path validation. Creates a unique probe file
    // in the parent directory + immediately deletes it. Side-effect-free if both
    // steps succeed; if the create fails we return non-writable; if delete fails
    // we best-effort retry then ignore (the probe file would be tiny + named with
    // a guid so collision/leftover risk is negligible).
    private static (bool Writable, string Message) ProbeWritable(string parentDir)
    {
        var probePath = Path.Combine(parentDir, $".tiny11-write-probe-{Guid.NewGuid():N}.tmp");
        try
        {
            using (var fs = File.Create(probePath)) { /* empty file is enough */ }
            TryDeleteProbe(probePath);
            return (true, "");
        }
        catch (UnauthorizedAccessException)
        {
            TryDeleteProbe(probePath);
            return (false, $"Directory not writable (permission denied): {parentDir}");
        }
        catch (IOException ex)
        {
            TryDeleteProbe(probePath);
            return (false, $"Cannot write to {parentDir}: {ex.Message}");
        }
        catch (Exception ex)
        {
            TryDeleteProbe(probePath);
            return (false, $"Write probe failed for {parentDir}: {ex.Message}");
        }
    }

    private static void TryDeleteProbe(string path)
    {
        try { File.Delete(path); } catch { /* best-effort cleanup */ }
    }
}
