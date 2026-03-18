using System.Text.Json;
using System.Text.Json.Serialization;
using ChromeProtocol.Runtime.Messaging.WebSockets;
using Microsoft.Extensions.Logging;
using ChromeProtocol.Domains;
using static ChromeProtocol.Domains.Target;
using ChromeProtocol.Runtime.Messaging;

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
        private DefaultProtocolClient _protocolClient;
        private ConnInfo _connInfo;

        private async Task GetConnectionInfo()
        {
            // _logger.LogInformation("Setting up remote debugging on port {Port}", _remoteDebuggingPort);
            var url = $"http://127.0.0.1:{_remoteDebuggingPort}/json/version";
            // _logger.LogInformation("Fetching connection info from {Url}", url);
            using HttpResponseMessage response = await Util._httpClient.GetAsync(url);
            response.EnsureSuccessStatusCode();
            var json = await response.Content.ReadAsStringAsync();
            _connInfo = JsonSerializer.Deserialize(json, ConnInfoContext.Default.ConnInfo) ?? throw new Exception("Failed to deserialize connection info");
        }

        public async Task SetupRemoteDebugging()
        {
            _logger.LogInformation("Setting up remote debugging on port {Port}", _remoteDebuggingPort);
            await GetConnectionInfo();
            _logger.LogInformation($"Connected to browser: {_connInfo.Browser} (Protocol Version: {_connInfo.ProtocolVersion})");
            _protocolClient = new DefaultProtocolClient(new Uri(_connInfo.WebSocketDebuggerUrl.Replace("localhost", "127.0.0.1")), _logger);
            await _protocolClient.ConnectAsync();

            await SetupAPI();
        }

        private SessionIDType _sessionId;
        private IScopedProtocolClient _pageClient;
        private Browser.WindowIDType _windowId;
        private async Task SetupAPI()
        {
            try
            {
                var targets = await _protocolClient.SendCommandAsync(Target.GetTargets());
                var targetClient = targets.TargetInfos.FirstOrDefault(t => t.Type == "page");
                _sessionId = (await _protocolClient.SendCommandAsync(Target.AttachToTarget(targetClient.TargetId, true))).SessionId;
                _pageClient = _protocolClient.CreateScoped(_sessionId.Value);

                _windowId = (await _pageClient.SendCommandAsync(Browser.GetWindowForTarget())).WindowId;
                await _pageClient.SendCommandAsync(Page.Enable());
                await _pageClient.SendCommandAsync(Runtime.AddBinding("🦆💬"));
                await _pageClient.SendCommandAsync(Page.AddScriptToEvaluateOnNewDocument(this.JSApiSource, null, null, true));
                await _pageClient.SendCommandAsync(Runtime.Enable());
                RegisterBinding();
                _logger.LogInformation("Remote debugging API setup complete. Session ID: {SessionId}, Window ID: {WindowId}", _sessionId, _windowId);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to setup remote debugging API");
                throw;
            }
        }
    }
}