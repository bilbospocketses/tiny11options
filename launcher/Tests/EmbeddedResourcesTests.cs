using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Xml.Linq;
using Tiny11Options.Launcher.Extraction;
using Tiny11Options.Launcher.Headless;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class EmbeddedResourcesTests
{
    private static readonly Lazy<string> RepoRoot = new(FindRepoRoot);

    private static string FindRepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        // Path.Exists (not Directory.Exists): .git is a regular file (a "gitdir:" pointer)
        // inside a linked worktree, and a directory in a normal checkout. Either marks the root.
        while (dir != null && !Path.Exists(Path.Combine(dir.FullName, ".git")))
            dir = dir.Parent;
        if (dir is null)
            throw new InvalidOperationException(
                ".git directory not found walking up from " + AppContext.BaseDirectory);
        return dir.FullName;
    }

    [Fact]
    public void ExtractTo_WritesNamedResourceToTargetDir()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"tiny11-test-{Guid.NewGuid():N}");
        try
        {
            EmbeddedResources.ExtractTo(tempDir, new[] { "test-fixture.txt" });

            var written = Path.Combine(tempDir, "test-fixture.txt");
            Assert.True(File.Exists(written), $"Expected {written} to exist");
            Assert.Equal("hello from embedded resource", File.ReadAllText(written).Trim());
        }
        finally
        {
            if (Directory.Exists(tempDir)) Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public void ExtractTo_ThrowsOnUnknownResourceName()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"tiny11-test-{Guid.NewGuid():N}");
        try
        {
            var ex = Assert.Throws<FileNotFoundException>(
                () => EmbeddedResources.ExtractTo(tempDir, new[] { "does-not-exist.txt" }));
            Assert.Contains("does-not-exist.txt", ex.Message);
        }
        finally
        {
            if (Directory.Exists(tempDir)) Directory.Delete(tempDir, recursive: true);
        }
    }

    [Theory]
    [InlineData("tiny11maker.ps1")]
    [InlineData("autounattend.template.xml")]
    [InlineData("src/Tiny11.Iso.psm1")]
    [InlineData("src/Tiny11.PostBoot.psm1")]
    [InlineData("ui/index.html")]
    public void RealResource_IsEmbedded(string logicalName)
    {
        var asm = typeof(EmbeddedResources).Assembly;
        using var stream = asm.GetManifestResourceStream(logicalName);
        Assert.NotNull(stream);
        Assert.True(stream!.Length > 0, $"{logicalName} stream is empty");
    }

    // B9 (regression guard for b35d73a): `Tiny11.PostBoot.psm1` was added to the csproj and
    // to the import chain, but not to the headless runner's own list of files to extract, so
    // headless builds shipped with no cleanup task installed. That list is gone: headless and
    // windowed runs extract the same files, `ResourceFiles.Scripts()`. These two tests assert
    // that this is every single-file `<EmbeddedResource>` of the csproj, and nothing else.
    private const string TestFixture = "test-fixture.txt";

    private static IReadOnlyList<string> ReadCsprojSingleFileLogicalNames()
    {
        var csprojPath = Path.Combine(RepoRoot.Value, "launcher", "tiny11options.Launcher.csproj");
        Assert.True(File.Exists(csprojPath), $"csproj not found at {csprojPath}");

        var doc = XDocument.Load(csprojPath);
        // Only single-file entries (those with a child <LogicalName>) -- skip
        // the wildcard globs (..\ui\**\*, ..\catalog\**\*, Resources\test-fixture.txt
        // which has its own structure) because those entries fan out at build time.
        var names = doc.Descendants()
            .Where(e => e.Name.LocalName == "EmbeddedResource")
            .Select(e =>
            {
                var logical = e.Elements().FirstOrDefault(c => c.Name.LocalName == "LogicalName");
                if (logical != null) return logical.Value;
                // Resources\test-fixture.txt has no <LogicalName> child; embedded name is the include path.
                var include = e.Attribute("Include")?.Value ?? string.Empty;
                return include.Replace("\\", "/");
            })
            // Filter out wildcard globs (have * in the Include) and MSBuild
            // metadata templates (have %(RecursiveDir)%(Filename)%(Extension)
            // in the LogicalName). Both fan out at build time into concrete
            // resources whose names we don't need to enumerate in this list --
            // RealResource_IsEmbedded covers a sample (ui/index.html) and the
            // ExtractTo path catches missing files at runtime.
            .Where(n => !string.IsNullOrEmpty(n) && !n.Contains("*") && !n.Contains("%("))
            .ToList();
        return names;
    }

    [Fact]
    public void EveryCsprojSingleFileResource_IsExtracted()
    {
        var extracted = ResourceFiles.Scripts().Keys.ToHashSet(StringComparer.Ordinal);
        var names = ReadCsprojSingleFileLogicalNames();
        Assert.Contains("src/Tiny11.PostBoot.psm1", names);
        Assert.DoesNotContain(names, n => n != TestFixture && !extracted.Contains(n));
    }

    [Fact]
    public void EveryExtractedFile_IsNamedInTheCsprojOrInTheCatalogFolder()
    {
        var names = ReadCsprojSingleFileLogicalNames().ToHashSet(StringComparer.Ordinal);
        Assert.DoesNotContain(ResourceFiles.Scripts().Keys, n => !n.StartsWith("catalog/") && !names.Contains(n));
    }
}
