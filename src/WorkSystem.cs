using System.Text.Json;
using System.Text.Json.Serialization;
using ChromeProtocol.Domains;
using Microsoft.Extensions.Logging;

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

        async Task SendMessage(int token, string message)
        {
            _ = await _pageClient.SendCommandAsync(Runtime.Evaluate($"window['🦆'].recv({{ \"tkn\": \"{token}\", \"msg\": \"{message}\" }})", ReturnByValue: true));
        }

        async Task RecieveNewWorkItem()
        {
            var nativeCapability = _nativeCapabilities.FirstOrDefault();
            // _logger.LogDebug("Recieving new work item from the browser");
            var newWorkReq = await _pageClient.SendCommandAsync(Runtime.Evaluate("window['🦆'].outbox.pop()", ReturnByValue: true));
            // _logger.LogDebug("Received new work item request: {Request}", newWorkReq);
            var newWork = newWorkReq.Result.Value.Deserialize<WorkItem>();
            if (newWork == null)
            {
                _logger.LogWarning("Received null work item");
                return;
            }

            switch (newWork.Kind)
            {
                case 0: // Send
                    var result = nativeCapability?.PassMessage(JsonSerializer.Serialize(newWork.Message));
                    await SendMessage(newWork.Token, result);
                    break;
                case 1: // Call
                    _logger.LogWarning("Received OLD CALL WORK ITEM: {WorkItem}", newWork);
                    break;
                case 2:
                    var blobReq = await _pageClient.SendCommandAsync(Runtime.Evaluate($"window['🦆'].blobStore.pop()", ReturnByValue: false));
                    var blobId = blobReq.Result.ObjectId;
                    var blobUUID = await _pageClient.SendCommandAsync(IO.ResolveBlob(blobId));
                    var blobHandle = new IO.StreamHandleType($"blob:{blobUUID.Uuid}");
                    var blobData = await _pageClient.SendCommandAsync(IO.Read(blobHandle, 0, (int)1e6));
                    var blobContent = Convert.FromBase64String(blobData.Data);
                    _logger.LogDebug("Received blob content of length {Length} for work item {WorkItem}, Base64 content: {Base64Content}", blobContent.Length, newWork, blobData.Data);
                    string outputBase64 = nativeCapability.CallByteFn(newWork.FunctionName, blobContent);
                    await SendMessage(newWork.Token, outputBase64);
                    break;
                case 3:
                    _logger.LogWarning("Received WORK ITEM KIND 3 (FastCall) {WorkItem}", newWork);
                    var jsonDocument = JsonDocument.Parse(newWork.Message.ToString());
                    var outputJson = nativeCapability.FastFnCall(newWork.FunctionName, jsonDocument);
                    await SendMessage(newWork.Token, outputJson);
                    break;
                case 4:
                    _logger.LogWarning("Received WORK ITEM KIND 4 (FastByteCall) {WorkItem}", newWork);
                    jsonDocument = JsonDocument.Parse(newWork.Message.ToString());
                    var outputStr = nativeCapability?.FastByteFnCall(newWork.FunctionName, jsonDocument);
                    await SendMessage(newWork.Token, outputStr);
                    break;
                default:
                    _logger.LogWarning("Received unknown work item kind: {Kind}", newWork.Kind);
                    return;
            }

        }
    }
}