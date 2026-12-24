using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using Tiny11Options.Launcher.Gui;
using Xunit;

namespace Tiny11Options.Launcher.Tests.Ui;

public class AssetVersionTests
{
    private static string[] AssetUrls(string html)
        => Regex.Matches(html, "(?:href|src)=\"([^\"]+)\"").Select(m => m.Groups[1].Value).ToArray();

    [Fact]
    public void EveryFileThePageLoads_CarriesTheAppVersion_AndNoWrittenOutOne()
    {
        var html = File.ReadAllText(Path.Combine(UiBrowser.RepoRoot, "ui", "index.html"));
        var urls = AssetUrls(html);
        Assert.NotEmpty(urls);
        Assert.All(urls, url => Assert.EndsWith("?v=__APP_VERSION__", url));

        var version = AppVersion.Current().TrimStart('v');
        Assert.All(AssetUrls(AppVersion.StampUrls(html)), url => Assert.EndsWith("?v=" + version, url));
    }
}
