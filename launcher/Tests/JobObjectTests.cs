using System.Diagnostics;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class JobObjectTests
{
    private static Process StartSleeper() => Process.Start(new ProcessStartInfo(SystemTools.PowerShell, "-NoProfile -Command Start-Sleep 3600")
    {
        UseShellExecute = false, CreateNoWindow = true,
    })!;

    [Fact]
    public async Task ClosingTheJob_EndsItsProcess()
    {
        using var process = StartSleeper();
        var job = new JobObject();
        job.Add(process);
        Assert.False(job.IsEmpty);
        job.Dispose();
        await process.WaitForExitAsync();
    }

    [Fact]
    public async Task Terminate_EndsItsProcess_AndLeavesTheJobEmpty()
    {
        using var process = StartSleeper();
        using var job = new JobObject();
        job.Add(process);
        job.Terminate();
        await process.WaitForExitAsync();
        while (!job.IsEmpty) await Task.Delay(20);
    }

    [Fact]
    public async Task AProcessThatHasAlreadyEnded_IsNoError()
    {
        using var process = Process.Start(new ProcessStartInfo(SystemTools.PowerShell, "-NoProfile -Command exit") { UseShellExecute = false, CreateNoWindow = true })!;
        await process.WaitForExitAsync();
        using var job = new JobObject();
        job.Add(process);
        Assert.True(job.IsEmpty);
    }
}
