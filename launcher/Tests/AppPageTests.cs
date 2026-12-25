using Tiny11Options.Launcher.Gui;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class AppPageTests
{
    [Theory]
    [InlineData("http://app.local/index.html?v=1.0.31", true)]
    [InlineData("https://app.local/index.html", false)]
    [InlineData("http://app.local:8080/index.html", false)]
    [InlineData("http://app.local.evil.example/index.html", false)]
    [InlineData("http://app.local@evil.example/", false)]
    [InlineData("file:///C:/Users/u/Downloads/page.html", false)]
    [InlineData("about:blank", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void OnlyTheAppsOwnPage_IsTrusted(string? url, bool expected) => Assert.Equal(expected, AppPage.IsAppUrl(url));

    [Theory]
    [InlineData("copy", true)]
    [InlineData("paste", true)]
    [InlineData("cut", true)]
    [InlineData("reload", false)]
    [InlineData("back", false)]
    [InlineData("inspectElement", false)]
    [InlineData("other", false)]
    public void TheRightClickMenu_KeepsOnlyTextCommands(string name, bool expected) => Assert.Equal(expected, AppPage.KeepsMenuItem(name));
}
