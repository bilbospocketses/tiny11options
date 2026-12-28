using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Subprocess;
using Tiny11Options.Launcher.Headless;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// These tests change PSModulePath for the whole test process, so nothing else may run beside them.
[CollectionDefinition(Name, DisableParallelization = true)]
public sealed class ModulePathCollection
{
    public const string Name = "PSModulePath";
}

/// The launcher as it is when somebody starts it from PowerShell 7.
[Collection(ModulePathCollection.Name)]
public sealed class WindowsPowerShellTests : IDisposable
{
    private const string Variable = "PSModulePath";

    private readonly string? _before = Environment.GetEnvironmentVariable(Variable);
    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-modules-").FullName;

    public void Dispose()
    {
        Environment.SetEnvironmentVariable(Variable, _before);
        Directory.Delete(_dir, recursive: true);
    }

    private void PutFirst(string folder) => Environment.SetEnvironmentVariable(Variable, folder + Path.PathSeparator + _before);

    private string Script(string body)
    {
        var path = Path.Combine(_dir, "child.ps1");
        File.WriteAllText(path, body);
        return path;
    }

    private static string Arguments(string script) => "-ExecutionPolicy Bypass -NoProfile -File " + ArgQuoting.QuoteIfNeeded(script);

    /// What the script says through each of the launcher's ways to run one.
    private async Task<string> RunAsync(string way, string script)
    {
        switch (way)
        {
            case "build and cleanup":
                var (stdout, stderr) = await GuardedScript.RunAsync(script);
                return stdout + stderr;
            case "validation":
                var result = await new PwshRunner().RunAsync(script, [], _dir);
                return result.Stdout + result.Stderr;
            case "headless":
                var output = new StringWriter();
                var error = new StringWriter();
                HeadlessBuild.RunChild(SystemTools.PowerShell, Arguments(script), _dir, output, error, null, CancellationToken.None);
                return output.ToString() + error;
            default:
                throw new ArgumentOutOfRangeException(nameof(way), way, null);
        }
    }

    /// The same child, started without the launcher's help.
    private static async Task<string> RunPlainAsync(string script)
    {
        using var child = Process.Start(new ProcessStartInfo(SystemTools.PowerShell, Arguments(script))
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
        })!;
        var streams = await Task.WhenAll(child.StandardOutput.ReadToEndAsync(), child.StandardError.ReadToEndAsync());
        await child.WaitForExitAsync();
        return string.Concat(streams);
    }

    [Theory]
    [InlineData("build and cleanup")]
    [InlineData("validation")]
    [InlineData("headless")]
    public async Task TheLaunchersModuleFolders_DoNotReachTheChild(string way)
    {
        var folder = Path.Combine(_dir, "of-the-launcher");
        PutFirst(folder);
        var script = Script("'path: ' + $env:PSModulePath");

        Assert.Contains(folder, await RunPlainAsync(script));
        var output = await RunAsync(way, script);
        Assert.Contains("path: ", output);
        Assert.DoesNotContain(folder, output);
    }

    [Fact]
    public async Task StartedFromPowerShell7_GetAclAndGetFileHashWork()
    {
        var modules = PowerShell7Modules();
        PutFirst(modules);
        var script = Script("""
            $ErrorActionPreference = 'Stop'
            'version: ' + $PSVersionTable.PSVersion.Major
            try { $null = (Get-Acl -LiteralPath $PSScriptRoot).Owner; 'Get-Acl: works' } catch { 'Get-Acl: ' + $_ }
            try { $null = (Get-FileHash -LiteralPath $PSCommandPath).Hash; 'Get-FileHash: works' } catch { 'Get-FileHash: ' + $_ }
            """);

        // The control: a child that inherits the folders can load neither.
        var plain = await RunPlainAsync(script);
        Assert.True(plain.Contains("version: 5") && plain.Contains("Get-Acl: ") && plain.Contains("Get-FileHash: ")
            && !plain.Contains("works"), $"With {modules} first, a plain child said:\n{plain}");

        foreach (var way in new[] { "build and cleanup", "validation", "headless" })
        {
            var output = await RunAsync(way, script);
            Assert.True(output.Contains("version: 5") && output.Contains("Get-Acl: works") && output.Contains("Get-FileHash: works"),
                $"{way} said:\n{output}");
        }
    }

    private static string PowerShell7Modules()
    {
        var folder = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator)
            .FirstOrDefault(dir => File.Exists(Path.Combine(dir, "pwsh.exe")));
        Assert.True(folder is not null, "This test needs PowerShell 7: no pwsh.exe in PATH.");
        var modules = Path.Combine(folder!, "Modules");
        Assert.True(Directory.Exists(Path.Combine(modules, "Microsoft.PowerShell.Security")), $"No PowerShell 7 modules in {modules}");
        return modules;
    }
}
