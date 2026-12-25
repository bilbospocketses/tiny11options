using System.Threading.Tasks;
using Microsoft.Playwright;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

public class KeyboardUiTests : UiTest
{
    public KeyboardUiTests(UiBrowser browser) : base(browser) { }

    private static ILocator Checkbox(UiPage ui, string name)
        => ui.Page.GetByRole(AriaRole.Checkbox, new() { Name = name, Exact = true });

    private static Task<string> FirstItemNameAsync(UiPage ui)
        => ui.Page.EvaluateAsync<string>("() => { const c = window.__tinyCatalog; return c.items.find(i => i.category === c.categories[0].id).displayName; }");

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public Task Space_TogglesAnItem_AndKeepsTheFocusOnIt(bool fromSearch) => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Next.ClickAsync();
        var name = await FirstItemNameAsync(ui);
        if (fromSearch) await ui.Page.GetByRole(AriaRole.Textbox, new() { Name = "Search across all items" }).FillAsync(name);
        else await ui.Page.Locator(".card").First.PressAsync("Enter");

        var item = Checkbox(ui, name);
        await item.PressAsync("Space");
        await Expect(item).Not.ToBeCheckedAsync();
        await Expect(item).ToBeFocusedAsync();
        await ui.Page.Keyboard.PressAsync("Space");
        await Expect(item).ToBeCheckedAsync();
    });

    [Fact]
    public Task ClickingTheTextOfARow_TogglesItOnce() => RunAsync(async ui =>
    {
        await ui.LoadIsoAsync();
        await ui.Next.ClickAsync();
        await ui.Page.Locator(".card").First.ClickAsync();
        await ui.Page.Locator(".item-desc").First.ClickAsync();
        await Expect(ui.Items.First).Not.ToBeCheckedAsync();
        await ui.Page.Locator(".item-name").First.ClickAsync();
        await Expect(ui.Items.First).ToBeCheckedAsync();
    });

    [Fact]
    public Task TheUpdateDialog_ClosesOnEscape_AndReturnsTheFocus() => RunAsync(async ui =>
    {
        await ui.SendAsync("update-available", new { version = "1.0.32", changelog = "n" });
        await ui.Page.Locator("#update-badge").ClickAsync();
        await Expect(ui.Button("Install")).ToBeFocusedAsync();

        await ui.Page.Keyboard.PressAsync("Escape");
        await Expect(ui.Page.Locator("#update-confirm-modal")).ToBeHiddenAsync();
        Assert.Equal("update-badge", await ui.FocusedAsync());
        Assert.Empty(await ui.SentAsync("apply-update"));
    });

    [Fact]
    public Task TheUpdateDialog_KeepsTheKeyboardOutOfThePageBehindIt() => RunAsync(async ui =>
    {
        await ui.SendAsync("update-available", new { version = "1.0.32", changelog = "n" });
        await ui.Page.Locator("#update-badge").ClickAsync();
        for (var i = 0; i < 6; i++)
        {
            await ui.Page.Keyboard.PressAsync("Tab");
            Assert.True(await ui.Page.EvaluateAsync<bool>(
                "() => document.activeElement === document.body || document.getElementById('update-confirm-modal').contains(document.activeElement)"),
                "Tab reached " + await ui.FocusedAsync());
        }
    });
}
