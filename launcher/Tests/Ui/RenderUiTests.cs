using System.Linq;
using System.Threading.Tasks;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

/// A render replaces the whole step. It must not take away what the user is typing, pressing or focusing.
public class RenderUiTests : UiTest
{
    public RenderUiTests(UiBrowser browser) : base(browser) { }

    // The page in the smallest window, in one that fills a 1920 x 1080 screen at 200%, and in the usual one.
    [Theory]
    [InlineData(624, 441, 2)]
    [InlineData(944, 453, 4)]
    [InlineData(1184, 861, 4)]
    public Task BackAndNext_AreInReach_AndNothingIsCutOffAtTheSide(int width, int height, int cardsInARow) => RunAsync(async ui =>
    {
        await ui.Page.SetViewportSizeAsync(width, height);
        await ui.LoadIsoAsync();
        foreach (var step in new[] { "source", "customize", "build" })
        {
            await ui.Crumb(step).ClickAsync();
            foreach (var button in new[] { "#back-btn", "#next-btn", "#theme-toggle" })
            {
                var box = (await ui.Page.Locator(button).BoundingBoxAsync())!;
                Assert.True(box.X >= 0 && box.Y >= 0 && box.X + box.Width <= width && box.Y + box.Height <= height, $"{button} on {step}");
            }
            var hidden = await ui.Page.EvaluateAsync<int>("() => { const c = document.getElementById('content'); return c.scrollWidth - c.clientWidth; }");
            Assert.True(hidden <= 0, $"{hidden} px of {step} are cut off at the side");
            if (step != "customize") continue;
            var rows = await ui.Page.EvaluateAsync<int[]>("() => [...document.querySelectorAll('.card')].map(c => Math.round(c.getBoundingClientRect().top))");
            Assert.Equal(cardsInARow, rows.Count(top => top == rows[0]));
        }
    });

    [Theory]
    [InlineData("-image.iso", @"D:\out\my-image.iso")]
    [InlineData("", @"D:\out\my")]
    public Task AReplyWhileTyping_KeepsTheText_AndLeavingTheFieldSavesAllOfIt(string typedAfterReply, string expected) => RunAsync(async ui =>
    {
        await ui.BrowseSourceAsync(@"D:\a.iso");
        await ui.Output.ClickAsync();
        await ui.Output.SelectTextAsync();
        await ui.Page.Keyboard.TypeAsync(@"D:\out\my");

        await ui.IsoValidatedAsync(@"D:\a.iso");
        Assert.Empty(await ui.SentAsync("validate-output"));
        await ui.Page.Keyboard.TypeAsync(typedAfterReply);
        await Expect(ui.Output).ToHaveValueAsync(expected);

        await ui.Page.Keyboard.PressAsync("Tab");
        Assert.Equal(expected, (await ui.SentOnceAsync("validate-output"))["path"]!.ToString());
        await ui.SendAsync("validated-output", new { path = expected, valid = true, message = "" });
        await ui.Crumb("build").ClickAsync();
        await Expect(ui.Summary("Output ISO")).ToHaveTextAsync(expected);
    });

    [Fact]
    public Task ACleanupMarkerWhileTyping_KeepsTheScratchPath() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Scratch.ClickAsync();
        await ui.Scratch.SelectTextAsync();
        await ui.Page.Keyboard.TypeAsync(@"E:\scr");
        await ui.SendAsync("cleanup-progress", new { step = "x", percent = 5 });
        await ui.Page.Keyboard.TypeAsync("atch");
        await Expect(ui.Scratch).ToHaveValueAsync(@"E:\scratch");
        Assert.Empty(await ui.SentAsync("validate-scratch"));
    });

    [Fact]
    public Task TheFirstClickAfterEditingAPath_Counts() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Output.ClickAsync();
        await ui.Output.SelectTextAsync();
        await ui.Page.Keyboard.TypeAsync(@"D:\out.iso");

        var fastBuild = ui.Page.Locator("#fast-build");
        var box = (await fastBuild.BoundingBoxAsync())!;
        await ui.Page.Mouse.ClickAsync(box.X + box.Width / 2, box.Y + box.Height / 2);

        await Expect(fastBuild).Not.ToBeCheckedAsync();
        Assert.Equal(@"D:\out.iso", (await ui.SentOnceAsync("validate-output"))["path"]!.ToString());
        await Expect(ui.Next).ToBeDisabledAsync();
    });

    [Fact]
    public Task AProgressMarkerDuringAPress_DoesNotLoseTheClick() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.Button("Cancel build").HoverAsync();
        await ui.Page.Mouse.DownAsync();
        await ui.SendAsync("build-progress", new { phase = "copy", step = "Copying files", percent = 5 });
        await ui.Page.Mouse.UpAsync();

        await ui.SentOnceAsync("cancel-build");
        await Expect(ui.Page.GetByText("Step: Copying files")).ToBeVisibleAsync();
    });

    [Fact]
    public Task TogglingCoreModeWithTheKeyboard_KeepsTheFocus() => RunAsync(async ui =>
    {
        await ui.Page.Locator("#core-mode").FocusAsync();
        await ui.Page.Keyboard.PressAsync("Space");
        await Expect(ui.Page.Locator("#core-mode")).ToBeCheckedAsync();
        Assert.Equal("core-mode", await ui.FocusedAsync());
    });

    [Fact]
    public Task AProgressMarker_KeepsTheFocusOnTheSameButton() => RunAsync(async ui =>
    {
        await ui.StartBuildAsync();
        await ui.Button("Cancel build").FocusAsync();
        await ui.SendAsync("build-progress", new { phase = "copy", step = "Copying files", percent = 5 });
        await Expect(ui.Button("Cancel build")).ToBeFocusedAsync();
    });
}
