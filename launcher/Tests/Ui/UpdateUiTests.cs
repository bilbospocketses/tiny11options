using System.Threading.Tasks;
using Microsoft.Playwright;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

public class UpdateUiTests : UiTest
{
    public UpdateUiTests(UiBrowser browser) : base(browser) { }

    private static ILocator Badge(UiPage ui) => ui.Page.Locator("#update-badge");
    private static ILocator Status(UiPage ui) => ui.Page.Locator("#update-status");
    private static Task OfferAsync(UiPage ui) => ui.SendAsync("update-available", new { version = "1.0.32", changelog = "n" });

    private static async Task InstallAsync(UiPage ui)
    {
        await Badge(ui).ClickAsync();
        await ui.Button("Install").ClickAsync();
    }

    [Fact]
    public Task Install_ShowsTheDownload_AndCannotBeRepeated() => RunAsync(async ui =>
    {
        await OfferAsync(ui);
        await InstallAsync(ui);
        await ui.SentOnceAsync("apply-update");
        await Expect(Badge(ui)).ToBeDisabledAsync();
        await Expect(Status(ui)).ToHaveTextAsync("Downloading update v1.0.32. The app restarts when it is done.");

        await OfferAsync(ui);  // the reply to a check that was already under way
        await Expect(Badge(ui)).ToBeDisabledAsync();
    });

    [Fact]
    public Task AFailedInstall_IsShown_AndCanBeRetried() => RunAsync(async ui =>
    {
        await OfferAsync(ui);
        await InstallAsync(ui);
        await ui.SendAsync("update-applying");
        await ui.SendAsync("update-error", new { requestType = "apply-update", message = "network down" });

        await Expect(Status(ui)).ToHaveTextAsync("Update not installed: network down");
        await Expect(Badge(ui)).ToHaveAttributeAsync("title", "Update available: v1.0.32 — click to install");
        await InstallAsync(ui);
        Assert.Equal(2, (await ui.SentAsync("apply-update")).Count);
        await Expect(Status(ui)).ToContainTextAsync("Downloading");
    });

    [Fact]
    public Task AFailedCheck_ShowsNothing() => RunAsync(async ui =>
    {
        await ui.SendAsync("update-error", new { requestType = "request-update-check", message = "offline" });
        await Expect(Status(ui)).ToBeHiddenAsync();
    });

    [Fact]
    public Task AnUpdate_CannotBeInstalledWhileABuildOrCleanupRuns() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await OfferAsync(ui);
        await Expect(Badge(ui)).ToBeDisabledAsync();

        await ui.MountedAsync();
        await ui.SendAsync("build-complete", new { outputPath = @"D:\out.iso", leftover = UiPage.Leftover });
        await Expect(Badge(ui)).ToBeEnabledAsync();
        await ui.Button("Clean up scratch directory").ClickAsync();
        await Expect(Badge(ui)).ToBeDisabledAsync();
        await ui.SendAsync("cleanup-complete", new { message = "done" });
        await Expect(Badge(ui)).ToBeEnabledAsync();
    });

    [Fact]
    public Task ABuild_CannotStartWhileAnUpdateDownloads() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        await ui.OutputIsFineAsync();
        await OfferAsync(ui);
        await InstallAsync(ui);
        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await ui.SendAsync("update-error", new { requestType = "apply-update", message = "x" });
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });
}
