using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

public class SourceStepUiTests : UiTest
{
    public SourceStepUiTests(UiBrowser browser) : base(browser) { }

    [Fact]
    public Task BrowsingToASecondIso_ForgetsTheFirstOnesEdition() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync(@"D:\a.iso");
        await ui.Edition.SelectOptionAsync("6");

        await ui.BrowseSourceAsync(@"D:\b.iso");
        await Expect(ui.Next).ToBeDisabledAsync();
        await Expect(ui.Edition).ToBeDisabledAsync();

        await ui.IsoValidatedAsync(@"D:\b.iso");
        await Expect(ui.Next).ToBeEnabledAsync();
        await Expect(ui.Edition).ToHaveValueAsync("1");
    });

    [Fact]
    public Task ARejectedSecondIso_BlocksNextAndTheBuildStep() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync(@"D:\a.iso");
        await ui.BrowseSourceAsync(@"D:\b.iso");
        await ui.SendAsync("iso-error", new { path = @"D:\b.iso", message = "not a Windows ISO" });

        await Expect(ui.SourceError).ToHaveTextAsync("not a Windows ISO");
        await Expect(ui.IsoStatus).ToHaveTextAsync("No ISO or DVD loaded");
        await Expect(ui.Next).ToBeDisabledAsync();
        await ui.Crumb("build").DispatchEventAsync("click");
        await Expect(ui.Source).ToBeVisibleAsync();
    });

    [Fact]
    public Task ClearingTheSource_SaysItIsRequired_AndChecksNothing() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.EnterAsync(ui.Source, "");

        await Expect(ui.SourceError).ToHaveTextAsync("Source is required.");
        await Expect(ui.IsoStatus).ToHaveTextAsync("No ISO or DVD loaded");
        await Expect(ui.Next).ToBeDisabledAsync();
        await ui.SentOnceAsync("validate-iso");
    });

    [Fact]
    public Task ALateErrorForAnOldIso_IsNotShownAgainstTheNewOne() => RunAsync(async ui =>
    {
        await ui.EnterAsync(ui.Source, @"D:\bad.iso");
        await ui.EnterAsync(ui.Source, @"D:\good.iso");

        await ui.SendAsync("iso-error", new { path = @"D:\bad.iso", message = @"ISO not found: D:\bad.iso" });
        await Expect(ui.SourceError).ToBeEmptyAsync();
        await Expect(ui.IsoStatus).ToContainTextAsync("Mounting iso...");

        await ui.IsoValidatedAsync(@"D:\good.iso");
        await Expect(ui.Next).ToBeEnabledAsync();
    });

    [Fact]
    public Task RestoringTheDefaultScratchPath_DoesNotWaitForTheOldCheck() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.EnterAsync(ui.Scratch, @"\\deadserver\share\x");
        await Expect(ui.Next).ToBeDisabledAsync();

        await ui.EnterAsync(ui.Scratch, "");
        await Expect(ui.Scratch).ToHaveValueAsync(UiPage.AutoScratch);
        await Expect(ui.Next).ToBeEnabledAsync();
    });

    [Fact]
    public Task TheSuggestedIso_StaysInDocumentsForTheDefaultScratchFolder_AndFollowsAChosenOne() => RunAsync(async ui =>
    {
        await Expect(ui.Output).ToHaveValueAsync(UiPage.OutputFolder + @"\tiny11.iso");
        await ui.Page.Locator("#core-mode").CheckAsync();
        await Expect(ui.Output).ToHaveValueAsync(UiPage.OutputFolder + @"\tiny11core.iso");

        await ui.EnterAsync(ui.Scratch, @"E:\big\my-scratch");
        await Expect(ui.Output).ToHaveValueAsync(@"E:\big\tiny11core.iso");
        await ui.EnterAsync(ui.Scratch, "");
        await Expect(ui.Output).ToHaveValueAsync(UiPage.OutputFolder + @"\tiny11core.iso");
    });

    private const string OutputProblem = "Directory not writable";

    private static Task OutputIsBadAsync(UiPage ui, string path)
        => ui.SendAsync("validated-output", new { path, valid = false, message = OutputProblem });

    // To Step 3, where the suggested path gets its first check, and back with a bad answer.
    private static async Task BackWithABadOutputAsync(UiPage ui)
    {
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        await OutputIsBadAsync(ui, UiPage.AutoOutput);
        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await ui.Crumb("source").ClickAsync();
        await Expect(ui.Page.GetByText(OutputProblem)).ToBeVisibleAsync();
        await Expect(ui.Next).ToBeDisabledAsync();
    }

    [Theory]
    [InlineData(false, @"E:\tiny11.iso")]
    [InlineData(true, UiPage.OutputFolder + @"\tiny11core.iso")]
    public Task ANewSuggestedIso_DropsTheErrorOfTheOldOne_AndIsCheckedOnStep3(bool byCoreMode, string expected) => RunAsync(async ui =>
    {
        await BackWithABadOutputAsync(ui);
        if (byCoreMode) await ui.Page.Locator("#core-mode").CheckAsync();
        else
        {
            await ui.EnterAsync(ui.Scratch, @"E:\build");
            await ui.SendAsync("validated-scratch", new { path = @"E:\build", valid = true, message = "" });
        }
        await Expect(ui.Output).ToHaveValueAsync(expected);
        await Expect(ui.Page.GetByText(OutputProblem)).ToHaveCountAsync(0);
        await Expect(ui.Next).ToBeEnabledAsync();

        await ui.Crumb("build").ClickAsync();
        Assert.Equal(expected, (await ui.SentAsync("validate-output"))[^1]["path"]!.ToString());
        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await ui.OutputIsFineAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Fact]
    public Task ALateAnswerForTheOldSuggestedIso_NeitherBlocksNorCountsForTheNewOne() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Crumb("build").ClickAsync();
        await ui.Crumb("source").ClickAsync();
        await Expect(ui.Next).ToBeDisabledAsync();  // the check still runs

        await ui.Page.Locator("#core-mode").CheckAsync();
        await Expect(ui.Next).ToBeEnabledAsync();
        await OutputIsBadAsync(ui, UiPage.AutoOutput);
        await Expect(ui.Page.GetByText(OutputProblem)).ToHaveCountAsync(0);
        await Expect(ui.Next).ToBeEnabledAsync();

        await ui.Crumb("build").ClickAsync();
        await ui.SendAsync("validated-output", new { path = UiPage.AutoOutput, valid = true, message = "", exists = false });
        await Expect(ui.BuildIso).ToBeDisabledAsync();
        await ui.OutputIsFineAsync();
        await Expect(ui.BuildIso).ToBeEnabledAsync();
    });

    [Fact]
    public Task TheSameSuggestedIsoAgain_KeepsItsError() => RunAsync(async ui =>
    {
        await BackWithABadOutputAsync(ui);
        await ui.EnterAsync(ui.Scratch, "");  // restores the default folder, and with it the same ISO
        await Expect(ui.Scratch).ToHaveValueAsync(UiPage.AutoScratch);
        await Expect(ui.Output).ToHaveValueAsync(UiPage.AutoOutput);
        await Expect(ui.Page.GetByText(OutputProblem)).ToBeVisibleAsync();
        await Expect(ui.Next).ToBeDisabledAsync();
    });

    [Fact]
    public Task AnIsoTheUserTyped_KeepsItsPathAndItsError() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.EnterAsync(ui.Output, @"D:\mine.iso");
        await OutputIsBadAsync(ui, @"D:\mine.iso");
        await ui.Page.Locator("#core-mode").CheckAsync();
        await ui.EnterAsync(ui.Scratch, @"E:\build");
        await ui.SendAsync("validated-scratch", new { path = @"E:\build", valid = true, message = "" });
        await Expect(ui.Output).ToHaveValueAsync(@"D:\mine.iso");
        await Expect(ui.Page.GetByText(OutputProblem)).ToBeVisibleAsync();
        await Expect(ui.Next).ToBeDisabledAsync();
    });

    [Fact]
    public Task TheFastBuildHint_SaysWhatHappensToTheOtherEditions() => RunAsync(async ui =>
    {
        var hint = ui.Page.Locator("label:has(#fast-build) + .hint");
        await Expect(hint).ToHaveTextAsync("Builds about 25–40 minutes faster. The finished ISO is about 2 GB larger, usually 7–8 GB. " +
            "The Windows you install works the same. Good for testing in a virtual machine. " +
            "Fast build changes only the edition you choose: every other edition in the ISO keeps all its apps.");
        // A Core ISO holds one edition in both ways.
        await ui.Page.Locator("#core-mode").CheckAsync();
        await Expect(hint).ToHaveTextAsync("Builds about 15–30 minutes faster. The finished ISO is a little larger and still holds only the edition you chose. " +
            "Good for testing in a virtual machine.");
    });
}
