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
        await ui.SendAsync("build-error", new { message = "Build canceled by user." });
        await Expect(ui.Heading("Build canceled")).ToBeVisibleAsync();

        await ui.Button("Back to build").ClickAsync();
        await ui.OutputIsFineAsync();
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
        await ui.OutputIsFineAsync();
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
        await ui.OutputIsFineAsync();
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
        await ui.OutputIsFineAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Theory]
    [InlineData("warning", true)]
    [InlineData("warning", false)]
    [InlineData("cleanup-warn", true)]
    public Task WhatTheBuildWarnedAbout_IsOnTheResultCard(string phase, bool succeeded) => RunAsync(async ui =>
    {
        const string warning = "Warning: Failed to unload hive SOFTWARE";
        await ui.StartBuildAsync();
        await ui.SendAsync("build-progress", new { phase, step = warning, percent = 60 });
        await ui.SendAsync("build-progress", new { phase = "iso", step = "Building ISO", percent = 96 });
        if (succeeded) await ui.SendAsync("build-complete", new { outputPath = @"D:\out.iso" });
        else await ui.SendAsync("build-error", new { message = "Boom" });
        await Expect(ui.Page.Locator(".build-warnings li")).ToHaveTextAsync(warning);

        await ui.Button("Back to build").ClickAsync();
        await ui.OutputIsFineAsync();
        await ui.BuildIso.ClickAsync();
        await ui.SendAsync("build-complete", new { outputPath = @"D:\out.iso" });
        await Expect(ui.Page.Locator(".build-warnings")).ToHaveCountAsync(0);
    });

    [Fact]
    public Task ACancelThatFails_LeavesTheBuildRunning_AndCanBeRepeated() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.Button("Cancel build & clean up").ClickAsync();
        await Expect(ui.Button("Cancel build")).ToBeDisabledAsync();
        await ui.SendAsync("handler-error", new { requestType = "cancel-build", message = "The build could not be stopped" });

        await Expect(ui.Page.GetByText("The build could not be stopped")).ToBeVisibleAsync();
        await Expect(ui.Heading("Building tiny11 image...")).ToBeVisibleAsync();
        Assert.Empty(await ui.SentAsync("start-cleanup"));
        await ui.Button("Cancel build").ClickAsync();
        Assert.Equal(2, (await ui.SentAsync("cancel-build")).Count);
        await Expect(ui.Page.GetByText("The build could not be stopped")).ToHaveCountAsync(0);
    });

    [Fact]
    public Task AnImageThatCouldNotBeUnmounted_BringsTheRecoveryCard() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.SendAsync("build-progress", new
        {
            phase = "mount-state", step = "install.wim: saved=False, unmounted=False", percent = 81,
            mountActive = true, mountDir = @"E:\s\scratchdir", sourceDir = @"E:\s\tiny11",
        });
        await ui.SendAsync("build-error", new { message = "The image could not be unmounted" });

        await Expect(ui.Page.GetByText("The image could not be unmounted")).ToBeVisibleAsync();
        await Expect(ui.Page.Locator(".cleanup-cmd")).ToContainTextAsync(@"$mount  = 'E:\s\scratchdir'");
        await ui.Button("⚠ Run cleanup automatically").ClickAsync();
        var cleanup = await ui.SentOnceAsync("start-cleanup");
        Assert.Equal(@"E:\s\scratchdir", cleanup["mountDir"]!.ToString());
        Assert.Equal(@"E:\s\tiny11", cleanup["sourceDir"]!.ToString());
    });

    [Fact]
    public Task AnotherBuildOnThisPc_IsNamedAsTheReason() => RunAsync(async ui =>
    {
        const string busy = "Another tiny11options build is already running on this PC. Wait until it has finished, or cancel it, and then try again.";
        await ui.StartBuildAsync();
        await ui.SendAsync("build-error", new { message = busy });
        await Expect(ui.Heading("Build failed")).ToBeVisibleAsync();
        await Expect(ui.Page.GetByText(busy)).ToBeVisibleAsync();

        await ui.Button("Back to build").ClickAsync();
        await ui.OutputIsFineAsync();
        await ui.BuildIso.ClickAsync();
        await ui.MountedAsync();
        await ui.SendAsync("build-error", new { message = "Boom" });
        await ui.Button("⚠ Run cleanup automatically").ClickAsync();
        await ui.SendAsync("cleanup-error", new { message = busy });
        await Expect(ui.Page.GetByText("Cleanup failed: " + busy)).ToBeVisibleAsync();
        await Expect(ui.Button("Retry cleanup")).ToBeEnabledAsync();
    });

    [Fact]
    public Task ACleanupThatTheLauncherStarted_CannotBeStartedAgain() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.SendAsync("build-error", new { message = "Build canceled by user." });
        await ui.SendAsync("cleanup-progress", new { step = "Removing", percent = 60 });
        await Expect(ui.Button("⚠ Run cleanup automatically")).ToBeDisabledAsync();
    });

    [Fact]
    public Task AnExistingOutputIso_IsPointedOutOnStep3_WithoutBlockingTheBuild() => RunAsync(async ui =>
    {
        var warning = ui.Page.GetByText("The output ISO already exists. This build will replace it.");
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        Assert.Equal(UiPage.AutoOutput, (await ui.SentOnceAsync("validate-output"))["path"]!.ToString());
        await Expect(warning).ToHaveCountAsync(0);
        await ui.SendAsync("validated-output", new { path = UiPage.AutoOutput, valid = true, message = "", exists = true });
        await Expect(warning).ToBeVisibleAsync();

        await ui.BuildIso.ClickAsync();
        await ui.SendAsync("build-complete", new { outputPath = UiPage.AutoOutput });
        await ui.Button("Back to build").ClickAsync();
        Assert.Equal(2, (await ui.SentAsync("validate-output")).Count);
        await ui.SendAsync("validated-output", new { path = UiPage.AutoOutput, valid = true, message = "", exists = false });
        await Expect(ui.BuildIso).ToBeEnabledAsync();
        await Expect(warning).ToHaveCountAsync(0);
    });

    [Fact]
    public Task BuildIso_WaitsForTheCheckOfTheOutputPath_AndForAGoodAnswer() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        await Expect(ui.BuildIso).ToBeDisabledAsync();

        await ui.SendAsync("validated-output", new { path = UiPage.AutoOutput, valid = false, message = "Directory not writable" });
        await Expect(ui.Page.GetByText("Directory not writable")).ToBeVisibleAsync();
        await Expect(ui.BuildIso).ToBeDisabledAsync();

        await ui.OutputIsFineAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    private static Task CopyingAsync(UiPage ui) => ui.SendAsync("build-progress", new { phase = "copy", step = "Copying files", percent = 5 });

    [Theory]
    [InlineData(@"D:\s\scratchdir", @"D:\s\tiny11")]
    [InlineData(@"D:\s\mount", @"D:\s\source")]
    public Task ACancelDuringTheCopy_CleansUpWhatWasCopied(string mountDir, string sourceDir) => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await CopyingAsync(ui);
        await ui.Button("Cancel build & clean up").ClickAsync();
        await ui.SendAsync("build-error", new { message = "Build canceled by user.", leftover = new { mountDir, sourceDir } });

        var cleanup = await ui.SentOnceAsync("start-cleanup");
        Assert.Equal((mountDir, sourceDir), (cleanup["mountDir"]!.ToString(), cleanup["sourceDir"]!.ToString()));
        await ui.SendAsync("cleanup-error", new { message = "a file is in use" });
        // Nothing is mounted, so the folders do not stand in the way of another build.
        await Expect(ui.Button("Retry cleanup")).ToBeEnabledAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
        await ui.Button("Retry cleanup").ClickAsync();
        await ui.SendAsync("cleanup-complete", new { message = "done" });
        await Expect(ui.Page.Locator(".cleanup-cmd")).ToHaveCountAsync(0);
    });

    [Fact]
    public Task ACancelBeforeTheCopy_HasNothingToCleanUp() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.Button("Cancel build & clean up").ClickAsync();
        await ui.SendAsync("build-error", new { message = "Build canceled by user." });
        await Expect(ui.Heading("Build canceled")).ToBeVisibleAsync();
        await Expect(ui.Page.GetByText("Build canceled by user.")).ToHaveCountAsync(0);  // the heading says it
        await Expect(ui.Page.Locator(".wizard-spinner")).ToHaveCountAsync(0);
        Assert.Empty(await ui.SentAsync("start-cleanup"));
        await ui.Button("Back to build").ClickAsync();
        await ui.OutputIsFineAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task ACancelWhileTheIsoIsWritten_NamesTheFileThatStays(bool cleanUp) => RunAsync(async ui =>
    {
        const string partialIso = UiPage.AutoOutput + ".partial";
        var note = ui.Page.GetByText($"An incomplete ISO is still there, and can take up several gigabytes. You can delete it: {partialIso}");
        await ui.StartBuildAsync();
        await ui.SendAsync("build-progress", new { phase = "iso", step = "Creating ISO", percent = 95 });
        await ui.Button(cleanUp ? "Cancel build & clean up" : "Cancel build").ClickAsync();
        await ui.SendAsync("build-error", new { message = "Build canceled by user.", leftover = UiPage.Leftover, partialIso });
        if (cleanUp)
        {
            await ui.SentOnceAsync("start-cleanup");
            await ui.SendAsync("cleanup-complete", new { message = "Cleanup complete." });  // it does not delete that file
        }
        else
        {
            await Expect(ui.Heading("Build canceled")).ToBeVisibleAsync();
        }
        await Expect(note).ToHaveCountAsync(1);
        await Expect(note).ToBeVisibleAsync();

        if (!cleanUp) await ui.Button("Back to build").ClickAsync();
        await ui.OutputIsFineAsync();
        await ui.BuildIso.ClickAsync();  // the next build deletes it
        await ui.SendAsync("build-error", new { message = "Build canceled by user." });
        await Expect(ui.Heading("Build canceled")).ToBeVisibleAsync();
        await Expect(note).ToHaveCountAsync(0);
    });

    [Fact]
    public Task APlainCancelDuringTheCopy_OffersTheCleanup() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await CopyingAsync(ui);
        await ui.Button("Cancel build").ClickAsync();
        await ui.SendAsync("build-error", new { message = "Build canceled by user.", leftover = UiPage.Leftover });
        await Expect(ui.Page.GetByText("The build left its work folders in the scratch directory")).ToBeVisibleAsync();
        await Expect(ui.Page.GetByText("install.wim is currently mounted")).ToHaveCountAsync(0);
        await ui.Button("⚠ Run cleanup automatically").ClickAsync();
        Assert.Equal(UiPage.SourceDir, (await ui.SentOnceAsync("start-cleanup"))["sourceDir"]!.ToString());
    });

    [Fact]
    public Task AFinishedBuildThatLeftNothing_OffersNoCleanup() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.MountedAsync();
        await ui.UnmountedAsync();
        await ui.SendAsync("build-complete", new { outputPath = @"D:\out.iso" });
        await Expect(ui.Heading("Build complete")).ToBeVisibleAsync();
        await Expect(ui.Button("Clean up scratch directory")).ToHaveCountAsync(0);
    });

    [Theory]
    [InlineData(true, @"D:\s\mount", @"D:\s\source")]
    [InlineData(false, @"D:\s\scratchdir", @"D:\s\tiny11")]
    public Task AFinishedBuildThatKeptItsFolders_OffersTheCleanup(bool core, string mountDir, string sourceDir) => RunAsync(async ui =>
    {
        // Core always keeps them. Standard deletes them itself, and says so when it could not.
        if (core) await ui.Page.Locator("#core-mode").CheckAsync();
        await ui.StartBuildAsync();
        Assert.Equal(core, (await ui.SentOnceAsync("start-build"))["coreMode"]!.GetValue<bool>());
        if (!core) await ui.SendAsync("build-progress", new { phase = "cleanup-warn", step = "The scratch files were kept.", percent = 100 });
        await ui.SendAsync("build-complete", new { outputPath = @"D:\out.iso", leftover = new { mountDir, sourceDir } });

        await Expect(ui.Page.Locator(".build-warnings li")).ToHaveCountAsync(core ? 0 : 1);
        await ui.Button("Clean up scratch directory").ClickAsync();
        var cleanup = await ui.SentOnceAsync("start-cleanup");
        Assert.Equal((mountDir, sourceDir), (cleanup["mountDir"]!.ToString(), cleanup["sourceDir"]!.ToString()));
        await ui.SendAsync("cleanup-complete", new { message = "done" });
        await Expect(ui.Button("Clean up scratch directory")).ToBeDisabledAsync();
    });
}
