using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Microsoft.Extensions.Logging;

namespace Aerogel
{

    partial class BrowserConn(ILogger logger, int remoteDebuggingPort, string userDataDir, List<NativeCapability>? nativeCapabilities = null)
	{
        private readonly ILogger _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        private readonly int _remoteDebuggingPort = remoteDebuggingPort;
        private readonly string _userDataDir = userDataDir;
        private List<NativeCapability> _nativeCapabilities = nativeCapabilities ?? new List<NativeCapability>();

        private string GetArguments(string url)
        {
            return $"--new-window --app=\"{url}\" --remote-debugging-port={_remoteDebuggingPort} --user-data-dir=\"{_userDataDir}\" ";
        }
        

        public async Task LaunchWithDebugging(string url)
        {
            try
            {
                _logger.LogInformation("Launching browser to {Url}", url);
                ProcessStartInfo startInfo = new ProcessStartInfo();
                startInfo.FileName = BrowserLocator.GetBrowserPath() ?? throw new Exception("No supported browser found (Chrome, Edge, Brave)");

                startInfo.Arguments = GetArguments(url);
                _logger.LogInformation("Using browser executable: {Executable} with arguments: {Arguments}", startInfo.FileName, startInfo.Arguments);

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