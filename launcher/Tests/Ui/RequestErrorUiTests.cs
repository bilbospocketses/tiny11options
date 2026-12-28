using System.Collections.Generic;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// A handler-error names the request that failed. The page must say so there, and touch nothing else.
public class RequestErrorUiTests : UiTest
{
    public RequestErrorUiTests(UiBrowser browser) : base(browser) { }

    private static Task FailAsync(UiPage ui, string requestType, string message)
        => ui.SendAsync("handler-error", new { requestType, message });

    private static async Task ChooseProfileAsync(UiPage ui, string context)
        => await ui.SendAsync("browse-result", new { context, path = @"D:\p.json" });

    [Fact]
    public Task ARejectedProfile_IsReportedOnStep2_AndChangesNoItem() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.SendAsync("profile-loaded", new { path = @"D:\good.json", selections = new JsonObject { ["remove-edge"] = "skip" } });
        await ui.Next.ClickAsync();
        var counter = await ui.Page.Locator(".counter").InnerTextAsync();

        await ChooseProfileAsync(ui, "profile-load");
        await Expect(ui.Page.GetByText("Loading profile…")).ToBeVisibleAsync();
        await FailAsync(ui, "load-profile", "Profile version unsupported: 2");

        await Expect(ui.Page.GetByText("Profile not loaded: Profile version unsupported: 2")).ToBeVisibleAsync();
        await Expect(ui.Page.Locator(".counter")).ToHaveTextAsync(counter);
        await ui.Next.ClickAsync();
        await Expect(ui.Page.GetByText("Profile not loaded: Profile version unsupported: 2")).ToBeVisibleAsync();
    });

    [Fact]
    public Task SavingAProfile_ReportsSuccessAndFailure() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Next.ClickAsync();
        await ui.Button("Save profile...").ClickAsync();
        await ChooseProfileAsync(ui, "profile-save");
        await ui.SendAsync("profile-saved", new { path = @"D:\p.json" });
        await Expect(ui.Page.GetByText(@"Profile saved: D:\p.json")).ToBeVisibleAsync();

        await FailAsync(ui, "save-profile", "Access to the path is denied.");
        await Expect(ui.Page.GetByText("Profile not saved: Access to the path is denied.")).ToBeVisibleAsync();
        await Expect(ui.Page.GetByText("Profile saved")).ToHaveCountAsync(0);
    });

    [Fact]
    public Task AProfileErrorDuringABuild_LeavesTheBuildRunning() => RunAsync(async ui =>
    {
        var dialogs = new List<string>();
        ui.Page.Dialog += (_, dialog) => { dialogs.Add(dialog.Message); _ = dialog.AcceptAsync(); };
        await ui.StartBuildAsync();
        await FailAsync(ui, "load-profile", "Profile version unsupported: 2");

        await Expect(ui.Button("Cancel build")).ToBeEnabledAsync();
        await Expect(ui.BuildIso).ToHaveCountAsync(0);
        Assert.Empty(dialogs);
    });

    [Fact]
    public Task AProfileErrorDuringACleanup_LeavesTheCleanupRunning() => RunAsync(async ui =>
    {
        await ui.FinishBuildAsync(@"D:\out.iso");
        await ui.Button("Clean up scratch directory").ClickAsync();
        await FailAsync(ui, "load-profile", "Profile version unsupported: 2");
        await Expect(ui.Button("Clean up scratch directory")).ToBeDisabledAsync();
        await Expect(ui.Page.GetByText("Cleanup handler failed")).ToHaveCountAsync(0);
    });

    [Fact]
    public Task ARefusedBuild_ReturnsToTheBuildButton() => RunAsync(async ui =>
    {
        var dialogs = new List<string>();
        ui.Page.Dialog += (_, dialog) => { dialogs.Add(dialog.Message); _ = dialog.AcceptAsync(); };
        await ui.StartBuildAsync();
        await FailAsync(ui, "start-build", "a build is already in progress");
        await Expect(ui.BuildIso).ToBeEnabledAsync();
        Assert.Equal("Build could not start: a build is already in progress", Assert.Single(dialogs));
    });

    [Fact]
    public Task AnOutputCheckThatCannotRun_DoesNotLockTheBuildButton() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        await FailAsync(ui, "load-profile", "x");  // says nothing about the output
        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await FailAsync(ui, "validate-output", "x");
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Fact]
    public Task AFailedCleanupStart_OffersARetry() => RunAsync(async ui =>
    {
        await ui.FinishBuildAsync(@"D:\out.iso");
        await ui.Button("Clean up scratch directory").ClickAsync();
        await FailAsync(ui, "start-cleanup", "no powershell");
        await Expect(ui.Button("Retry cleanup")).ToBeEnabledAsync();
    });

    [Fact]
    public Task AFailedOpenFolder_IsReportedOnTheCompleteCard() => RunAsync(async ui =>
    {
        await ui.FinishBuildAsync(@"D:\out.iso");
        await ui.Button("Open output folder").ClickAsync();
        await FailAsync(ui, "open-folder", @"directory does not exist: D:\");
        await Expect(ui.Page.GetByText(@"directory does not exist: D:\")).ToBeVisibleAsync();
    });

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task ARefusedBuild_StillOffersTheCleanupOfTheLastOne(bool mounted) => RunAsync(async ui =>
    {
        ui.Page.Dialog += (_, dialog) => _ = dialog.AcceptAsync();
        var cleanUp = ui.Button("⚠ Run cleanup automatically");
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        if (!mounted) await ui.UnmountedAsync();
        await ui.SendAsync("build-error", new { message = "disk full", leftover = UiPage.Leftover });
        if (mounted)
        {
            await ui.Button("Back to build").ClickAsync();
            await ui.SendAsync("validated-output", new { path = UiPage.AutoOutput, valid = true, message = "", exists = false });
        }
        else
        {
            await cleanUp.ClickAsync();
            await ui.SendAsync("cleanup-error", new { message = "a file is in use" });
        }
        await Expect(cleanUp).ToBeEnabledAsync();

        await ui.BuildIso.ClickAsync();
        await Expect(cleanUp).ToHaveCountAsync(0);
        await FailAsync(ui, "start-build", "The output ISO is the source ISO");

        await Expect(cleanUp).ToBeEnabledAsync();
        await Expect(ui.Page.GetByText("install.wim is currently mounted")).ToHaveCountAsync(mounted ? 1 : 0);
        await Expect(ui.Page.GetByText("a file is in use")).ToHaveCountAsync(mounted ? 0 : 1);
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Fact]
    public Task AnIsoCheckThatCannotRun_StopsTheSpinnerAndSaysWhy() => RunAsync(async ui =>
    {
        await ui.BrowseSourceAsync(@"D:\a.iso");
        await FailAsync(ui, "validate-iso", "no powershell");
        await Expect(ui.SourceError).ToHaveTextAsync("no powershell");
        await Expect(ui.IsoStatus).ToHaveTextAsync("No ISO or DVD loaded");
    });

    [Fact]
    public Task ACancelWithAnUnknownEnd_StartsNoCleanup_AndSaysWhy() => RunAsync(async ui =>
    {
        const string why = "Windows cannot say whether everything the build started has ended (The handle is invalid.).";
        await ui.StartBuildAsync();
        await ui.Button("Cancel build & clean up").ClickAsync();
        await FailAsync(ui, "cancel-build", why);
        await ui.SendAsync("build-error", new { message = why, leftover = UiPage.Leftover });
        await FailAsync(ui, "cancel-build", why);

        await Expect(ui.Heading("Build failed")).ToBeVisibleAsync();
        await Expect(ui.Page.GetByText(why)).ToBeVisibleAsync();
        await Expect(ui.Button("⚠ Run cleanup automatically")).ToBeEnabledAsync();
        Assert.Empty(await ui.SentAsync("start-cleanup"));
    });
}
