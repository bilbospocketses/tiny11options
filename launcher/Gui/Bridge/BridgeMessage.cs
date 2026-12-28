using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace Tiny11Options.Launcher.Gui.Bridge;

public class BridgeMessage
{
    [JsonPropertyName("type")]
    public string Type { get; set; } = "";

    [JsonPropertyName("payload")]
    public JsonObject? Payload { get; set; }

    /// A failed request. requestType tells the page which of its requests failed; it is left out only when the bridge
    /// could not read the request at all.
    public static BridgeMessage HandlerError(string? requestType, string message)
    {
        var payload = new JsonObject { ["message"] = message };
        if (!string.IsNullOrEmpty(requestType)) payload["requestType"] = requestType;
        return new BridgeMessage { Type = "handler-error", Payload = payload };
    }
}
