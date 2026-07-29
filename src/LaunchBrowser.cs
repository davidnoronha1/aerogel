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
            var minimalBrowserArgs = $"--remote-debugging-port={_remoteDebuggingPort} ";
            var fullBrowserArgs = $"--new-window --app=\"{url}\" --remote-debugging-port={_remoteDebuggingPort} --user-data-dir=\"{_userDataDir}\" ";
            if (string.IsNullOrWhiteSpace(_browserPrefix))
            {
                return fullBrowserArgs;
            }

            return $"{_browserPrefix} {minimalBrowserArgs}";
        }
        

        public async Task LaunchWithDebugging(string url)
        {
            try
            {
                _logger.LogInformation($"Launching browser to {url}");
                ProcessStartInfo startInfo = new ProcessStartInfo();
                startInfo.FileName = BrowserLocator.GetBrowserPath() ?? throw new Exception("No supported browser found (Chrome, Edge, Brave)");

                startInfo.Arguments = GetArguments(url);
                _logger.LogInformation($"Using browser executable: {startInfo.FileName} with arguments: {startInfo.Arguments}");

                var process = new Process
                {
                    StartInfo = startInfo,
                };
                process.Start();
                Thread.Sleep(1000); // Give the browser some time to start
                var t1 = SetupRemoteDebugging();
                var t2 = process.WaitForExitAsync();

                await Task.WhenAll(t1, t2);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to launch browser");
            }
        }
    }
}