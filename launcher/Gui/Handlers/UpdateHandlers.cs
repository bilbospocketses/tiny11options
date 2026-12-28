using System.Collections.Generic;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Tiny11Options.Launcher.Gui.Bridge;
using Tiny11Options.Launcher.Gui.Updates;

namespace Tiny11Options.Launcher.Gui.Handlers;

public class UpdateHandlers : IBridgeHandler
{
    private readonly UpdateNotifier _notifier;
    private readonly Bridge.Bridge _bridge;
    private readonly ActivityGate _gate;

    public UpdateHandlers(UpdateNotifier notifier, Bridge.Bridge bridge, ActivityGate gate)
    {
        _notifier = notifier;
        _bridge = bridge;
        _gate = gate;
    }

    // request-update-check is the JS-initiated handshake that fires CheckAsync.
    // We need this because PostWebMessageAsString from C# can race with the JS
    // addEventListener registration if fired purely from a NavigationCompleted
    // hook — JS-initiated guarantees the listener exists before the response comes.
    public IEnumerable<string> HandledTypes => new[] { "apply-update", "request-update-check" };

    public async Task<BridgeMessage?> HandleAsync(string type, JsonObject? payload)
    {
        if (type == "request-update-check")
        {
            // Pull-based: CheckAsync returns the BridgeMessage (or null on no-update).
            // Routes through DispatchJsonAsync's return-value path -> SendJsonToJs,
            // the same delivery path validate-iso uses successfully. Avoids the
            // async-push path (Task.Run -> SendToJs -> MessageToJs event ->
            // Dispatcher.Invoke -> PostWebMessageAsString) that silently dropped
            // update-available on the prior smoke session.
            try
            {
                return await _notifier.CheckAsync();
            }
            catch (System.Exception ex)
            {
                return UpdateError(type, ex.Message);
            }
        }

        switch (_gate.TryBeginUpdate())
        {
            case UpdateStart.AlreadyRunning: return null;
            case UpdateStart.JobRunning: return UpdateError(type, ActivityGate.JobRunning);
        }
        try
        {
            // Sent before the download, because a successful ApplyAsync ends the app and never returns.
            _bridge.SendToJs(new BridgeMessage { Type = "update-applying", Payload = new JsonObject() });
            await _notifier.ApplyAsync();
            return UpdateError(type, "The update is no longer available.");
        }
        catch (System.Exception ex)
        {
            return UpdateError(type, ex.Message);
        }
        finally
        {
            _gate.EndUpdate();
        }
    }

    // requestType lets the page show a failed install and stay quiet about a failed check, such as one made offline.
    private static BridgeMessage UpdateError(string requestType, string message) => new()
    {
        Type = "update-error",
        Payload = new JsonObject { ["message"] = message, ["requestType"] = requestType },
    };
}
