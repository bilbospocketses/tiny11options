using System;
using System.IO;
using System.Threading;

namespace Tiny11Options.Launcher.Subprocess;

/// The lock that every build and cleanup on this PC holds while it runs, whoever started it. The scripts take it, see
/// Enter-Tiny11BuildLock; the launcher only looks whether it is there.
internal static class BuildLock
{
    public const string Name = @"Global\tiny11options-build";

    /// Whether a build or cleanup has it open. When Windows does not say, the answer is yes.
    public static bool Exists(string name = Name)
    {
        try
        {
            if (!Mutex.TryOpenExisting(name, out var mutex)) return false;
            mutex.Dispose();
            return true;
        }
        // It is there, and belongs to another account.
        catch (UnauthorizedAccessException) { return true; }
        catch (IOException) { return true; }
    }
}
