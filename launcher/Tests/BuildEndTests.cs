using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Handlers;
using Tiny11Options.Launcher.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

/// The end of a build in the wizard when it is not a clean one: something outlives PowerShell, or another build runs. What
/// becomes of the source ISO, of the cleanup and of the window.
public sealed class BuildEndTests : IDisposable
{
    private const string Canceled = "Build canceled by user.";

    private readonly string _scratch = Directory.CreateTempSubdirectory("tiny11-build-end-").FullName;
    private readonly string _iso;
    private readonly FakeStarter _starter = new();
    private readonly List<JsonNode> _sent = new();
    private readonly List<string> _unmounted = new();
    private readonly TaskCompletionSource _closed = new();
    private readonly Bridge _bridge = new(Array.Empty<IBridgeHandler>());
    private readonly BuildHandlers _build;
    private readonly CloseGuard _guard;
    private bool _anotherBuildRuns;

    public BuildEndTests()
    {
        _iso = Path.Combine(_scratch, "win.iso");
        File.WriteAllText(_iso, "");
        _bridge.MessageToJs += json => { lock (_sent) _sent.Add(JsonNode.Parse(json)!); };
        (_build, _guard) = Create(_starter);
    }

    public void Dispose() => Directory.Delete(_scratch, recursive: true);

    private (BuildHandlers, CloseGuard) Create(IChildStarter starter)
    {
        var gate = new ActivityGate();
        var build = new BuildHandlers(_bridge, Path.GetTempPath(), gate, starter)
        {
            BuildLockExists = () => _anotherBuildRuns,
            Unmount = iso => { lock (_unmounted) _unmounted.Add(iso); return Task.CompletedTask; },
        };
        var cleanup = new CleanupHandlers(_bridge, Path.GetTempPath(), gate, _starter);
        return (build, new CloseGuard(build, cleanup, _bridge, () => true, _closed.SetResult));
    }

    // With work folders, so that a cleanup has something to do.
    private async Task StartAsync(BuildHandlers build, string outputIso = @"D:\out.iso")
    {
        await build.HandleAsync("start-build", new JsonObject
        {
            ["source"] = _iso, ["outputIso"] = outputIso, ["scratchDir"] = _scratch, ["edition"] = 1, ["coreMode"] = true,
        });
        foreach (var name in new[] { "mount", "source" })
        {
            Directory.CreateDirectory(Path.Combine(_scratch, name));
            File.WriteAllText(Path.Combine(_scratch, name + ".tiny11"), "");
        }
    }

    private (string Type, string? Message)[] Sent
    {
        get { lock (_sent) return _sent.Select(m => (m["type"]!.ToString(), m["payload"]?["message"]?.ToString())).ToArray(); }
    }

    private static async Task UntilAsync(Func<bool> condition)
    {
        // Nothing here takes time, so what has not come after minutes will never come.
        var waited = Stopwatch.StartNew();
        while (!condition())
        {
            Assert.True(waited.Elapsed < TimeSpan.FromMinutes(2), "it never came");
            // timing: allow -- only the pace of this poll: the loop ends as soon as the condition holds.
            await Task.Delay(10);
        }
    }

    // --- something outlives PowerShell ---

    // The real ChildProcess, in a job that the test plays.
    private sealed class SlowJobStarter : IChildStarter
    {
        public SlowJob Job { get; } = new();
        public Task<ChildExit> Finished { get; private set; } = null!;

        public IChildProcess Start(ProcessStartInfo psi, Action<string> onStdout, Action<string> onStderr, bool endsWithLauncher)
        {
            psi = new ProcessStartInfo(SystemTools.PowerShell, "-NoProfile -Command Start-Sleep 600");
            var child = new ChildProcess(psi, onStdout, onStderr, Job);
            Finished = child.Finished;
            return child;
        }
    }

    [Fact]
    public async Task ClosingTheWindow_WhileDismOutlivesPowerShell_CleansNothingUpUnderIt()
    {
        var starter = new SlowJobStarter();
        var (build, guard) = Create(starter);
        build.StopPatience = TimeSpan.Zero;
        await StartAsync(build);
        Assert.False(guard.MayClose());
        await UntilAsync(() => Sent.Any(m => m.Type == "handler-error"));
        await starter.Job.ChildEnded;
        // timing: allow -- an absence window: running out of it is the passing path, and only a too early end is a failure.
        await Task.WhenAny(starter.Finished, Task.Delay(500));

        Assert.True(build.IsBuilding, "DISM still works for this build");
        Assert.Empty(_starter.Children);  // no cleanup
        Assert.Empty(_unmounted);
        Assert.False(_closed.Task.IsCompleted);

        // It ends by itself.
        starter.Job.IsEmpty = true;
        await UntilAsync(() => !build.IsBuilding);
        Assert.Equal(("build-error", Canceled), Sent[^1]);
        Assert.Equal(new[] { _iso }, _unmounted);
    }

