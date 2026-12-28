using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// What the page and the log get from a build or cleanup process, with a scripted child.
public sealed class BuildHandlersChildTests : IAsyncLifetime
{
    private readonly string _dir = Directory.CreateTempSubdirectory("tiny11-child-test-").FullName;
    private readonly FakeStarter _starter = new();
    private readonly ActivityGate _gate = new();
    private readonly List<JsonNode> _sent = new();
    private readonly BuildHandlers _build;
    private readonly CleanupHandlers _cleanup;

    public BuildHandlersChildTests()
    {
        var bridge = new Bridge(Array.Empty<IBridgeHandler>());
        bridge.MessageToJs += json => _sent.Add(JsonNode.Parse(json)!);
        _build = new BuildHandlers(bridge, _dir, _gate, _starter);
        _cleanup = new CleanupHandlers(bridge, _dir, _gate, _starter);
    }

    public async Task DisposeAsync()
    {
        // A build that still runs rightly keeps its log open, and Windows does not delete an open file.
        foreach (var child in _starter.Children) child.ExitIfRunning();
        await (Task)typeof(BuildHandlers).GetField("_finishing", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(_build)!;
        await _cleanup.Running;
        Assert.False(_build.IsBuilding);

        // Linux would delete it all the same, so ask: this fails while anything has the log open.
        var log = Path.Combine(_dir, "tiny11build.log");
        if (File.Exists(log)) new FileStream(log, FileMode.Open, FileAccess.ReadWrite, FileShare.None).Dispose();
        Directory.Delete(_dir, recursive: true);
    }

    public Task InitializeAsync() => Task.CompletedTask;

    private string[] SentTypes => _sent.Select(m => m["type"]!.ToString()).ToArray();
    private string LastMessage => _sent[^1]["payload"]!["message"]!.ToString();
    private string LogText => File.ReadAllText(Path.Combine(_dir, "tiny11build.log"));

    private Task<BridgeMessage?> StartBuildAsync(bool core = false, bool log = true) => _build.HandleAsync("start-build", new JsonObject
    {
        ["source"] = @"D:\win.iso", ["outputIso"] = @"D:\out.iso", ["scratchDir"] = _dir, ["edition"] = 1,
        ["coreMode"] = core, ["logBuildOutput"] = log,
    });

    private Task<BridgeMessage?> StartCleanupAsync() => _cleanup.HandleAsync("start-cleanup", new JsonObject
    {
        ["mountDir"] = @"D:\s\mount", ["sourceDir"] = @"D:\s\source",
    });

    [Fact]
    public async Task ABuildEndsWithTheLauncher_AndACleanupDoesNot()
    {
        await StartBuildAsync();
        Assert.True(_starter.Child.EndsWithLauncher);
        _starter.Child.Exit(0);
        await StartCleanupAsync();
        Assert.False(_starter.Child.EndsWithLauncher);
    }

    [Theory]
    [InlineData(0, "", "Build process exited with code 0 and no output")]
    [InlineData(1, "Import-Module : not found\r\n", "Import-Module : not found")]
    public async Task ABuildThatEndsWithoutAFinalMarker_IsAnError_WhateverItsExitCode(int code, string stderr, string message)
    {
        await StartBuildAsync();
        _starter.Child.Exit(code, stderr);
        Assert.Equal(new[] { "build-error" }, SentTypes);
        Assert.Equal(message, LastMessage);
        Assert.False(_build.IsBuilding);
    }

    [Fact]
    public async Task AFinalMarker_IsTheOnlyResult()
    {
        await StartBuildAsync();
        _starter.Child.Stdout("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""");
        _starter.Child.Exit(1, "noise");
        Assert.Equal(new[] { "build-complete" }, SentTypes);
    }

    [Fact]
    public async Task EveryOtherLine_GoesToTheLog_AndNotToThePage()
    {
        await StartBuildAsync();
        _starter.Child.Stdout("WARNING: Failed to unload hive SOFTWARE");
        _starter.Child.Stdout("""{"unrelated":1}""");
        _starter.Child.Stdout("42");
        _starter.Child.Stdout("""{"type":"build-progress","payload":{"phase":"copy","step":"Copying","percent":5}}""");
        _starter.Child.Stderr("Access is denied.");
        _starter.Child.Stdout("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""");
        _starter.Child.Exit(0);

        Assert.Equal(new[] { "build-progress", "build-complete" }, SentTypes);
        Assert.Contains("WARNING: Failed to unload hive SOFTWARE", LogText);
        Assert.Contains("""{"unrelated":1}""", LogText);
        Assert.Contains("[copy] 5% Copying", LogText);
        Assert.Contains("[stderr] Access is denied.", LogText);
        Assert.Contains("build completed successfully", LogText);
    }

    [Theory]
    [InlineData("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""", 0, "build-complete")]
    [InlineData("a last word", 1, "build-error")]
    public async Task ALogDriveThatFillsUp_LeavesNoFileOpen_AndCostsNothingElse(string lastLine, int code, string result)
    {
        await StartBuildAsync();
        var log = typeof(BuildHandlers).GetField("_activeLogWriter", BindingFlags.Instance | BindingFlags.NonPublic)!;
        ((StreamWriter)log.GetValue(_build)!).Dispose();
        var drive = new FullDrive();
        log.SetValue(_build, new StreamWriter(drive.Open()) { AutoFlush = true });

        _starter.Child.Stdout(lastLine);
        _starter.Child.Exit(code);

        Assert.True(drive.Closed);
        Assert.Equal(new[] { result }, SentTypes);
        Assert.Empty(Directory.GetFiles(_dir, "build-config-*.json"));
        Assert.Equal("build-started", (await StartBuildAsync())!.Type);
    }

    [Fact]
    public async Task ALogDriveThatIsAlreadyFull_LeavesNoFileOpen_AndTheBuildRuns()
    {
        var drive = new FullDrive();
        _build.OpenLogFile = (_, _) => drive.Open();

        Assert.Equal("build-started", (await StartBuildAsync())!.Type);
        Assert.True(drive.Closed);
        Assert.Contains("There is not enough space on the disk.", Assert.Single(_sent)["payload"]!["step"]!.ToString());
        _starter.Child.Stdout("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""");
        _starter.Child.Exit(0);
        Assert.Equal(new[] { "build-progress", "build-complete" }, SentTypes);
    }

    // What the page gets as the place of the log.
    private string? LogPathSent => _sent[^1]["payload"]!["logPath"]?.ToString();
    private const string Failed = """{"type":"build-error","payload":{"message":"disk full"}}""";

    [Theory]
    [InlineData(Failed)]
    [InlineData("""{"type":"build-error","payload":{"message":"disk full","logPath":null}}""")]
    [InlineData("""{"type":"build-error"}""")]
    [InlineData(null)]  // it ends without a word
    public async Task AFailedBuild_SaysWhereItsLogIs(string? marker)
    {
        await StartBuildAsync();
        if (marker is not null) _starter.Child.Stdout(marker);
        _starter.Child.Exit(1);
        Assert.Equal(new[] { "build-error" }, SentTypes);
        Assert.Equal(Path.Combine(_dir, "tiny11build.log"), LogPathSent);
    }

    [Fact]
    public async Task AFailedBuildWithALogOfItsOwn_NamesThatOne()
    {
        await StartBuildAsync(core: true);
        _starter.Child.Stdout("""{"type":"build-error","payload":{"message":"x","logPath":"D:\\s\\tiny11-core-build.log"}}""");
        Assert.Equal(@"D:\s\tiny11-core-build.log", LogPathSent);
    }

    [Theory]
    [InlineData(Failed)]
    [InlineData(null)]
    public async Task WithoutALog_NoneIsNamed(string? marker)
    {
        // First a build that has one, which the second one must not name.
        await StartBuildAsync();
        _starter.Child.Exit(1);
        await StartBuildAsync(log: false);
        if (marker is not null) _starter.Child.Stdout(marker);
        _starter.Child.Exit(1);
        Assert.Null(LogPathSent);

        _build.OpenLogFile = (_, _) => throw new IOException("no");
        await StartBuildAsync();
        if (marker is not null) _starter.Child.Stdout(marker);
        _starter.Child.Exit(1);
        Assert.Null(LogPathSent);
    }

    [Fact]
    public async Task TheBuildConfig_IsDeletedWhenTheBuildEnds()
    {
        await StartBuildAsync();
        Assert.Single(Directory.GetFiles(_dir, "build-config-*.json"));
        _starter.Child.Exit(1);
        Assert.Empty(Directory.GetFiles(_dir, "build-config-*.json"));
    }

    [Fact]
    public async Task ACancel_AnswersAfterTheBuildHasEnded()
    {
        await StartBuildAsync();
        var wasRunningAtStop = false;
        _starter.Child.OnStop = () => wasRunningAtStop = _build.IsBuilding;

        var reply = await _build.HandleAsync("cancel-build", null);
        Assert.True(wasRunningAtStop);
        Assert.False(_build.IsBuilding);
        Assert.Equal("build-error", reply!.Type);
        Assert.Contains("cancelled by user", reply.Payload!["message"]!.ToString());  // spelling: allow
        Assert.Empty(_sent);
        Assert.Equal("build-started", (await StartBuildAsync())!.Type);
    }

    [Fact]
    public async Task ABuildThatCannotBeStopped_IsNotReportedAsCanceled_AndCanStillFinish()
    {
        await StartBuildAsync();
        _starter.Child.CanBeStopped = false;
        var cancel = _build.HandleAsync("cancel-build", null);
        Assert.True(cancel.IsCompleted, "It must not wait for a build that will not end.");
        var reply = await cancel;
        Assert.Equal("handler-error", reply!.Type);
        Assert.Equal("cancel-build", reply.Payload!["requestType"]!.ToString());
        Assert.True(_build.IsBuilding);

        _starter.Child.Stdout("""{"type":"build-error","payload":{"message":"disk full"}}""");
        Assert.Equal("disk full", LastMessage);
    }

    private (string Mount, string Source) MakeWorkFolders(bool core)
    {
        var (mount, source) = core ? ("mount", "source") : ("scratchdir", "tiny11");
        foreach (var name in new[] { mount, source })
        {
            Directory.CreateDirectory(Path.Combine(_dir, name));
            File.WriteAllText(Path.Combine(_dir, name + ".tiny11"), "");
        }
        return (Path.Combine(_dir, mount), Path.Combine(_dir, source));
    }

    private static (string?, string?) LeftoverIn(JsonNode? payload) => (payload?["leftover"]?["mountDir"]?.ToString(), payload?["leftover"]?["sourceDir"]?.ToString());

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ACancelDuringTheCopy_NamesTheFoldersThatAreLeft(bool core)
    {
        // Nothing has been mounted yet, so the build itself has never mentioned them.
        await StartBuildAsync(core);
        Assert.Null(_build.Leftover);
        var folders = MakeWorkFolders(core);
        _starter.Child.Stdout("""{"type":"build-progress","payload":{"phase":"copy","step":"Copying","percent":5}}""");

        var reply = await _build.HandleAsync("cancel-build", null);
        Assert.Equal(folders, LeftoverIn(reply!.Payload));
        Assert.Equal(folders, _build.Leftover);
    }

    [Theory]
    [InlineData("build-error", false)]
    [InlineData("build-complete", false)]
    [InlineData(null, true)]
    public async Task EveryResultOfABuild_SaysWhatIsLeft(string? marker, bool core)
    {
        await StartBuildAsync(core);
        var folders = MakeWorkFolders(core);
        if (marker is not null) _starter.Child.Stdout($$$"""{"type":"{{{marker}}}","payload":{"message":"x"}}""");
        _starter.Child.Exit(1);
        Assert.Equal(folders, LeftoverIn(_sent[^1]["payload"]));
    }

    [Fact]
    public async Task WithoutAMarkerOrWithoutTheFolder_NothingIsLeft()
    {
        // The cleanup script deletes only folders with a marker, and refuses when there is no folder.
        await StartBuildAsync();
        Directory.CreateDirectory(Path.Combine(_dir, "tiny11"));
        File.WriteAllText(Path.Combine(_dir, "scratchdir.tiny11"), "");
        Directory.CreateDirectory(Path.Combine(_dir, "source"));  // Core's, in a Standard build
        File.WriteAllText(Path.Combine(_dir, "source.tiny11"), "");
        var reply = await _build.HandleAsync("cancel-build", null);
        Assert.Null(reply!.Payload!["leftover"]);
        Assert.Null(_build.Leftover);
    }

    [Theory]
    [InlineData("C:\\Users\\Jos\u00e9\\s")]
    [InlineData("C:\\Users\\J\u00fcrgen\\s")]
    [InlineData("C:\\Users\\\u5c71\u7530\\s")]
    [InlineData("C:\\Users\\\ud83d\ude00\\s")]
    public async Task APathInAnAsciiMarker_ArrivesUnchanged(string path)
    {
        // The scripts write every character outside ASCII as \uXXXX, and so does this serializer.
        var line = $$$"""{"type":"build-progress","payload":{"phase":"mount-state","mountActive":true,"mountDir":{{{JsonSerializer.Serialize(path)}}},"sourceDir":"x"}}""";
        Assert.All(line, c => Assert.InRange(c, ' ', '~'));

        await StartBuildAsync();
        _starter.Child.Stdout(line);
        Assert.Equal(path, _sent[^1]["payload"]!["mountDir"]!.ToString());
    }

    [Fact]
    public async Task ASecondCleanup_IsRefusedWhileOneRuns_AndStartsAfresh()
    {
        await StartCleanupAsync();
        Assert.Equal("handler-error", (await StartCleanupAsync())!.Type);
        Assert.Single(_starter.Children);

        _starter.Child.Stdout("""{"type":"cleanup-error","payload":{"message":"REBOOT REQUIRED"}}""");
        _starter.Child.Exit(1);
        Assert.False(await _cleanup.Running);

        // The retry dies before its first marker: that has to be reported too.
        await StartCleanupAsync();
        _starter.Child.Exit(3);
        Assert.Equal(new[] { "cleanup-error", "cleanup-error" }, SentTypes);
        Assert.Equal("Cleanup process exited with code 3 and no output", LastMessage);
    }

    [Fact]
    public async Task ASuccessfulCleanup_SaysSo()
    {
        await StartCleanupAsync();
        _starter.Child.Stdout("""{"type":"cleanup-complete","payload":{"message":"done"}}""");
        _starter.Child.Exit(0);
        Assert.True(await _cleanup.Running);
    }

    [Fact]
    public void TheDismountCommand_DoesNotContainThePath()
    {
        const string iso = "C:\\Win11\u2019;Remove-Item C:\\x;\u2018.iso";
        var psi = BuildHandlers.DismountStartInfo(iso);
        Assert.DoesNotContain("Win11", psi.Arguments);
        Assert.Equal(iso, psi.Environment["TINY11_ISO"]);
    }
}
