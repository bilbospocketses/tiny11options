using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

public class BuildFlowUiTests : UiTest
{
    public BuildFlowUiTests(UiBrowser browser) : base(browser) { }

    [Fact]
    public Task Next_IsDisabledUntilAnIsoIsValidated() => RunAsync(async ui =>
    {
        await Expect(ui.Next).ToBeDisabledAsync();
        await ui.LoadIsoAsync();
        await Expect(ui.Next).ToBeEnabledAsync();
        await Expect(ui.IsoStatus).ToHaveTextAsync("Loaded — 2 editions detected");
        await Expect(ui.Edition.Locator("option")).ToHaveTextAsync(new[] { "Home (index 1)", "Pro (index 6)" });
    });

    [Fact]
    public Task BuildIso_PostsTheChosenSourceEditionAndPaths() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync(@"D:\win.iso");
        await ui.Edition.SelectOptionAsync("6");
        await ui.Crumb("build").ClickAsync();
        await ui.OutputIsFineAsync();
        await ui.BuildIso.ClickAsync();

        var build = await ui.SentOnceAsync("start-build");
        Assert.Equal(@"D:\win.iso", build["source"]!.ToString());
        Assert.Equal(6, build["edition"]!.GetValue<int>());
        Assert.Equal(UiPage.AutoScratch, build["scratchDir"]!.ToString());
        Assert.Equal(UiPage.AutoOutput, build["outputIso"]!.ToString());
        await Expect(ui.Heading("Building tiny11 image...")).ToBeVisibleAsync();
    });

    [Fact]
    public Task CancelAndCleanUp_StartsOneCleanup_AfterTheBuildHasStopped() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.Button("Cancel build & clean up").ClickAsync();
        await ui.SentOnceAsync("cancel-build");
        Assert.Empty(await ui.SentAsync("start-cleanup"));

        await ui.SendAsync("build-error", new { message = "Build canceled by user." });
        var cleanup = await ui.SentOnceAsync("start-cleanup");
        Assert.Equal(UiPage.MountDir, cleanup["mountDir"]!.ToString());
        Assert.Equal(UiPage.SourceDir, cleanup["sourceDir"]!.ToString());

        await ui.SendAsync("build-error", new { message = "late" });
        await ui.SentOnceAsync("start-cleanup");
    });

    [Fact]
    public Task TextFromFilesAndErrors_IsNeverParsedAsHtml() => RunAsync(async ui =>
    {
        const string html = "<img src=x onerror=alert(1)>";
        await ui.BrowseSourceAsync($@"D:\{html}.iso");
        await ui.SendAsync("iso-error", new { message = html });
        await Expect(ui.SourceError).ToHaveTextAsync(html);
        Assert.Equal(0, await ui.Page.Locator("img").CountAsync());
    });

    [Theory]
    [InlineData(true, 0)]
    [InlineData(false, 1)]
    public Task TheLinkToStep2_IsThereOnlyWhenThereIsAStep2(bool core, int links) => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        if (core) await ui.Page.Locator("#core-mode").CheckAsync();
        await ui.Crumb("build").ClickAsync();
        await Expect(ui.BuildIso).ToBeVisibleAsync();
        await Expect(ui.Button("Edit in Step 1")).ToHaveCountAsync(2);
        await Expect(ui.Button("Edit in Step 2")).ToHaveCountAsync(links);
    });

    [Theory]
    [InlineData(false, true, "Fast build: ISO usually 7–8 GB")]
    [InlineData(false, false, "Standard: ISO about 2 GB smaller")]
    [InlineData(true, true, "Core, fast build: about 15–30 minutes faster, a little larger ISO")]
    [InlineData(true, false, "Core: smallest ISO, slowest build")]
    public Task TheBuildDetails_NameTheBuildMode(bool core, bool fast, string said) => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        if (core) await ui.Page.Locator("#core-mode").CheckAsync();
        await ui.Page.Locator("#fast-build").SetCheckedAsync(fast);
        await ui.Crumb("build").ClickAsync();
        await ui.OutputIsFineAsync();
        await ui.BuildIso.ClickAsync();
        await Expect(ui.Page.Locator(".build-details dt:text-is('Build mode') + dd")).ToHaveTextAsync(said);
    });
}
