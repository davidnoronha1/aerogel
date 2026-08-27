using System.Text.Json;
using BidiClient;

namespace Aerogel
{
    partial class BrowserConn
    {
        private BidiSession? _bidiSession;

        private async Task<BidiSession> ConnectBidiAsync(CancellationToken ct = default)
        {
            var url = $"ws://127.0.0.1:{_remoteDebuggingPort}/session";
            var deadline = DateTime.UtcNow.AddSeconds(15);
            while (true)
            {
                ct.ThrowIfCancellationRequested();
                try
                {
                    var session = await BidiSession.ConnectAsync(url, ct);
                    return session;
                }
                catch (Exception ex) when (ex is IOException or System.Net.Sockets.SocketException && DateTime.UtcNow < deadline && !ct.IsCancellationRequested)
                {
                    await Task.Delay(200, ct);
                }
            }
        }

        public async Task SetupFirefoxRemoteDebugging(CancellationToken ct = default)
        {
            _logger.LogInformation($"Setting up WebDriver BiDi debugging on port {_remoteDebuggingPort}");
            _bidiSession = await ConnectBidiAsync(ct);
            _logger.LogInformation("Connected to browser via WebDriver BiDi");

            await SetupBidiAPI();
        }

        private async Task SetupBidiAPI()
        {
            try
            {
                // 1. session.new
                var sessionRes = await _bidiSession!.SendAsync("session.new",
                    ("capabilities", new Dictionary<string, object?>
                    {
                        ["alwaysMatch"] = new Dictionary<string, object?>
                        {
                            ["browserName"] = "firefox"
                        }
                    }));

                var sessionId = sessionRes.TryGetProperty("sessionId", out var sidEl) ? sidEl.GetString() : null;
                _logger.LogInformation($"BiDi session created: {sessionId}");

                // 2. browsingContext.getTree
                var treeRes = await _bidiSession.SendAsync("browsingContext.getTree");
                string? contextId = null;
                if (treeRes.TryGetProperty("contexts", out var contexts) && contexts.GetArrayLength() > 0)
                {
                    contextId = contexts[0].GetProperty("context").GetString();
                }

                if (string.IsNullOrEmpty(contextId))
                {
                    throw new Exception("Could not find any browsing context from browsingContext.getTree");
                }

                _logger.LogInformation($"Target browsing context ID: {contextId}");

                // 3. script.addPreloadScript
                // Wrap in arrow function as BiDi expects a function declaration
                var shimCode = $"() => {{\n{BuildJSApiSource()}\n}}";
                var preloadRes = await _bidiSession.SendAsync("script.addPreloadScript",
                    ("functionDeclaration", shimCode),
                    ("contexts", new[] { contextId }));

                var scriptId = preloadRes.TryGetProperty("script", out var sEl) ? sEl.GetString() : null;
                _logger.LogInformation($"Preload script registered with ID: {scriptId}");

                // 4. browsingContext.reload
                await _bidiSession.SendAsync("browsingContext.reload",
                    ("context", contextId),
                    ("wait", "none"));

                _logger.LogInformation("WebDriver BiDi remote debugging setup complete.");
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to setup WebDriver BiDi debugging API");
                throw;
            }
        }
    }
}