    [Fact]
    public async Task ACancelThatFailed_CanBeTriedAgain()
    {
        await StartAsync(_build);
        _starter.Child.CanBeStopped = false;
        Assert.Equal("handler-error", (await _build.HandleAsync("cancel-build", null))!.Type);
        Assert.Empty(_unmounted);

        _starter.Child.CanBeStopped = true;
        Assert.Equal("build-error", (await _build.HandleAsync("cancel-build", null))!.Type);
        Assert.Equal(new[] { _iso }, _unmounted);
        Assert.Empty(Sent);
    }

    [Fact]
    public async Task ABuildThatEndsAfterACancelThatFailed_IsCanceled()
    {
        await StartAsync(_build);
        _starter.Child.CanBeStopped = false;
        await _build.HandleAsync("cancel-build", null);
        _starter.Child.Exit(1);
        await UntilAsync(() => !_build.IsBuilding);

        Assert.Equal(new[] { ("build-error", (string?)Canceled) }, Sent);
        Assert.Equal(new[] { _iso }, _unmounted);
        lock (_sent) Assert.NotNull(_sent[0]["payload"]!["leftover"]);
    }

    [Fact]
    public async Task ABuildThatEndsAsTheCancelGivesUp_IsCanceled()
    {
        await StartAsync(_build);
        var child = _starter.Child;
        child.CanBeStopped = false;
        child.OnStop = () => child.Exit(-1);

        var reply = await _build.HandleAsync("cancel-build", null);
        Assert.Equal(("build-error", Canceled), (reply!.Type, reply.Payload!["message"]!.ToString()));
        Assert.False(_build.IsBuilding);
        Assert.Equal(new[] { _iso }, _unmounted);
        Assert.Empty(Sent);
    }

    [Fact]
    public async Task ABuildThatCompletesDuringACancelThatFailed_StaysComplete()
    {
        await StartAsync(_build);
        var child = _starter.Child;
        child.CanBeStopped = false;
        child.OnStop = () => child.Stdout("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""");
        await _build.HandleAsync("cancel-build", null);
        child.Exit(0);
        await UntilAsync(() => !_build.IsBuilding);
        Assert.Equal(new[] { ("build-complete", (string?)null) }, Sent);
    }

    // The page's Cancel button, and then the window's X while the first cancel still waits.
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AfterTwoCancelsAtOnceThatBothFailed_TheEndOfTheBuildIsStillReported(bool completed)
    {
        await StartAsync(_build);
        var child = _starter.Child;
        child.CanBeStopped = false;
        TaskCompletionSource first = new(), second = new();
        child.StopTakes = first.Task;
        var one = _build.HandleAsync("cancel-build", null);
        child.StopTakes = second.Task;
        var two = _build.HandleAsync("cancel-build", null);
        if (completed) child.Stdout("""{"type":"build-complete","payload":{"outputPath":"D:\\out.iso"}}""");
        first.SetResult();
        Assert.Equal("handler-error", (await one)!.Type);
        second.SetResult();
        Assert.Equal("handler-error", (await two)!.Type);
        Assert.True(_build.IsBuilding);
        child.Exit(completed ? 0 : 1);
        await UntilAsync(() => !_build.IsBuilding);

        // A build that completed has said so, and has unmounted the ISO itself.
        Assert.Equal(new[] { completed ? ("build-complete", null) : ("build-error", (string?)Canceled) }, Sent);
        Assert.Equal(completed ? Array.Empty<string>() : new[] { _iso }, _unmounted);
    }

