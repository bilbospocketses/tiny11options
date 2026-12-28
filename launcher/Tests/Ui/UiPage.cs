using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Microsoft.Playwright;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// The unmodified ui/ folder in a browser page, with a mocked chrome.webview bridge: SendAsync plays the launcher,
/// SentAsync lists what the page posted to it.
public sealed class UiPage
{
    public const string AutoScratch = @"C:\Users\u\AppData\Local\tiny11options-scratch\tiny11-abcd1234";
    public const string OutputFolder = @"C:\Users\u\Documents\tiny11_outputs";
    public const string AutoOutput = OutputFolder + @"\tiny11.iso";
    public const string MountDir = @"C:\s\mount";
    public const string SourceDir = @"C:\s\source";

    /// What the launcher adds to the result of a build that left its work folders behind.
    public static readonly object Leftover = new { mountDir = MountDir, sourceDir = SourceDir };

    private const string Origin = "http://app.local/";
    private readonly List<string> _errors = new();

    private UiPage(IPage page) { Page = page; }

    public IPage Page { get; }

    /// Opens the page, runs the test, and fails if any script on the page threw.
    public static async Task RunAsync(UiBrowser browser, Func<UiPage, Task> test)
    {
        var ui = new UiPage(await browser.NewPageAsync());
        try
        {
            await ui.OpenAsync();
            await test(ui);
            Assert.True(ui._errors.Count == 0, "The page threw: " + string.Join(" | ", ui._errors));
        }
        finally
        {
            await ui.Page.CloseAsync();
        }
    }

    private async Task OpenAsync()
    {
        Page.PageError += (_, message) => _errors.Add(message);
        await Page.RouteAsync(Origin + "**", ServeUiFileAsync);

        var catalog = await File.ReadAllTextAsync(Path.Combine(UiBrowser.RepoRoot, "catalog", "catalog.json"));
        await Page.AddInitScriptAsync($$"""
            window.__tinyCatalog = {{catalog}};
            window.__appVersion = 'v9.9.9';
            window.__autoScratchPath = {{JsonSerializer.Serialize(AutoScratch)}};
            window.__defaultOutputFolder = {{JsonSerializer.Serialize(OutputFolder)}};
            window.__sent = [];
            window.__listeners = [];
            window.chrome = window.chrome || {};
            window.chrome.webview = {
                postMessage: m => window.__sent.push(JSON.parse(JSON.stringify(m))),
                addEventListener: (type, listener) => window.__listeners.push(listener),
            };
            window.__receive = json => window.__listeners.forEach(listener => listener({ data: json }));
            """);
        await Page.GotoAsync(Origin + "index.html");
    }

    private static Task ServeUiFileAsync(IRoute route)
    {
        var name = new Uri(route.Request.Url).AbsolutePath.TrimStart('/');
        var file = Path.Combine(UiBrowser.RepoRoot, "ui", name);
        if (!File.Exists(file)) return route.FulfillAsync(new RouteFulfillOptions { Status = 404 });
        return route.FulfillAsync(new RouteFulfillOptions
        {
            Body = File.ReadAllText(file),
            ContentType = Path.GetExtension(file) switch
            {
                ".html" => "text/html",
                ".js" => "text/javascript",
                ".css" => "text/css",
                _ => "application/octet-stream",
            },
        });
    }

    // --- the launcher's side of the bridge ---

    public Task SendAsync(string type, object? payload = null)
        => Page.EvaluateAsync("json => window.__receive(json)",
            JsonSerializer.Serialize(new { type, payload = payload ?? new { } }));

    public async Task<IReadOnlyList<JsonNode>> SentAsync(string type)
    {
        var json = await Page.EvaluateAsync<string>("() => JSON.stringify(window.__sent)");
        return JsonNode.Parse(json)!.AsArray()
            .Where(m => m!["type"]!.ToString() == type)
            .Select(m => m!["payload"]!)
            .ToList();
    }

    public async Task<JsonNode> SentOnceAsync(string type) => Assert.Single(await SentAsync(type));

    // --- shorthand for the controls ---

    public ILocator Next => Page.Locator("#next-btn");
    public ILocator Source => Page.Locator("#src-input");
    public ILocator SourceError => Page.Locator("#src-error");
    public ILocator IsoStatus => Page.Locator("#iso-status-text");
    public ILocator Edition => Page.Locator("#edition-select");
    public ILocator Scratch => Page.Locator("#scratch-input");
    public ILocator Output => Page.Locator("#out-input");
    public ILocator BuildIso => Button("Build ISO");
    public ILocator Items => Page.Locator(".item-list input[type=checkbox]");

    public ILocator Crumb(string step) => Page.Locator($".crumb-btn[data-step={step}]");
    public ILocator Button(string name) => Page.GetByRole(AriaRole.Button, new() { Name = name, Exact = true });
    public ILocator Heading(string name) => Page.GetByRole(AriaRole.Heading, new() { Name = name, Exact = true });
    public ILocator Summary(string label)
        => Page.Locator(".step3-row", new() { Has = Page.Locator(".lbl", new() { HasTextString = label }) }).Locator(".val");

    public Task<string> FocusedAsync()
        => Page.EvaluateAsync<string>("() => document.activeElement.id || document.activeElement.tagName");

    /// Types a value into a field and leaves it, as a user does.
    public async Task EnterAsync(ILocator field, string value)
    {
        await field.FillAsync(value);
        await field.BlurAsync();
    }

    // --- common situations ---

    public Task BrowseSourceAsync(string path) => SendAsync("browse-result", new { context = "source", path });

    public Task IsoValidatedAsync(string path)
        => SendAsync("iso-validated", new { path, editions = new[] { new { index = 1, name = "Home" }, new { index = 6, name = "Pro" } } });

    public async Task LoadIsoAsync(string path = @"D:\a.iso")
    {
        await BrowseSourceAsync(path);
        await IsoValidatedAsync(path);
    }

    /// The launcher's answer to the last check of the output path. Every arrival on Step 3 asks for one.
    public async Task OutputIsFineAsync()
    {
        var path = (await SentAsync("validate-output"))[^1]["path"]!.ToString();
        await SendAsync("validated-output", new { path, valid = true, message = "", exists = false });
    }

    public async Task StartBuildAsync()
    {
        await LoadIsoAsync();
        await Crumb("build").ClickAsync();
        await OutputIsFineAsync();
        await BuildIso.ClickAsync();
    }

    public Task MountedAsync()
        => SendAsync("build-progress", new { phase = "mount-state", step = "Mounted", percent = 16, mountActive = true, mountDir = MountDir, sourceDir = SourceDir });

    public Task UnmountedAsync()
        => SendAsync("build-progress", new { phase = "mount-state", step = "Unmounted", percent = 90, mountActive = false });

    public async Task FinishBuildAsync(string outputPath)
    {
        await StartBuildAsync();
        await MountedAsync();
        await UnmountedAsync();
        await SendAsync("build-complete", new { outputPath, leftover = Leftover });
    }
}

[Collection(UiCollection.Name)]
public abstract class UiTest
{
    private readonly UiBrowser _browser;
    protected UiTest(UiBrowser browser) { _browser = browser; }

    protected Task RunAsync(Func<UiPage, Task> test) => UiPage.RunAsync(_browser, test);

    protected static ILocatorAssertions Expect(ILocator locator) => Assertions.Expect(locator);
}
