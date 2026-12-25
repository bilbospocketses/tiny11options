using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class CloseGuardTests
{
    private readonly FakeStarter _starter = new();
    private readonly List<JsonNode> _sent = new();
    private readonly TaskCompletionSource _closed = new();
    private readonly BuildHandlers _build;
    private readonly CloseGuard _guard;
    private bool _answer = true;
    private int _asked;
    private Action _whileAsking = () => { };

    public CloseGuardTests()
    {
        var bridge = new Bridge(Array.Empty<IBridgeHandler>());
        bridge.MessageToJs += json => { lock (_sent) _sent.Add(JsonNode.Parse(json)!); };
        var gate = new ActivityGate();
        _build = new BuildHandlers(bridge, Path.GetTempPath(), gate, _starter);
        var cleanup = new CleanupHandlers(bridge, Path.GetTempPath(), gate, _starter);
        _guard = new CloseGuard(_build, cleanup, bridge, () => { _asked++; _whileAsking(); return _answer; }, _closed.SetResult);
    }

    private string[] SentTypes { get { lock (_sent) return _sent.Select(m => m["type"]!.ToString()).ToArray(); } }

    private async Task StartBuildAsync(bool mounted)
    {
        await _build.HandleAsync("start-build", new JsonObject
        {
            ["source"] = @"D:\win.iso", ["outputIso"] = @"D:\out.iso", ["scratchDir"] = "", ["edition"] = 1, ["coreMode"] = true,
        });
        if (mounted) _starter.Child.Stdout("""{"type":"build-progress","payload":{"phase":"mount-state","mountActive":true,"mountDir":"D:\\s\\mount","sourceDir":"D:\\s\\source"}}""");
    }

    // The guard goes on in the background: it is done when it starts the next child or sends the next message.
    private static async Task UntilAsync(Func<bool> condition)
    {
        while (!condition()) await Task.Delay(10);
    }

    [Fact]
    public void WithoutABuild_TheWindowClosesUnasked()
    {
        Assert.True(_guard.MayClose());
        Assert.Equal(0, _asked);
    }

    [Fact]
    public async Task ANo_KeepsTheWindowAndTheBuild()
    {
        await StartBuildAsync(mounted: true);
        _answer = false;
        Assert.False(_guard.MayClose());
        Assert.True(_build.IsBuilding);
        Assert.Equal(1, _asked);
    }

    [Fact]
    public async Task AYes_CancelsTheBuild_CleansUp_AndThenCloses()
    {
        await StartBuildAsync(mounted: true);
        var build = _starter.Child;
        Assert.False(_guard.MayClose());
        await UntilAsync(() => _starter.Children.Count == 2);

        Assert.True(build.Finished.IsCompleted);
        Assert.Contains("tiny11-cancel-cleanup.ps1", _starter.Child.StartInfo.Arguments);
        Assert.Contains(@"-MountDir D:\s\mount -SourceDir D:\s\source", _starter.Child.StartInfo.Arguments);
        Assert.False(_closed.Task.IsCompleted);
        Assert.False(_guard.MayClose());  // a second click on the X while it works
        Assert.Equal(1, _asked);

        _starter.Child.Stdout("""{"type":"cleanup-complete","payload":{"message":"done"}}""");
        _starter.Child.Exit(0);
        await _closed.Task;
        Assert.True(_guard.MayClose());
    }

    [Fact]
    public async Task BeforeAnythingIsMounted_ThereIsNothingToCleanUp()
    {
        await StartBuildAsync(mounted: false);
        Assert.False(_guard.MayClose());
        await _closed.Task;
        Assert.Single(_starter.Children);
    }

    [Fact]
    public async Task AFailedCleanup_KeepsTheWindowOpen_WithTheReason()
    {
        await StartBuildAsync(mounted: true);
        Assert.False(_guard.MayClose());
        await UntilAsync(() => _starter.Children.Count == 2);
        _starter.Child.Stdout("""{"type":"cleanup-error","payload":{"message":"REBOOT REQUIRED"}}""");
        _starter.Child.Exit(1);

        await UntilAsync(_guard.MayClose);
        Assert.False(_closed.Task.IsCompleted);
        Assert.Equal("cleanup-error", SentTypes[^1]);
    }

    [Fact]
    public async Task ABuildThatCannotBeStopped_KeepsTheWindowOpen()
    {
        await StartBuildAsync(mounted: true);
        _starter.Child.CanBeStopped = false;
        Assert.False(_guard.MayClose());
        await UntilAsync(() => SentTypes.Contains("handler-error"));
        Assert.True(_build.IsBuilding);
        Assert.Single(_starter.Children);
        Assert.False(_closed.Task.IsCompleted);
    }

    [Fact]
    public async Task ABuildThatFinishesWhileTheQuestionIsOpen_IsNotReportedAsCanceled()
    {
        await StartBuildAsync(mounted: true);
        _whileAsking = () =>
        {
            _starter.Child.Stdout("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""");
            _starter.Child.Exit(0);
        };
        Assert.False(_guard.MayClose());
        await _closed.Task;
        Assert.DoesNotContain("build-error", SentTypes);
        Assert.Single(_starter.Children);
    }
}
