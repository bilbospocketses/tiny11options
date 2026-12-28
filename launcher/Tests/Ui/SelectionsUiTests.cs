using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

public class SelectionsUiTests : UiTest
{
    public SelectionsUiTests(UiBrowser browser) : base(browser) { }

    private static async Task<int> CatalogSizeAsync(UiPage ui)
        => await ui.Page.EvaluateAsync<int>("() => window.__tinyCatalog.items.length");

    [Fact]
    public Task TheBuildStepReachedByTheBreadcrumb_ShowsAndSendsTheDefaults() => RunAsync(async ui =>
    {
        var total = await CatalogSizeAsync(ui);
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        await Expect(ui.Summary("Applied")).ToHaveTextAsync($"{total} items (out of {total})");

        await ui.OutputIsFineAsync();
        await ui.BuildIso.ClickAsync();
        await Expect(ui.Page.Locator(".build-details h3")).ToHaveTextAsync($"Items being removed ({total}):");
        var selections = (await ui.SentOnceAsync("start-build"))["selections"]!.AsObject();
        Assert.Equal(total, selections.Count(item => item.Value!.ToString() == "apply"));
    });

    [Fact]
    public Task ResetToDefaults_RestoresEveryItem() => RunAsync(async ui =>
    {
        var total = await CatalogSizeAsync(ui);
        await ui.LoadIsoAsync();
        await ui.SendAsync("profile-loaded", new { path = @"D:\p.json", selections = new JsonObject { ["remove-edge"] = "skip" } });
        await ui.Next.ClickAsync();
        await Expect(ui.Page.Locator(".counter")).ToHaveTextAsync($"Items applied: {total - 1}/{total}");

        await ui.Button("Reset to defaults").ClickAsync();
        await Expect(ui.Page.Locator(".counter")).ToHaveTextAsync($"Items applied: {total}/{total}");
        await ui.Crumb("build").ClickAsync();
        await Expect(ui.Summary("Applied")).ToHaveTextAsync($"{total} items (out of {total})");
    });

    [Fact]
    public Task LoadingAProfile_LeavesTheOutputPathAutomatic() => RunAsync(async ui =>
    {
        await ui.SendAsync("profile-loaded", new { path = @"D:\p.json", selections = new JsonObject { ["remove-edge"] = "skip" } });
        await ui.Page.Locator("#core-mode").CheckAsync();
        await Expect(ui.Output).ToHaveValueAsync(UiPage.AutoOutput.Replace("tiny11.iso", "tiny11core.iso"));

        await ui.EnterAsync(ui.Scratch, @"E:\big\scratch");
        await Expect(ui.Output).ToHaveValueAsync(@"E:\big\tiny11core.iso");
    });
}