    [Fact]
    public async Task AfterACancelThatFailed_TheWindowCanStillBeClosed()
    {
        await StartAsync(_build);
        _starter.Child.CanBeStopped = false;
        Assert.False(_guard.MayClose());
        await UntilAsync(() => Sent.Length == 1);
        Assert.Contains("or close tiny11options, which ends it too", Sent[0].Message);
        await UntilAsync(_guard.MayClose);
        Assert.Single(_starter.Children);

        // The next build is a new one.
        _starter.Child.Exit(1);
        await UntilAsync(() => !_build.IsBuilding);
        await StartAsync(_build);
        Assert.False(_guard.MayClose());
        await _starter.Children[1].Finished;
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task WhenNobodyKnowsWhetherAllHasEnded_NothingIsCleanedUpOrUnmounted_AndThePageHearsWhy(bool closing)
    {
        await StartAsync(_build);
        var child = _starter.Child;
        child.CanBeStopped = false;
        child.OnStop = () => child.EndUnknown(new EndUnknownException(new InvalidOperationException("The handle is invalid.")));

        if (closing)
        {
            Assert.False(_guard.MayClose());
            await UntilAsync(_guard.MayClose);
        }
        else
        {
            Assert.Equal("handler-error", (await _build.HandleAsync("cancel-build", null))!.Type);
        }

        // In this order: the first one takes back the cleanup that was to follow the cancel.
        Assert.Equal(new[] { "handler-error", "build-error" }, Sent.Select(m => m.Type).Take(2));
        Assert.All(Sent, m => Assert.Contains("Windows cannot say whether everything the build started has ended", m.Message));
        Assert.Single(_starter.Children);
        Assert.Empty(_unmounted);
        Assert.False(_build.IsBuilding);
        Assert.False(_closed.Task.IsCompleted);
    }

    // --- what a canceled build had written of the ISO ---

    [Theory]
    [InlineData(true)]
    [InlineData(false)]  // it ends by itself, after a cancel that failed
    public async Task ACancel_NamesTheIncompleteIsoThatItsBuildLeft(bool stopped)
    {
        var output = Path.Combine(_scratch, "tiny11.iso");
        await StartAsync(_build, output);
        File.WriteAllText(output + ".partial", "a part");
        // A build is minutes old by then. The clock of the files can be some milliseconds behind the one of the program.
        File.SetLastWriteTimeUtc(output + ".partial", DateTime.UtcNow.AddMinutes(10));
        _starter.Child.CanBeStopped = stopped;
        var reply = await _build.HandleAsync("cancel-build", null);
        if (!stopped)
        {
            _starter.Child.Exit(1);
            await UntilAsync(() => !_build.IsBuilding);
        }

        var payload = stopped ? reply!.Payload! : Assert.Single(_sent)["payload"]!;
        Assert.Equal((Canceled, output + ".partial"), (payload["message"]!.ToString(), payload["partialIso"]?.ToString()));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]  // from an earlier build: a complete ISO that could not get its name is kept under it
    public async Task ACancelBeforeTheIsoIsWritten_NamesNoFile(bool earlier)
    {
        var output = Path.Combine(_scratch, "tiny11.iso");
        if (earlier)
        {
            File.WriteAllText(output + ".partial", "a whole ISO");
            File.SetLastWriteTimeUtc(output + ".partial", DateTime.UtcNow.AddHours(-1));
        }
        await StartAsync(_build, output);
        var reply = await _build.HandleAsync("cancel-build", null);
        Assert.Equal(("build-error", null), (reply!.Type, reply.Payload!["partialIso"]));
    }

    // --- another build runs ---

    [Fact]
    public async Task ACancel_LeavesTheIsoToTheBuildThatStillRuns()
    {
        await StartAsync(_build);
        _anotherBuildRuns = true;
        Assert.Equal("build-error", (await _build.HandleAsync("cancel-build", null))!.Type);
        Assert.True(_build.PendingDismount.IsCompleted);
        Assert.Empty(_unmounted);
    }

    [Fact]
    public async Task TheLockIsLookedAt_AfterOurBuildHasEnded_AndBeforeThePageHearsOfIt()
    {
        await StartAsync(_build);
        var asked = new List<(bool InTheBackground, bool Building)>();
        _build.BuildLockExists = () =>
        {
            lock (asked) asked.Add((SynchronizationContext.Current is null, _build.IsBuilding));
            return false;
        };

        // The page does not wait for what runs in the background, and that is without the context of this test.
        Assert.NotNull(SynchronizationContext.Current);
        await _build.HandleAsync("cancel-build", null);
        await _build.PendingDismount;
        Assert.Equal((false, false), Assert.Single(asked));
        Assert.Equal(new[] { _iso }, _unmounted);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ABuildThatFails_LeavesTheIsoToTheBuildThatStillRuns_AndSaysSo(bool another)
    {
        _anotherBuildRuns = another;
        await StartAsync(_build);
        _starter.Child.Exit(1, "Import-Module : not found");
        await UntilAsync(() => !_build.IsBuilding);

        var note = $"\n\nThe source ISO was not unmounted, because another tiny11options build or cleanup is running on this PC: '{_iso}'.";
        Assert.Equal(new[] { ("build-error", (string?)("Import-Module : not found" + (another ? note : ""))) }, Sent);
        Assert.Equal(another ? Array.Empty<string>() : new[] { _iso }, _unmounted);
    }
}
