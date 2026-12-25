using System;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using Tiny11Options.Launcher.Headless;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class HeadlessPathsTests
{
    // Paths are built with Path.Combine, so these tests say the same on every OS.
    private static readonly string Caller = Path.Combine(Path.GetTempPath(), "caller");
    private static readonly string DefaultScratch = Path.Combine(Path.GetTempPath(), "docs", "tiny11_outputs", "tiny11-0a1b2c3d");
    private static readonly string DefaultOutput = Path.Combine(Path.GetTempPath(), "docs", "tiny11_outputs", "tiny11.iso");

    private static string In(params string[] parts) => Path.Combine(parts.Prepend(Caller).ToArray());

    // Every run ends up with -NonInteractive; when the caller did not give it, it comes last.
    // The tests below are about the paths, so it is checked here and taken off.
    private static string[] Resolve(params string[] args)
    {
        var result = HeadlessPaths.Resolve(args, Caller, DefaultScratch, DefaultOutput).Args;
        if (args.Contains("-NonInteractive")) return result;
        Assert.Equal("-NonInteractive", result[^1]);
        return result[..^1];
    }

    [Theory]
    [InlineData("-NonInteractive")]
    [InlineData("-noninteractive")]
    [InlineData("-Non")]
    [InlineData("-NonInteractive:$true")]
    public void NonInteractive_IsNotAddedTwice(string given)
    {
        var result = HeadlessPaths.Resolve(new[] { given }, Caller, DefaultScratch, DefaultOutput).Args;
        Assert.Single(result, a => a.StartsWith("-non", StringComparison.OrdinalIgnoreCase));
    }

    [Fact]
    public void WhatCancelNeeds_ComesBackToo()
    {
        var r = HeadlessPaths.Resolve(new[] { "-Source", "w.iso", "-ScratchDir", "work" }, Caller, DefaultScratch, DefaultOutput);
        Assert.Equal(In("work"), r.ScratchDir);
        Assert.Equal(In("w.iso"), r.Source);

        var none = HeadlessPaths.Resolve(Array.Empty<string>(), Caller, DefaultScratch, DefaultOutput);
        Assert.Equal(DefaultScratch, none.ScratchDir);
        Assert.Null(none.Source);
    }

    [Fact]
    public void MissingScratchAndOutput_GetTheDefaultsOfTheUi()
    {
        var iso = In("w.iso");
        Assert.Equal(
            new[] { "-NonInteractive", "-Source", iso, "-Edition", "Windows 11 Pro", "-ScratchDir", DefaultScratch, "-OutputPath", DefaultOutput },
            Resolve("-NonInteractive", "-Source", iso, "-Edition", "Windows 11 Pro"));
    }

    [Fact]
    public void RelativePaths_AreResolvedAgainstTheCallersDirectory()
    {
        Assert.Equal(
            new[] { "-Source", In("w.iso"), "-Config", In("sub", "p.json"), "-ScratchDir", In("work"), "-OutputPath", In("out.iso") },
            Resolve("-Source", "w.iso", "-Config", Path.Combine("sub", "p.json"), "-ScratchDir", "work", "-OutputPath", "out.iso"));
    }

    [Fact]
    public void AbsolutePaths_AreNotChanged()
    {
        var other = Path.Combine(Path.GetTempPath(), "elsewhere", "x.iso");
        var result = Resolve("-Source", other, "-ScratchDir", DefaultScratch, "-OutputPath", other);
        Assert.Equal(new[] { "-Source", other, "-ScratchDir", DefaultScratch, "-OutputPath", other }, result);
    }

    [Fact]
    public void OnlyScratchGiven_TheIsoGoesIntoIt_AsInV1031()
    {
        // A relative one starts at the caller's folder, and so does the ISO path made from it.
        var result = Resolve("-ScratchDir", Path.Combine("builds", "work"));
        Assert.Equal(new[] { "-ScratchDir", In("builds", "work"), "-OutputPath", In("builds", "work", "tiny11.iso") }, result);
    }

    [Fact]
    public void ScratchAndOutputGiven_TheOutputWins()
    {
        var result = Resolve("-ScratchDir", "work", "-OutputPath", "out.iso");
        Assert.Equal(new[] { "-ScratchDir", In("work"), "-OutputPath", In("out.iso") }, result);
    }

    [Fact]
    public void AnEmptyScratch_CountsAsNotGiven()
    {
        var result = Resolve("-ScratchDir", "");
        Assert.Equal(new[] { "-ScratchDir", DefaultScratch, "-OutputPath", DefaultOutput }, result);
    }

    [Theory]
    [InlineData("E")]
    [InlineData("e:")]
    [InlineData(@"E:\")]
    public void DriveLetterSource_IsLeftAlone(string drive)
    {
        Assert.Equal(drive, Resolve("-Source", drive)[1]);
    }

    [Theory]
    [InlineData("-outputpath")]
    [InlineData("-OUTPUTPATH")]
    [InlineData("-Output")]
    public void NamesIgnoreCaseAndMayBeAbbreviated(string name)
    {
        var result = Resolve(name, "my.iso");
        Assert.Equal(new[] { name, In("my.iso"), "-ScratchDir", DefaultScratch }, result);
    }

    [Fact]
    public void AnAmbiguousAbbreviation_IsLeftForPowerShellToReport()
    {
        // -Out could be -OutputPath, -OutVariable or -OutBuffer.
        Assert.Equal(new[] { "-Out", "my.iso" }, Resolve("-Out", "my.iso").Take(2));
    }

    [Fact]
    public void NameColonValue_IsOneArgument()
    {
        var result = Resolve("-OutputPath:my.iso", "-FastBuild");
        Assert.Equal(new[] { "-OutputPath:" + In("my.iso"), "-FastBuild", "-ScratchDir", DefaultScratch }, result);
    }

    [Fact]
    public void ValuesWithoutAName_FillTheParametersInOrder()
    {
        // Source, Config, ImageIndex, Edition, ScratchDir, OutputPath; -Config is taken by name.
        var result = Resolve("w.iso", "-Config", "p.json", "6", "Pro", "work", "out.iso", "-NonInteractive");
        Assert.Equal(new[] { In("w.iso"), "-Config", In("p.json"), "6", "Pro", In("work"), In("out.iso"), "-NonInteractive" }, result);
    }

    [Fact]
    public void ASwitch_DoesNotSwallowTheNextArgument()
    {
        var result = Resolve("-FastBuild", "w.iso");
        Assert.Equal(new[] { "-FastBuild", In("w.iso") }, result.Take(2));
    }

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    public void AnEmptyValue_CountsAsNotGiven(string empty)
    {
        // The script reads "" as "use the default", and its default is the folder that is deleted.
        var result = Resolve("-ScratchDir", empty, "-OutputPath", empty);
        Assert.Equal(new[] { "-ScratchDir", DefaultScratch, "-OutputPath", DefaultOutput }, result);
    }

    [Fact]
    public void ATrailingSeparator_IsDropped()
    {
        Assert.Equal(In("my work"), Resolve("-ScratchDir", "my work" + Path.DirectorySeparatorChar)[1]);
        Assert.Equal(In("w.iso"), Resolve("-Source", "w.iso" + Path.DirectorySeparatorChar)[1]);
        Assert.Equal(In("p.json"), Resolve("-Config", "p.json" + Path.DirectorySeparatorChar)[1]);
    }

    [Fact]
    public void ATrailingSeparator_OfTheOutputPath_IsKept()
    {
        // It says that this is a folder. The script refuses one, and without the separator it would write a file of that name.
        Assert.Equal(In("my isos") + Path.DirectorySeparatorChar, Resolve("-OutputPath", "my isos" + Path.DirectorySeparatorChar)[1]);
        Assert.Equal("-OutputPath:" + In("new") + Path.DirectorySeparatorChar, Resolve("-OutputPath:new" + Path.DirectorySeparatorChar)[0]);
        Assert.Equal(In("new", "x.iso"), Resolve("-OutputPath", Path.Combine("new", "x.iso"))[1]);
    }

    [Fact]
    public void OtherValues_AreNotTouched()
    {
        var result = Resolve("-Edition", "w.iso", "-ImageIndex", "6");
        Assert.Equal(new[] { "-Edition", "w.iso", "-ImageIndex", "6" }, result.Take(4));
    }

    [Fact]
    public void ParameterLists_MatchTheParamBlockOfTheScript()
    {
        using var stream = typeof(HeadlessPaths).Assembly.GetManifestResourceStream("tiny11maker.ps1");
        Assert.NotNull(stream);
        var script = new StreamReader(stream!).ReadToEnd();
        var block = Regex.Match(script, @"\[CmdletBinding\(\)\]\s*param\((.*?)\r?\n\)", RegexOptions.Singleline).Groups[1].Value;
        var declared = Regex.Matches(block, @"\[(\w+)\]\$(\w+)").Select(m => (Type: m.Groups[1].Value, Name: m.Groups[2].Value)).ToArray();

        Assert.Equal(declared.Where(p => p.Type != "switch").Select(p => p.Name), HeadlessPaths.ValueParameters);
        Assert.Equal(declared.Where(p => p.Type == "switch").Select(p => p.Name), HeadlessPaths.SwitchParameters);
    }
}
