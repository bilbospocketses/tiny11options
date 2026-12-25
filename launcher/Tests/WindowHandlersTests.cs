using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Handlers;
using Xunit;

namespace Tiny11Options.Launcher.Tests;

public class WindowHandlersTests
{
    [Theory]
    [InlineData("")]
    [InlineData(@"C:\definitely-not-a-real-dir-12345\out.iso")]
    public async Task OpenFolder_Failure_NamesTheRequest(string path)
    {
        var reply = await new WindowHandlers().HandleAsync("open-folder", new JsonObject { ["path"] = path });
        Assert.Equal("handler-error", reply!.Type);
        Assert.Equal("open-folder", reply.Payload!["requestType"]!.ToString());
    }
}
