using System.IO;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Moq;
using Tiny11Options.Launcher.Gui.Handlers;
using Tiny11Options.Launcher.Gui.Subprocess;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class IsoHandlersTests
{
    [Theory]
    [InlineData("{\"ok\":true,\"editions\":[]}", "iso-validated")]
    [InlineData("{\"ok\":false,\"message\":\"ISO not found\"}", "iso-error")]
    [InlineData("not json", "iso-error")]
    public async Task ValidateIso_EveryReplyNamesThePathItIsAbout(string stdout, string expectedType)
    {
        var runner = new Mock<PwshRunner>();
        runner.Setup(r => r.RunAsync(It.IsAny<string>(), It.IsAny<string[]>(), It.IsAny<string>()))
              .ReturnsAsync(new PwshResult(0, stdout, ""));
        var handler = new IsoHandlers(runner.Object, Path.GetTempPath());

        var reply = await handler.HandleAsync("validate-iso", new JsonObject { ["path"] = @"D:\a.iso" });

        Assert.Equal(expectedType, reply!.Type);
        Assert.Equal(@"D:\a.iso", reply.Payload!["path"]!.ToString());
    }

    [Fact]
    public async Task ValidateIso_WithoutAPath_NamesTheRequest()
    {
        var reply = await new IsoHandlers(new PwshRunner(), Path.GetTempPath()).HandleAsync("validate-iso", new JsonObject());
        Assert.Equal("handler-error", reply!.Type);
        Assert.Equal("validate-iso", reply.Payload!["requestType"]!.ToString());
    }
}
