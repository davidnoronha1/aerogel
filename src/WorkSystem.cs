using System.Reflection.Metadata;
using System.Text.Json;
using System.Text.Json.Serialization;
using Namotion.Reflection;

namespace Aerogel
{

    partial class BrowserConn
    {

        public class WorkItem
        {
            [JsonPropertyName("tkn")]
            public int Token { get; set; }

            [JsonPropertyName("fn")]
            public string? FunctionName { get; set; }

            [JsonPropertyName("msg")]
            public object? Message { get; set; } // Use specific type instead of object if known

            [JsonPropertyName("kind")]
            public int Kind { get; set; }
        }

        [JsonSerializable(typeof(WorkItem))]
        internal partial class WorkItemCtx : JsonSerializerContext { }

        async Task SendMessage(int token, string message)
        {
            _ = await _pageClient.SendAsync("Runtime.evaluate", ("expression", $"window['🦆'].recv({{ \"tkn\": {token}, \"msg\": \"{message}\" }})"), ("returnByValue", true));
            // _ = await _pageClient.SendCommandAsync(Runtime.Evaluate($"window['🦆'].recv({{ \"tkn\": \"{token}\", \"msg\": \"{message}\" }})", ReturnByValue: true));
        }

        async Task RecieveNewWorkItem()
        {
            var nativeCapability = _nativeCapabilities.FirstOrDefault();
            // _logger.LogDebug("Recieving new work item from the browser");
            // var newWorkReq = await _pageClient.SendCommandAsync(Runtime.Evaluate("window['🦆'].outbox.pop()", ReturnByValue: true));
            var newWorkReq = await _pageClient.SendAsync("Runtime.evaluate", ("expression", "window['🦆'].outbox.pop()"), ("returnByValue", true));
            _logger.LogDebug($"Received new work item request: {newWorkReq}");
            // _logger.LogDebug("Received new work item request: {Request}", newWorkReq);
            var newWork = newWorkReq.GetProperty("result").GetProperty("value").Deserialize(WorkItemCtx.Default.WorkItem);
            if (newWork == null)
            {
                _logger.LogWarning("Received null work item");
                return;
            }

            switch (newWork.Kind)
            {
                case 2:
                    // var blobReq = await _pageClient.SendCommandAsync(Runtime.Evaluate($"window['🦆'].blobStore.pop()", ReturnByValue: false));
                    var blobResult = await _pageClient.SendAsync("Runtime.evaluate",
     ("expression", "window['🦆'].blobStore.pop()"),
     ("returnByValue", false));

                    if (!blobResult.GetProperty("result").TryGetProperty("objectId", out var objectIdEl))
                    {
                        _logger.LogWarning($"Got {blobResult} with no objectId");
                        await SendMessage(newWork.Token, nativeCapability.CallByteFn(newWork.FunctionName, null));
                        break;
                    }

                    var objectId = objectIdEl.GetString();
                    _logger.LogInformation($"Received blob objectId: {objectId} for work item {newWork.Token}");

                    var uuid = (await _pageClient.SendAsync("IO.resolveBlob", ("objectId", objectId)))
                        .GetProperty("uuid").GetString();

                    var blobData = (await _pageClient.SendAsync("IO.read",
                        ("handle", $"blob:{uuid}"),
                        ("size", (int)1e6)))
                        .GetProperty("data").GetString()!;

                    var blobContent = Convert.FromBase64String(blobData);
                    await SendMessage(newWork.Token, nativeCapability.CallByteFn(newWork.FunctionName, blobContent));
                    break;
                default:
                    _logger.LogWarning("Received unknown work item kind: {Kind}", newWork.Kind);
                    return;
            }

        }
    }
}