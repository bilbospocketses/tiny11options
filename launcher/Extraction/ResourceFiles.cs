using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Tiny11Options.Launcher.Gui;

namespace Tiny11Options.Launcher.Extraction;

/// The files embedded in the launcher, by their path below the folder they are extracted to.
internal static class ResourceFiles
{
    private const string PagePrefix = "ui/";
    private static readonly Assembly Launcher = typeof(ResourceFiles).Assembly;

    /// Every script, module, catalog file and template.
    public static IReadOnlyDictionary<string, byte[]> Scripts() => Launcher.GetManifestResourceNames()
        .Where(n => !n.StartsWith(PagePrefix, StringComparison.OrdinalIgnoreCase) && n != "test-fixture.txt" && n.Contains('.') && !n.EndsWith(".resources", StringComparison.Ordinal))
        .ToDictionary(n => n, Read);

    /// The page, with the app version in the URLs of the files it loads.
    public static IReadOnlyDictionary<string, byte[]> Page()
    {
        var files = Launcher.GetManifestResourceNames()
            .Where(n => n.StartsWith(PagePrefix, StringComparison.OrdinalIgnoreCase))
            .ToDictionary(n => n[PagePrefix.Length..], Read);
        files["index.html"] = Encoding.UTF8.GetBytes(AppVersion.StampUrls(Encoding.UTF8.GetString(files["index.html"])));
        return files;
    }

    private static byte[] Read(string name)
    {
        using var stream = Launcher.GetManifestResourceStream(name)!;
        using var copy = new MemoryStream();
        stream.CopyTo(copy);
        return copy.ToArray();
    }

    /// Makes the files in `folder` equal to these. It looks at what is on disk every time, so a file that was damaged,
    /// changed or removed comes back. Each file is replaced as a whole, so no reader sees half of one.
    public static void Sync(string folder, IReadOnlyDictionary<string, byte[]> files)
    {
        foreach (var (name, content) in files)
        {
            var target = Path.Combine(folder, name);
            string[] one = { name };
            if (ComputeManifestHash(one, _ => File.Exists(target) ? File.OpenRead(target) : null)
                == ComputeManifestHash(one, _ => new MemoryStream(content))) continue;

            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            var temporary = $"{target}.{Guid.NewGuid():N}.tmp";
            File.WriteAllBytes(temporary, content);
            Replace(temporary, target);
        }
    }

    // Windows refuses to rename a file that is open, and a virus scanner opens a new script for a moment.
    private static void Replace(string temporary, string target)
    {
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                File.Move(temporary, target, overwrite: true);
                return;
            }
            catch (Exception ex) when (attempt < 50 && (ex is IOException || ex is UnauthorizedAccessException))
            {
                Thread.Sleep(100);
            }
        }
    }

    /// SHA256 over the sorted resource-name list AND each resource's byte stream,
    /// interleaved with NUL separators so a name boundary can't collide with content
    /// bytes (e.g. a file containing the next file's name). Streamed via IncrementalHash
    /// so the resources never have to fully materialize in memory.
    /// `openResource` returns null for a resource that is not there.
    internal static string ComputeManifestHash(string[] sortedNames, Func<string, Stream?> openResource)
    {
        using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var sep = new byte[] { 0 };
        foreach (var name in sortedNames)
        {
            sha.AppendData(Encoding.UTF8.GetBytes(name));
            sha.AppendData(sep);
            using var stream = openResource(name);
            if (stream is not null)
            {
                var buf = new byte[8192];
                int read;
                while ((read = stream.Read(buf, 0, buf.Length)) > 0)
                {
                    sha.AppendData(buf, 0, read);
                }
            }
            sha.AppendData(sep);
        }
        return Convert.ToHexString(sha.GetHashAndReset());
    }
}
