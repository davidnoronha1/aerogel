using System.Diagnostics;

namespace Aerogel
{
    partial class BrowserConn(
        ILogger logger,
        int remoteDebuggingPort,
        string userDataDir,
        string? browserPrefix = null,
        List<NativeCapability>? nativeCapabilities = null,
        BrowserEngine engine = BrowserEngine.Auto,
        string? browserPath = null)
    {
        private readonly ILogger _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        private readonly int _remoteDebuggingPort = remoteDebuggingPort;
        private readonly string _userDataDir = userDataDir;
        private readonly string? _browserPrefix = browserPrefix;
        private readonly BrowserEngine _engine = engine;
        private readonly string? _browserPath = browserPath;
        private List<NativeCapability> _nativeCapabilities = nativeCapabilities ?? new List<NativeCapability>();

        private string GetArguments(string url, BrowserEngine resolvedEngine, string profileDir)
        {
            if (!string.IsNullOrWhiteSpace(_browserPrefix))
            {
                return $"{_browserPrefix} --remote-debugging-port={_remoteDebuggingPort} ";
            }

            if (resolvedEngine == BrowserEngine.Firefox)
            {
                return $"-no-remote -profile \"{profileDir}\" --remote-debugging-port {_remoteDebuggingPort} -new-window \"{url}\"";
            }

            // --disable-features=OutdatedBuildDetector kills the "Chrome is out of date, relaunch
            // to update" infobar specifically — --no-first-run/--no-default-browser-check don't
            // touch it, since it's driven by the variations/component updater, not first-run state.
            return $"--new-window --app=\"{url}\" --remote-debugging-port={_remoteDebuggingPort} --user-data-dir=\"{profileDir}\" --no-first-run --no-default-browser-check --disable-features=OutdatedBuildDetector ";
        }

        public async Task LaunchWithDebugging(string url)
        {
            try
            {
                _logger.LogInformation($"Launching browser to {url}");

                var (resolvedPath, resolvedEngine) = _browserPath != null
                    ? (_browserPath, _engine == BrowserEngine.Auto ? BrowserEngine.Chrome : _engine)
                    : Platform.FindBrowser(_engine);

                if (resolvedPath == null)
                {
                    var target = _engine == BrowserEngine.Firefox ? "Firefox" : _engine == BrowserEngine.Chrome ? "Chrome, Edge, or Brave" : "supported browser (Chrome, Edge, Brave, or Firefox)";
                    throw new Exception($"No {target} found on system.");
                }

                var profileDir = resolvedEngine == BrowserEngine.Firefox
                    ? Platform.ResolveFirefoxProfileDir(_userDataDir)
                    : _userDataDir;

                Directory.CreateDirectory(profileDir);
                Platform.KillBrowsersUsingDir(profileDir, _logger);

                ProcessStartInfo startInfo = new ProcessStartInfo
                {
                    FileName = resolvedPath,
                    Arguments = GetArguments(url, resolvedEngine, profileDir),
                };
                _logger.LogInformation($"Using browser executable: {startInfo.FileName} ({resolvedEngine}) with arguments: {startInfo.Arguments}");

                var process = new Process { StartInfo = startInfo };
                process.Start();

                // If browser exits before we connect (e.g. handed off to another instance),
                // cancel the setup immediately instead of retrying for 15 seconds.
                using var cts = new CancellationTokenSource();
                _ = process.WaitForExitAsync().ContinueWith(_ => cts.Cancel());

                if (resolvedEngine == BrowserEngine.Firefox)
                {
                    await SetupFirefoxRemoteDebugging(cts.Token);
                }
                else
                {
                    await SetupRemoteDebugging(cts.Token);
                }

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
