using System.Collections.Generic;
using System.Diagnostics;
using System.Text;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Subprocess;

namespace Tiny11Options.Launcher.Gui.Subprocess;

public record PwshResult(int ExitCode, string Stdout, string Stderr);

public class PwshRunner
{
    public virtual async Task<PwshResult> RunAsync(string ps1Path, string[] args, string workingDir)
    {
        var argLine = new StringBuilder("-ExecutionPolicy Bypass -NoProfile -NonInteractive -File ");
        argLine.Append(ArgQuoting.QuoteIfNeeded(ps1Path));
        foreach (var a in args) argLine.Append(' ').Append(ArgQuoting.QuoteIfNeeded(a));

        var psi = new ProcessStartInfo
        {
            FileName = SystemTools.PowerShell,
            Arguments = argLine.ToString(),
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = workingDir,
        };

        using var proc = WindowsPowerShell.Start(psi)!;
        var stdoutTask = proc.StandardOutput.ReadToEndAsync();
        var stderrTask = proc.StandardError.ReadToEndAsync();
        await proc.WaitForExitAsync();
        return new PwshResult(proc.ExitCode, await stdoutTask, await stderrTask);
    }
}
