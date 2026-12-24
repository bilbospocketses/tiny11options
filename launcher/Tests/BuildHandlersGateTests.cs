using System;
using System.IO;
using System.Reflection;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// Builds and cleanups against the update gate. The resources folder holds no scripts, so a process that does start
/// ends at once with an error.
public sealed class BuildHandlersGateTests : IDisposable
{
    private readonly string _resources = Directory.CreateTempSubdirectory("tiny11-gate-test-").FullName;
    private readonly Bridge _bridge = new(Array.Empty<IBridgeHandler>());
    private readonly ActivityGate _gate = new();

    public void Dispose() => Directory.Delete(_resources, recursive: true);

    private static JsonObject BuildPayload() => new()
    {
        ["source"] = @"D:\win.iso", ["outputIso"] = @"D:\out.iso", ["scratchDir"] = "", ["edition"] = 1, ["coreMode"] = true,
    };

    private static JsonObject CleanupPayload() => new() { ["mountDir"] = @"D:\s\mount", ["sourceDir"] = @"D:\s\source" };

    private Task<BridgeMessage?> StartAsync(string type, string resources) => type == "start-build"
        ? new BuildHandlers(_bridge, resources, _gate).HandleAsync(type, BuildPayload())
        : new CleanupHandlers(_bridge, resources, _gate).HandleAsync(type, CleanupPayload());

    [Theory]
    [InlineData("start-build")]
    [InlineData("start-cleanup")]
    public async Task AJob_IsRefusedWhileAnUpdateInstalls(string type)
    {
        Assert.Equal(UpdateStart.Started, _gate.TryBeginUpdate());
        var reply = await StartAsync(type, _resources);
        Assert.Equal("handler-error", reply!.Type);
        Assert.Equal(type, reply.Payload!["requestType"]!.ToString());
        Assert.Equal(ActivityGate.UpdateRunning, reply.Payload["message"]!.ToString());
    }

    [Theory]
    [InlineData("start-build")]
    [InlineData("start-cleanup")]
    public async Task AJobThatCannotStart_LeavesTheGateFree(string type)
    {
        // The working folder does not exist, so Process.Start throws.
        await Assert.ThrowsAnyAsync<Exception>(() => StartAsync(type, Path.Combine(_resources, "missing")));
        Assert.Equal(UpdateStart.Started, _gate.TryBeginUpdate());
    }

    [Theory]
    [InlineData("start-build", "build-error")]
    [InlineData("start-cleanup", "cleanup-error")]
    public async Task AJobHoldsTheGateUntilItsProcessHasEnded(string type, string failure)
    {
        var failed = new TaskCompletionSource();
        _bridge.MessageToJs += json => { if (JsonNode.Parse(json)!["type"]!.ToString() == failure) failed.TrySetResult(); };

        await StartAsync(type, _resources);
        await failed.Task;
        while (_gate.TryBeginUpdate() != UpdateStart.Started) await Task.Delay(20);
    }

    [Fact]
    public async Task ABuildCancelledWhileItWaitsForTheLastDismount_NeverStarts()
    {
        var dismount = new TaskCompletionSource();
        var handler = new BuildHandlers(_bridge, _resources, _gate);
        typeof(BuildHandlers).GetField("_pendingDismount", BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(handler, dismount.Task);

        var start = handler.HandleAsync("start-build", BuildPayload());
        Assert.False(start.IsCompleted);
        await handler.HandleAsync("cancel-build", null);
        dismount.SetResult();

        Assert.Null(await start);
        Assert.Equal(UpdateStart.Started, _gate.TryBeginUpdate());
    }
}
