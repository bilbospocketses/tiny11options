using System;
using System.IO;
using System.Text;
using System.Threading;

namespace Tiny11Options.Launcher.Gui.Settings;

/// Writes a file as a whole: beside the old one, to the disk, and only then in its place. When the app or the PC
/// stops in the middle, the old file is still there.
internal static class WholeFile
{
    // Not made from the name of the file: that can be as long as Windows allows, and `name.tmp` can be the user's.
    public static void Write(string path, string text)
        => Write(path, Path.Combine(Path.GetDirectoryName(path) ?? "", $".tiny11-{Guid.NewGuid():N}.tmp"), text);

    public static void Write(string path, string temporary, string text, Action? pause = null)
    {
        var stream = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None);
        try
        {
            using (stream)
            {
                stream.Write(Encoding.UTF8.GetBytes(text));
                stream.Flush(flushToDisk: true);
            }
            Replace(temporary, path, attempts: 10, pause);
        }
        catch
        {
            File.Delete(temporary);
            throw;
        }
    }

    // Windows refuses to rename a file that is open, and a virus scanner opens a new file for a moment.
    public static void Replace(string temporary, string target, int attempts, Action? pause = null)
    {
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                File.Move(temporary, target, overwrite: true);
                return;
            }
            catch (Exception ex) when (attempt < attempts && (ex is IOException || ex is UnauthorizedAccessException))
            {
                (pause ?? (() => Thread.Sleep(100)))();
            }
        }
    }
}
