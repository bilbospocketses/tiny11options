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
}
