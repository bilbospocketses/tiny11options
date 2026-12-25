using System;
using System.Diagnostics;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// Runs a script in Windows PowerShell for as long as it goes on printing. One that has printed nothing for a long time
/// hangs, in a loop for example: it is ended and the test fails, instead of holding up everything behind it.
internal static class GuardedScript
{
    private static readonly TimeSpan Silence = TimeSpan.FromMinutes(3);

    public static async Task<(string Stdout, string Stderr)> RunAsync(string path)
    {
        var stdout = new StringBuilder();
        long lines = 0;
        var psi = new ProcessStartInfo(SystemTools.PowerShell, "-ExecutionPolicy Bypass -NoProfile -File " + ArgQuoting.QuoteIfNeeded(path));
        var child = new ChildStarter().Start(psi,
            line => { lock (stdout) stdout.AppendLine(line); Interlocked.Increment(ref lines); },
            _ => Interlocked.Increment(ref lines),
            endsWithLauncher: true);

        while (true)
        {
            var seen = Interlocked.Read(ref lines);
            if (await Task.WhenAny(child.Finished, Task.Delay(Silence)) == child.Finished) break;
            if (Interlocked.Read(ref lines) != seen) continue;

            var stopped = await child.StopAsync(Silence);
            string soFar;
            lock (stdout) soFar = stdout.ToString();
            Assert.Fail($"HUNG: {path} printed nothing for {Silence.TotalMinutes} minutes and was {(stopped ? "ended" : "NOT ended, it still runs")}. Its output so far:\n{soFar}");
        }

        var exit = await child.Finished;
        lock (stdout) return (stdout.ToString(), exit.Stderr);
    }
}
