using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Microsoft.Extensions.Logging;

namespace Aerogel
{
    partial class BrowserConn
    {
        private readonly ILogger _logger;
        private readonly int _remoteDebuggingPort;
        private readonly string _userDataDir;
        private List<NativeCapability> _nativeCapabilities;
        public BrowserConn(ILogger logger, int remoteDebuggingPort, string userDataDir, List<NativeCapability> nativeCapabilities = null)
        {
            _logger = logger ?? throw new ArgumentNullException(nameof(logger));
            _remoteDebuggingPort = remoteDebuggingPort;
            _userDataDir = userDataDir;
            _nativeCapabilities = nativeCapabilities ?? new List<NativeCapability>();
        }

        private string GetArguments(string url)
        {
            return $"--new-window --window-size=1936,1050 --app=\"{url}\" --remote-debugging-port={_remoteDebuggingPort} --user-data-dir=\"{_userDataDir}\" ";
        }

        public async Task LaunchWithDebugging(string url)
        {
            try
            {
                _logger.LogInformation("Launching browser to {Url}", url);
                ProcessStartInfo startInfo = new ProcessStartInfo();
                if (RuntimeInformation.IsOSPlatform(OSPlatform.Linux))
                {
                    startInfo.FileName = "/usr/bin/microsoft-edge";
                }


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