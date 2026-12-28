using System;
using System.IO;
using System.Threading.Tasks;
using Microsoft.Playwright;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// One headless browser for all UI tests. Uses the Edge that Windows (and the CI image) already has, so nothing is
/// downloaded. TINY11_UI_BROWSER names another Chromium executable instead. A missing browser fails the tests.
public sealed class UiBrowser : IAsyncLifetime
{
    private IPlaywright? _playwright;
    private IBrowser? _browser;

    public static string RepoRoot { get; } = FindRepoRoot();

    public async Task InitializeAsync()
    {
        var executable = Environment.GetEnvironmentVariable("TINY11_UI_BROWSER");
        var options = new BrowserTypeLaunchOptions { Headless = true };
        if (string.IsNullOrEmpty(executable)) options.Channel = "msedge";
        else options.ExecutablePath = executable;

        Assertions.SetDefaultExpectTimeout(30_000);
        _playwright = await Playwright.CreateAsync();
        _browser = await _playwright.Chromium.LaunchAsync(options);
    }

    public async Task DisposeAsync()
    {
        if (_browser is not null) await _browser.DisposeAsync();
        _playwright?.Dispose();
    }

    public Task<IPage> NewPageAsync()
        => _browser!.NewPageAsync(new BrowserNewPageOptions { ViewportSize = new ViewportSize { Width = 1184, Height = 860 } });

    private static string FindRepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir != null && !File.Exists(Path.Combine(dir.FullName, "ui", "index.html"))) dir = dir.Parent;
        return dir?.FullName ?? throw new InvalidOperationException("ui/index.html not found above " + AppContext.BaseDirectory);
    }
}

[CollectionDefinition(Name)]
public sealed class UiCollection : ICollectionFixture<UiBrowser>
{
    public const string Name = "ui";
}
