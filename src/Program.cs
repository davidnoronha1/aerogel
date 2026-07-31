using System.CommandLine;

namespace Aerogel
{
    class Application
    {
        private readonly ILogger _logger;
        public Application(ILogger logger)
        {
            _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        }

        public static async Task Microapp(ILogger _logger, Configuration config, string? browserPrefix = null)
        {
            var tasks = new List<Task>();
            var appId = config.AppId;
            var fileServer = config.FileServer;
            var port = config.Port;
            var appDirectory = config.AppDirectory;
            var launchBrowser = config.LaunchBrowser;
            var loadLibrary = config.LoadLibrary;

            if (loadLibrary == null || loadLibrary.Count() == 0)
            {
                _logger.LogWarning("No native specified to load, only launching browser.");
            }

            var nativeCapabilities = loadLibrary != null && loadLibrary.Count() > 0 ? new NativeCapability(new FileInfo(loadLibrary.First()), _logger) : null;

            // The page always lives at http://localhost:{port} — served by our own file server
            // when fileServer is true, and by Vite otherwise. Either way that is the origin
            // the bridge accepts connections from.
            var appOrigin = $"http://localhost:{port}";

            BridgeServer? bridge = null;
            int bridgePort = port;

            if (nativeCapabilities != null)
                bridge = new BridgeServer(nativeCapabilities, _logger, appOrigin);

            if (fileServer)
            {
                _logger.LogInformation("Starting file server for app with id: {AppId} on port {Port} serving directory: {AppDirectory}", appId, port, appDirectory ?? "./www");
                var server = new FileServer(
                baseDirectory: appDirectory != null ? new DirectoryInfo(appDirectory).FullName : "./www",
                prefix: $"{appOrigin}/",
                logger: _logger);
                // Same origin as the app: no extra port, no CORS.
                server.Bridge = bridge;
                tasks.Add(server.StartAsync());
            }
            else if (bridge != null)
            {
                // Vite owns {port}, so the bridge needs its own listener. Every app config
                // ships fileServer:false, which makes this the normal path — the bridge must
                // not depend on the file server being enabled.
                bridgePort = BridgeServer.FindFreePort();
                tasks.Add(bridge.RunStandaloneAsync(bridgePort));
            }

            if (launchBrowser == true)
            {
                var debuggingPort = new Random().Next(10_000, 60_000); // Random port for remote debugging
                var dataDir = config.BrowserDataDir;
                _logger.LogInformation($"Storing browser data in {dataDir} for app with id: {appId}");
                var browser = new BrowserConn(
                    _logger,
                    debuggingPort, // Example offset for remote debugging
                    dataDir,
                    browserPrefix,
                    nativeCapabilities != null ? new List<NativeCapability> { nativeCapabilities } : new List<NativeCapability>());
                if (bridge != null)
                {
                    browser.BridgeUrl = $"ws://localhost:{bridgePort}{BridgeServer.WsPath}";
                    browser.BridgeOrigin = $"http://localhost:{bridgePort}";
                    browser.BridgeToken = bridge.Secret;
                }
                tasks.Add(browser.LaunchWithDebugging($"{appOrigin}/"));
            }

            await Task.WhenAll(tasks);
            nativeCapabilities?.Dispose();
        }

        public async Task<int> AMain(string[] args)
        {

            var command = new RootCommand
            {
                Description = "Aerogel Development Environment",
            };

            var configOption = new Option<string>("--config")
            {
                Description = "Path to configuration file",
                Required = true
            };
            var workingDirOption = new Option<DirectoryInfo?>("--workingDir")
            {
                Description = "Working directory to switch to before startup"
            };
            var browserPrefixOption = new Option<string?>("--browserPrefix")
            {
                Description = "Prefix browser arguments with this value"
            };
            command.Options.Add(configOption);
            command.Options.Add(workingDirOption);
            command.Options.Add(browserPrefixOption);


            command.SetAction(async (parseResult) =>
            {
                var workingDir = parseResult.GetValue(workingDirOption);
                if (workingDir != null)
                {
                    if (!workingDir.Exists)
                    {
                        throw new DirectoryNotFoundException($"Working directory not found: {workingDir.FullName}");
                    }

                    Directory.SetCurrentDirectory(workingDir.FullName);
                    _logger.LogInformation("Changed working directory to {WorkingDir}", workingDir.FullName);
                }

                var configFile = parseResult.GetValue(configOption);
                var browserPrefix = parseResult.GetValue(browserPrefixOption);
                if (string.IsNullOrWhiteSpace(configFile))
                {
                    throw new ArgumentException("Config file not given.");
                }
                var configFileInfo = new FileInfo(configFile);
                _logger.LogInformation("Loading configuration from ", configFileInfo.FullName);
                var config = Configuration.FromFile(configFileInfo);
                if (config.Get("performInstallOnFirstRun", false))
                {
                    var install = new Installer(_logger, config);
                    if (!Directory.Exists(config.BrowserDataDir))
                    {
                        _logger.LogInformation("No browser data dir found, assuming is first run, starting installation");
                        await install.PerformInstallation();
                    }
                    else if (config.Get("verifyShortcutsOnRun", false))
                    {
                        _logger.LogInformation("Verifying shortcuts on run");
                        await install.InstallShortcuts();
                        await Microapp(_logger, config, browserPrefix);
                    }
                    
                }
                else
                {
                    await Microapp(_logger, config, browserPrefix);
                }
            });

            ParseResult result = command.Parse(args);
            return await result.InvokeAsync();
        }

        public static async Task<int> Main(string[] args)
        {
            ILogger logger = new ILogger();
            var app = new Application(logger);
            return await app.AMain(args);
        }
    }
}