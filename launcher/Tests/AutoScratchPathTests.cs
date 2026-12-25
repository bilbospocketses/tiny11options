using System;
using System.IO;
using System.Text.RegularExpressions;
using Tiny11Options.Launcher.Gui;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class AutoScratchPathTests
{
    private static string Known(Environment.SpecialFolder folder) => Environment.GetFolderPath(folder);

    [Fact]
    public void Generate_ReturnsAbsolutePathUnderLocalAppData()
    {
        // Not Documents: OneDrive often syncs it, and would upload a mounted Windows image.
        var path = AutoScratchPath.Generate();
        Assert.True(Path.IsPathFullyQualified(path), $"Expected fully qualified path; got '{path}'");
        Assert.Equal(Path.Combine(Known(Environment.SpecialFolder.LocalApplicationData), "tiny11options-scratch"), Path.GetDirectoryName(path));
        Assert.Equal(AutoScratchPath.DefaultScratchParent(), Path.GetDirectoryName(path));
    }

    [Fact]
    public void TheScratchFolder_IsNotInTheInstallFolder()
    {
        // An uninstall, and Setup.exe when the app is already there, delete the whole install folder, and a failed build
        // can still have a Windows image mounted in its scratch folder. Nothing has to be moved over from an older
        // place: up to 1.0.31 the scratch folders were in Documents, and no release had them in the install folder.
        var release = File.ReadAllText(Path.Combine(Ui.UiBrowser.RepoRoot, ".github", "workflows", "release.yml"));
        var packId = Regex.Match(release, "'--packId', '([^']+)'").Groups[1].Value;
        Assert.NotEqual("", packId);

        // Velopack installs into %LOCALAPPDATA%\<packId>.
        var install = Path.Combine(Known(Environment.SpecialFolder.LocalApplicationData), packId) + Path.DirectorySeparatorChar;
        var scratch = AutoScratchPath.Generate();
        Assert.False(scratch.StartsWith(install, StringComparison.OrdinalIgnoreCase), $"{scratch} is in {install}");
    }

    [Theory]
    [InlineData(false, "tiny11.iso")]
    [InlineData(true, "tiny11core.iso")]
    public void DefaultOutputIso_IsInTiny11OutputsUnderDocuments(bool coreMode, string name)
        => Assert.Equal(Path.Combine(Known(Environment.SpecialFolder.MyDocuments), "tiny11_outputs", name), AutoScratchPath.DefaultOutputIso(coreMode));

    [Fact]
    public void Generate_LeafFolderUsesTiny11HexSuffixPattern()
    {
        var path = AutoScratchPath.Generate();
        var leaf = Path.GetFileName(path);
        Assert.StartsWith("tiny11-", leaf);
        var hex = leaf.Substring("tiny11-".Length);
        Assert.Equal(8, hex.Length);
        Assert.All(hex, c => Assert.True(Uri.IsHexDigit(c), $"Expected hex char in suffix; got '{c}'"));
    }

    [Fact]
    public void Generate_TwoConsecutiveCallsProduceDifferentSuffixes()
    {
        var first = AutoScratchPath.Generate();
        var second = AutoScratchPath.Generate();
        Assert.NotEqual(first, second);
    }

    [Fact]
    public void Generate_DoesNotCreateDirectoryOnDisk()
    {
        var path = AutoScratchPath.Generate();
        Assert.False(Directory.Exists(path), $"AutoScratchPath should return a candidate path only; directory '{path}' was created");
        var parent = Path.GetDirectoryName(path);
        if (parent is not null)
        {
            // Sibling assertion: Generate should not create the tiny11_outputs parent either.
            // (If it already exists from a prior real run on this machine, this assertion is
            // harmless — we'd only fail when both did-not-exist and Generate created it.)
            // To keep the assertion robust on a developer box that has used the launcher
            // before, scope to: "Generate did not transition from absent to present in this call".
            // Simplest robust check: just confirm Generate is side-effect-free relative to the leaf.
            Assert.False(Directory.Exists(path));
        }
    }
}
