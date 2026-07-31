using System.Text.Json;
using System.Text.Json.Serialization;
using CdpClient;

namespace Aerogel
{
    partial class Util
    {
        static public readonly HttpClient _httpClient = new HttpClient();
    }

    [JsonSerializable(typeof(ConnInfo))]
    internal partial class ConnInfoContext : JsonSerializerContext
    {
    }

    public class ConnInfo
    {
        public required string Browser { get; set; }

        [JsonPropertyName("Protocol-Version")]
        public required string ProtocolVersion { get; set; }

        [JsonPropertyName("User-Agent")]
        public required string UserAgent { get; set; }

        [JsonPropertyName("V8-Version")]
        public required string V8Version { get; set; }

        [JsonPropertyName("WebKit-Version")]
        public required string WebKitVersion { get; set; }

        [JsonPropertyName("webSocketDebuggerUrl")]
        public required string WebSocketDebuggerUrl { get; set; }
    }

    partial class BrowserConn
    {
        private CdpSession _protocolClient;
        private ConnInfo _connInfo;

        private async Task GetConnectionInfo(CancellationToken ct = default)
        {
            var url = $"http://127.0.0.1:{_remoteDebuggingPort}/json/version";
            var deadline = DateTime.UtcNow.AddSeconds(15);
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                try
                {
                    using HttpResponseMessage response = await Util._httpClient.GetAsync(url, ct);
                    response.EnsureSuccessStatusCode();
                    var json = await response.Content.ReadAsStringAsync(ct);
                    _connInfo = JsonSerializer.Deserialize(json, ConnInfoContext.Default.ConnInfo) ?? throw new Exception("Failed to deserialize connection info");
                    return;
                }
                catch (HttpRequestException) when (DateTime.UtcNow < deadline && !ct.IsCancellationRequested)
                {
                    await Task.Delay(200, ct);
                }
            }
        }

        public async Task SetupRemoteDebugging(CancellationToken ct = default)
        {
            _logger.LogInformation($"Setting up remote debugging on port {_remoteDebuggingPort}");
            await GetConnectionInfo(ct);
            _logger.LogInformation($"Connected to browser: {_connInfo.Browser} (Protocol Version: {_connInfo.ProtocolVersion})");
            _protocolClient = await CdpSession.ConnectAsync(_connInfo.WebSocketDebuggerUrl.Replace("localhost", "127.0.0.1")); // (new Uri(_connInfo.WebSocketDebuggerUrl.Replace("localhost", "127.0.0.1")), _logger);
            // await _protocolClient.ConnectAsync();

            await SetupAPI();
        }

        private string? _sessionId;
        private CdpScopedSession _pageClient;
        private int? _windowId;
        private async Task SetupAPI()
        {
            try
            {
                var targets = await _protocolClient.SendAsync("Target.getTargets");
                var targetClient = targets.GetProperty("targetInfos").EnumerateArray().FirstOrDefault(t => t.GetProperty("type").GetString() == "page");
                _sessionId = (await _protocolClient.SendAsync("Target.attachToTarget", 
                                        ("targetId", targetClient.GetProperty("targetId").GetString()),
                                        ("flatten", true))).GetProperty("sessionId").GetString();
                _pageClient = _protocolClient.CreateScoped(_sessionId);

                _logger.LogInformation($"Got target client session id {_sessionId}");

                _windowId = (await _pageClient.SendAsync("Browser.getWindowForTarget")).GetProperty("windowId").GetInt32();
                await _pageClient.SendAsync("Page.enable");
                await _pageClient.SendAsync("Runtime.addBinding", ("name", "🦆💬"));
                await _pageClient.SendAsync("Page.addScriptToEvaluateOnNewDocument", ("source", BuildJSApiSource()), ("persistScript", true));
                await _pageClient.SendAsync("Runtime.enable");
                RegisterBinding();
                _logger.LogInformation($"Remote debugging API setup complete. Session ID: {_sessionId}, Window ID: {_windowId}");
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to setup remote debugging API");
                throw;
            }
        }
    }
}