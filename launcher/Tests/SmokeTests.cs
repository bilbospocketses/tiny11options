using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class SmokeTests
{
    [Fact]
    public void Sanity_ProjectReferencesCompile()
    {
        // WPF generates a Main of its own from App.xaml. If that one became the entry point, the architecture check, the
        // Velopack hooks and headless mode would all be skipped, and everything would still compile.
        Assert.Equal("Tiny11Options.Launcher.Program", typeof(MainWindow).Assembly.EntryPoint?.DeclaringType?.FullName);
    }
}
