using System.Diagnostics;

namespace Aerogel
{
    partial class BrowserConn(ILogger logger, int remoteDebuggingPort, string userDataDir, string? browserPrefix = null, List<NativeCapability>? nativeCapabilities = null)
	{
        private readonly ILogger _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        private readonly int _remoteDebuggingPort = remoteDebuggingPort;
        private readonly string _userDataDir = userDataDir;
        private readonly string? _browserPrefix = browserPrefix;
        private List<NativeCapability> _nativeCapabilities = nativeCapabilities ?? new List<NativeCapability>();

        private string GetArguments(string url)
        {
            var fullBrowserArgs = $"--new-window --app=\"{url}\" --remote-debugging-port={_remoteDebuggingPort} --user-data-dir=\"{_userDataDir}\" ";
            if (string.IsNullOrWhiteSpace(_browserPrefix))
                return fullBrowserArgs;

            return $"{_browserPrefix} --remote-debugging-port={_remoteDebuggingPort} ";
        }

        public async Task LaunchWithDebugging(string url)
        {
            try
            {
                _logger.LogInformation($"Launching browser to {url}");

                Platform.KillBrowsersUsingDir(_userDataDir, _logger);

                ProcessStartInfo startInfo = new ProcessStartInfo
                {
                    FileName = Platform.FindBrowserPath() ?? throw new Exception("No supported browser found (Chrome, Edge, Brave)"),
                    Arguments = GetArguments(url),
                };
                _logger.LogInformation($"Using browser executable: {startInfo.FileName} with arguments: {startInfo.Arguments}");

                var process = new Process { StartInfo = startInfo };
                process.Start();

                // If Chrome exits before we connect (e.g. handed off to another instance),
                // cancel the setup immediately instead of retrying for 15 seconds.
                using var cts = new CancellationTokenSource();
                _ = process.WaitForExitAsync().ContinueWith(_ => cts.Cancel());

                await SetupRemoteDebugging(cts.Token);
                await process.WaitForExitAsync();
            }
            catch (OperationCanceledException)
            {
                _logger.LogError("Browser exited before the debugging connection could be established.");
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to launch browser");
            }
        }
    }
}
