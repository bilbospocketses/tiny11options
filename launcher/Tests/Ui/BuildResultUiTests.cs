using System.Linq;
using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// What the page offers after a build has failed, was canceled or finished.
public class BuildResultUiTests : UiTest
{
    public BuildResultUiTests(UiBrowser browser) : base(browser) { }

    [Fact]
    public Task AfterAFailedBuildAndItsCleanup_AnotherBuildCanStart() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.SendAsync("build-error", new { message = "Boom" });
        await Expect(ui.Heading("Build failed")).ToBeVisibleAsync();

        await ui.Button("⚠ Run cleanup automatically").ClickAsync();
        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await ui.SendAsync("cleanup-complete", new { message = "Cleanup complete." });
        await ui.BuildIso.ClickAsync();
        Assert.Equal(2, (await ui.SentAsync("start-build")).Count);
    });

    [Fact]
    public Task AfterACanceledBuild_BackToBuildOffersAnotherBuild() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.SendAsync("build-progress", new { phase = "copy", step = "Copying files", percent = 5 });
        await ui.Button("Cancel build").ClickAsync();
        await ui.SendAsync("build-error", new { message = "Build cancelled by user." });  // spelling: allow
        await Expect(ui.Heading("Build cancelled")).ToBeVisibleAsync();  // spelling: allow

        await ui.Button("Back to build").ClickAsync();
        await ui.BuildIso.ClickAsync();
        Assert.Equal(2, (await ui.SentAsync("start-build")).Count);
        await Expect(ui.Page.GetByText("Phase: —")).ToBeVisibleAsync();
    });

    [Fact]
    public Task AfterAFinishedBuild_TheWizardWorksAndAnotherBuildCanStart() => RunAsync(async ui =>
    {
        await ui.FinishBuildAsync(@"D:\one.iso");
        await ui.Page.Locator("#back-btn").ClickAsync();
        await ui.Crumb("source").ClickAsync();
        await Expect(ui.Next).ToBeEnabledAsync();
        await ui.EnterAsync(ui.Output, @"D:\two.iso");
        await ui.SendAsync("validated-output", new { path = @"D:\two.iso", valid = true, message = "" });
        await ui.Crumb("build").ClickAsync();
        await ui.Button("Back to build").ClickAsync();
        await ui.BuildIso.ClickAsync();
        Assert.Equal(@"D:\two.iso", (await ui.SentAsync("start-build")).Last()["outputIso"]!.ToString());
    });

    [Fact]
    public Task GoingBackWithTheImageStillMounted_KeepsOfferingTheCleanup() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.SendAsync("build-error", new { message = "Boom" });
        await ui.Button("Back to build").ClickAsync();
        await ui.Button("⚠ Run cleanup automatically").ClickAsync();
        await ui.SendAsync("cleanup-error", new { message = "REBOOT REQUIRED" });

        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await Expect(ui.Button("Retry cleanup")).ToBeEnabledAsync();
        await Expect(ui.Page.Locator(".cleanup-cmd")).ToBeVisibleAsync();
    });

    [Fact]
    public Task EveryCleanup_NamesTheIsoThatWasBuilt() => RunAsync(async ui =>
    {
        const string built = UiPage.SourceDir + @"\real.iso";
        await ui.FinishBuildAsync(built);
        await ui.Crumb("source").ClickAsync();
        await ui.EnterAsync(ui.Output, @"D:\next.iso");
        await ui.SendAsync("validated-output", new { path = @"D:\next.iso", valid = true, message = "" });
        await ui.Crumb("build").ClickAsync();
        await Expect(ui.Page.Locator(".completion-cleanup code")).ToHaveTextAsync(built);

        await ui.Button("Clean up scratch directory").ClickAsync();
        await ui.SendAsync("cleanup-error", new { message = "Refusing to clean up" });
        await ui.Button("Retry cleanup").ClickAsync();
        var cleanups = await ui.SentAsync("start-cleanup");
        Assert.Equal(new[] { built, built }, cleanups.Select(c => c["outputIso"]?.ToString()));
        await Expect(ui.Heading("Build complete")).ToBeVisibleAsync();
    });

    [Fact]
    public Task ARefusedCleanupAfterAFinishedBuild_DoesNotBlockTheNextBuild() => RunAsync(async ui =>
    {
        await ui.FinishBuildAsync(UiPage.SourceDir + @"\real.iso");
        await ui.Button("Clean up scratch directory").ClickAsync();
        await ui.SendAsync("cleanup-error", new { message = "Refusing to clean up" });
        await ui.Button("Back to build").ClickAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Fact]
    public Task TheManualCommands_QuoteThePathSoPowerShellTakesItLiterally() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.SendAsync("build-progress", new
        {
            phase = "mount-state", step = "Mounted", percent = 16, mountActive = true,
            mountDir = @"D:\iso[1]\$tmp\it's\mount", sourceDir = @"D:\iso[1]\$tmp\it’s\source",
        });
        await ui.SendAsync("build-error", new { message = "Boom" });

        var commands = (await ui.Page.Locator(".cleanup-cmd").InnerTextAsync()).Split('\n');
        Assert.Contains(@"dism /unmount-image '/mountdir:D:\iso[1]\$tmp\it''s\mount' /discard", commands);
        Assert.Contains(@"takeown /F 'D:\iso[1]\$tmp\it''s\mount' /R /D Y", commands);
        Assert.Contains(@"icacls 'D:\iso[1]\$tmp\it''s\mount' /grant Administrators:F /T /C", commands);
        Assert.Contains(@"Remove-Item -LiteralPath 'D:\iso[1]\$tmp\it''s\mount' -Recurse -Force -ErrorAction SilentlyContinue", commands);
        Assert.Contains(@"Remove-Item -LiteralPath 'D:\iso[1]\$tmp\it’’s\source' -Recurse -Force -ErrorAction SilentlyContinue", commands);
    });
}
