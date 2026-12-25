using System;
using System.Collections.Generic;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Moq;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Tiny11Options.Launcher.Gui.Updates;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class UpdateHandlersTests
{
    private readonly Mock<IUpdateSource> _source = new();
    private readonly ActivityGate _gate = new();
    private readonly List<string> _sent = new();

    private UpdateHandlers Handler()
    {
        var bridge = new Bridge(Array.Empty<IBridgeHandler>());
        bridge.MessageToJs += json => _sent.Add(JsonNode.Parse(json)!["type"]!.ToString());
        return new UpdateHandlers(new UpdateNotifier(_source.Object), bridge, _gate);
    }

    [Fact]
    public async Task ApplyUpdate_IsRefusedWhileAJobRuns_AndAllowedAfterIt()
    {
        var handler = Handler();
        Assert.True(_gate.TryBeginJob());

        var reply = await handler.HandleAsync("apply-update", null);
        Assert.Equal("update-error", reply!.Type);
        Assert.Equal("apply-update", reply.Payload!["requestType"]!.ToString());
        Assert.Equal(ActivityGate.JobRunning, reply.Payload["message"]!.ToString());
        _source.Verify(s => s.ApplyAndRestartAsync(), Times.Never);
        Assert.Empty(_sent);

        _gate.EndJob();
        await handler.HandleAsync("apply-update", null);
        _source.Verify(s => s.ApplyAndRestartAsync(), Times.Once);
    }

    [Fact]
    public async Task ApplyUpdate_AnnouncesItselfBeforeTheDownload_AndIgnoresARepeat()
    {
        var download = new TaskCompletionSource();
        _source.Setup(s => s.ApplyAndRestartAsync()).Returns(download.Task);
        var handler = Handler();

        var first = handler.HandleAsync("apply-update", null);
        Assert.Equal(new[] { "update-applying" }, _sent);
        Assert.Null(await handler.HandleAsync("apply-update", null));
        Assert.False(_gate.TryBeginJob());
        _source.Verify(s => s.ApplyAndRestartAsync(), Times.Once);

        download.SetException(new InvalidOperationException("network down"));
        var reply = await first;
        Assert.Equal("update-error", reply!.Type);
        Assert.Equal("network down", reply.Payload!["message"]!.ToString());
        Assert.True(_gate.TryBeginJob());
    }

    [Fact]
    public async Task ApplyUpdate_ThatReturnsWithoutARestart_IsAnError()
    {
        _source.Setup(s => s.ApplyAndRestartAsync()).Returns(Task.CompletedTask);
        var reply = await Handler().HandleAsync("apply-update", null);
        Assert.Equal("update-error", reply!.Type);
    }

    [Fact]
    public async Task AFailedCheck_NamesTheRequest()
    {
        _source.Setup(s => s.CheckAsync()).ThrowsAsync(new InvalidOperationException("offline"));
        var reply = await Handler().HandleAsync("request-update-check", null);
        Assert.Equal("update-error", reply!.Type);
        Assert.Equal("request-update-check", reply.Payload!["requestType"]!.ToString());
    }
}
