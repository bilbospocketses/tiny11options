using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public sealed class CloseGuardTests : IDisposable
{
    private readonly string _scratch = Directory.CreateTempSubdirectory("tiny11-close-test-").FullName;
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

    public void Dispose() => Directory.Delete(_scratch, recursive: true);

    private string[] SentTypes { get { lock (_sent) return _sent.Select(m => m["type"]!.ToString()).ToArray(); } }

    // With leftovers, but nothing mounted: as during the copy.
    private async Task StartBuildAsync(bool leftovers, bool core = true)
    {
        await _build.HandleAsync("start-build", new JsonObject
        {
            ["source"] = @"D:\win.iso", ["outputIso"] = @"D:\out.iso", ["scratchDir"] = _scratch, ["edition"] = 1, ["coreMode"] = core,
        });
        if (!leftovers) return;
        foreach (var name in core ? new[] { "mount", "source" } : new[] { "scratchdir", "tiny11" })
        {
            Directory.CreateDirectory(Path.Combine(_scratch, name));
            File.WriteAllText(Path.Combine(_scratch, name + ".tiny11"), "");
        }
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
        await StartBuildAsync(leftovers: true);
        _answer = false;
        Assert.False(_guard.MayClose());
        Assert.True(_build.IsBuilding);
        Assert.Equal(1, _asked);
    }

    [Theory]
    [InlineData(true, "mount", "source")]
    [InlineData(false, "scratchdir", "tiny11")]
    public async Task AYes_CancelsTheBuild_CleansUp_AndThenCloses(bool core, string mount, string source)
    {
        await StartBuildAsync(leftovers: true, core);
        var build = _starter.Child;
        Assert.False(_guard.MayClose());
        await UntilAsync(() => _starter.Children.Count == 2);

        Assert.True(build.Finished.IsCompleted);
        Assert.Contains("tiny11-cancel-cleanup.ps1", _starter.Child.StartInfo.Arguments);
        Assert.Contains($"-MountDir {Path.Combine(_scratch, mount)} -SourceDir {Path.Combine(_scratch, source)}", _starter.Child.StartInfo.Arguments);
        Assert.Equal(new[] { "build-error", "cleanup-progress" }, SentTypes);  // the page shows at once that it works
        Assert.False(_closed.Task.IsCompleted);
        Assert.False(_guard.MayClose());  // a second click on the X while it works
        Assert.Equal(1, _asked);

        _starter.Child.Stdout("""{"type":"cleanup-complete","payload":{"message":"done"}}""");
        _starter.Child.Exit(0);
        await _closed.Task;
        Assert.True(_guard.MayClose());
    }

    [Fact]
    public async Task BeforeAnythingIsCopied_ThereIsNothingToCleanUp()
    {
        await StartBuildAsync(leftovers: false);
        Assert.False(_guard.MayClose());
        await _closed.Task;
        Assert.Single(_starter.Children);
    }

    [Fact]
    public async Task AFailedCleanup_KeepsTheWindowOpen_WithTheReason()
    {
        await StartBuildAsync(leftovers: true);
        Assert.False(_guard.MayClose());
        await UntilAsync(() => _starter.Children.Count == 2);
        _starter.Child.Stdout("""{"type":"cleanup-error","payload":{"message":"REBOOT REQUIRED"}}""");
        _starter.Child.Exit(1);

        await UntilAsync(_guard.MayClose);
        Assert.False(_closed.Task.IsCompleted);
        Assert.Equal("cleanup-error", SentTypes[^1]);
    }

    [Fact]
    public async Task ACleanupThatCannotBeStarted_IsReportedAsAFailedCleanup()
    {
        await StartBuildAsync(leftovers: true);
        _starter.Child.OnStop = () => _starter.Fails = true;
        Assert.False(_guard.MayClose());
        await UntilAsync(() => SentTypes.Contains("handler-error"));

        // The page shows a failed cleanup, with a button to try again, only under this name.
        lock (_sent) Assert.Equal(("start-cleanup", "no powershell"), (_sent[^1]["payload"]!["requestType"]!.ToString(), _sent[^1]["payload"]!["message"]!.ToString()));
        Assert.Equal(new[] { "build-error", "cleanup-progress", "handler-error" }, SentTypes);
        await UntilAsync(_guard.MayClose);
        Assert.False(_closed.Task.IsCompleted);
    }

    // The unmount runs in Windows PowerShell, so the test puts its own in the place of the running one.
    private TaskCompletionSource Unmounting()
    {
        var unmount = new TaskCompletionSource();
        typeof(BuildHandlers).GetField("_pendingDismount", BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(_build, unmount.Task);
        return unmount;
    }

    [Fact]
    public async Task TheWindowCloses_OnlyAfterTheSourceIsUnmounted()
    {
        await StartBuildAsync(leftovers: true);
        Assert.False(_guard.MayClose());
        await UntilAsync(() => _starter.Children.Count == 2);
        var unmount = Unmounting();
        _starter.Child.Stdout("""{"type":"cleanup-complete","payload":{"message":"done"}}""");
        _starter.Child.Exit(0);

        // timing: allow -- an absence window: running out of it is the passing path, and only a window closed too early is a failure.
        await Task.WhenAny(_closed.Task, Task.Delay(500));
        Assert.False(_closed.Task.IsCompleted);
        unmount.SetResult();
        await _closed.Task;
    }

    [Fact]
    public async Task AfterACancel_TheWindowAlsoWaitsForTheUnmount_Unasked()
    {
        await StartBuildAsync(leftovers: false);
        await _build.HandleAsync("cancel-build", null);
        var unmount = Unmounting();

        Assert.False(_guard.MayClose());
        Assert.False(_closed.Task.IsCompleted);
        unmount.SetResult();
        await _closed.Task;
        Assert.True(_guard.MayClose());
        Assert.Equal(0, _asked);
    }

    [Fact]
    public async Task ABuildThatCannotBeStopped_KeepsTheWindowOpen()
    {
        await StartBuildAsync(leftovers: true);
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
        await StartBuildAsync(leftovers: true);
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
