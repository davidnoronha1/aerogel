namespace Aerogel
{
    class Application
    {
        private readonly ILogger _logger;
        public Application(ILogger logger)
        {
            _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        }

        public static async Task Microapp(ILogger _logger, Configuration config, string? browserPrefix = null, PackageReader? embeddedPackage = null)
        {
            var tasks = new List<Task>();
            var appId = config.AppId;
            var fileServer = config.FileServer;
            var port = config.Port;
            var appDirectory = config.AppDirectory;
            var launchBrowser = config.LaunchBrowser;
            var loadLibrary = config.LoadLibrary;

            // A package (self-extracting, or referenced via the "package" config field) is the
            // asset/native-lib source of truth when present — appDirectory/loadLibrary above
            // are then only consulted as the build recipe for --buildPackage, not at runtime.
            var ownsPackage = embeddedPackage == null && config.Package != null;
            var package = embeddedPackage ?? (config.Package != null ? PackageReader.Open(new FileInfo(config.Package).FullName) : null);

            string? nativeLibPath = package != null
                ? package.ExtractNativeLibToTempFile()
                : (loadLibrary != null && loadLibrary.Count() > 0 ? loadLibrary.First() : null);

            if (nativeLibPath == null)
            {
                _logger.LogWarning("No native specified to load, only launching browser.");
            }

            var nativeCapabilities = nativeLibPath != null ? new NativeCapability(new FileInfo(nativeLibPath), _logger) : null;

            // The page always lives at http://localhost:{port} — served by our own file server
            // when fileServer is true, and by Vite otherwise. Either way that is the origin
            // the bridge accepts connections from.
            var appOrigin = $"http://localhost:{port}";

            BridgeServer? bridge = null;
            int bridgePort = port;

            if (nativeCapabilities != null)
            {
                bridge = new BridgeServer(nativeCapabilities, _logger, appOrigin);
                // Lets native code publish bulk buffers as blob handles (ag_blob).
                bridge.InstallHostApi();
            }

            if (fileServer)
            {
                _logger.LogInformation($"Starting file server for app with id: {appId} on port {port}" +
                    (package != null ? " serving from package" : $" serving directory: {appDirectory ?? "./www"}"));
                var server = new FileServer(
                baseDirectory: appDirectory != null ? new DirectoryInfo(appDirectory).FullName : "./www",
                prefix: $"{appOrigin}/",
                logger: _logger);
                if (package != null) server.Assets = new PackageAssetSource(package);
                // Same origin as the app: no extra port, no CORS.
                server.Bridge = bridge;
                tasks.Add(server.StartAsync());
            }
            else
            {
                if (package != null)
                {
                    _logger.LogWarning("Config has a 'package' but fileServer is false — packaged assets will never be served.");
                }
                if (bridge != null)
                {
                    // Vite owns {port}, so the bridge needs its own listener. Every app config
                    // ships fileServer:false, which makes this the normal path — the bridge must
                    // not depend on the file server being enabled.
                    bridgePort = BridgeServer.FindFreePort();
                    tasks.Add(bridge.RunStandaloneAsync(bridgePort));
                }
            }

            if (launchBrowser == true)
            {
                var debuggingPort = new Random().Next(10_000, 60_000); // Random port for remote debugging
                var dataDir = config.BrowserDataDir;
                _logger.LogInformation($"Storing browser data in {dataDir} for app with id: {appId}");
                var browserPreference = config.Browser.ToLowerInvariant() switch
                {
                    "firefox" => BrowserEngine.Firefox,
                    "chrome" => BrowserEngine.Chrome,
                    _ => BrowserEngine.Auto,
                };

                var browser = new BrowserConn(
                    _logger,
                    debuggingPort, // Example offset for remote debugging
                    dataDir,
                    browserPrefix,
                    nativeCapabilities != null ? new List<NativeCapability> { nativeCapabilities } : new List<NativeCapability>(),
                    engine: browserPreference);
                if (bridge != null)
                {
                    browser.BridgeUrl = $"ws://localhost:{bridgePort}{BridgeServer.WsPath}";
                    browser.BridgeOrigin = $"http://localhost:{bridgePort}";
                    browser.BridgeToken = bridge.Secret;
                }
                tasks.Add(browser.LaunchWithDebugging($"{appOrigin}/"));
            }

            await Task.WhenAll(tasks);
            // Dispose the native capability before the package, so the temp .so it was loaded
            // from is unloaded first — Windows can't delete a file still dlopen'd.
            nativeCapabilities?.Dispose();
            if (ownsPackage) package?.Dispose();
        }

        /// Minimal hand-rolled replacement for System.CommandLine: this app only ever needs
        /// three flat "--name value" / "--name=value" options, so pulling in a general-purpose
        /// parser costs more binary size than it's worth.
        private static Dictionary<string, string?> ParseOptions(string[] args, params string[] knownOptions)
        {
            var known = new HashSet<string>(knownOptions, StringComparer.Ordinal);
            var result = new Dictionary<string, string?>(StringComparer.Ordinal);

            for (int i = 0; i < args.Length; i++)
            {
                var arg = args[i];
                if (!arg.StartsWith("--", StringComparison.Ordinal))
                    throw new ArgumentException($"Unexpected argument: {arg}");

                string name;
                string? value;
                var eqIdx = arg.IndexOf('=');
                if (eqIdx >= 0)
                {
                    name = arg.Substring(2, eqIdx - 2);
                    value = arg.Substring(eqIdx + 1);
                }
                else
                {
                    name = arg.Substring(2);
                    if (i + 1 < args.Length && !args[i + 1].StartsWith("--", StringComparison.Ordinal))
                    {
                        value = args[++i];
                    }
                    else
                    {
                        value = null;
                    }
                }

                if (!known.Contains(name))
                    throw new ArgumentException($"Unknown option: --{name}");

                result[name] = value;
            }

            return result;
        }

        public async Task<int> AMain(string[] args)
        {
            var options = ParseOptions(args, "config", "workingDir", "browserPrefix", "buildPackage", "aerogelBinary");

            if (options.TryGetValue("workingDir", out var workingDirPath) && workingDirPath != null)
            {
                var workingDir = new DirectoryInfo(workingDirPath);
                if (!workingDir.Exists)
                {
                    throw new DirectoryNotFoundException($"Working directory not found: {workingDir.FullName}");
                }

                Directory.SetCurrentDirectory(workingDir.FullName);
                _logger.LogInformation($"Changed working directory to {workingDir.FullName}");
            }

            options.TryGetValue("config", out var configFile);
            options.TryGetValue("browserPrefix", out var browserPrefix);
            if (string.IsNullOrWhiteSpace(configFile))
            {
                throw new ArgumentException("Config file not given.");
            }
            var configFileInfo = new FileInfo(configFile);
            _logger.LogInformation($"Loading configuration from {configFileInfo.FullName}");
            var config = Configuration.FromFile(configFileInfo);

            if (options.TryGetValue("buildPackage", out var packageOut) && packageOut != null)
            {
                if (!options.TryGetValue("aerogelBinary", out var aerogelBinary) || string.IsNullOrWhiteSpace(aerogelBinary))
                    throw new ArgumentException("--buildPackage requires --aerogelBinary <path to published aerogel binary>.");

                var nativeLib = config.LoadLibrary?.FirstOrDefault()
                    ?? throw new ArgumentException("Config has no loadLibrary entry to package.");
                var frontendDir = config.AppDirectory
                    ?? throw new ArgumentException("Config has no appDirectory to package (point it at dist/).");

                var configJson = await File.ReadAllTextAsync(configFileInfo.FullName);
                PackageWriter.BuildSelfExtracting(aerogelBinary, nativeLib, frontendDir, configJson, packageOut);
                _logger.LogInformation($"Wrote self-extracting package to {packageOut}");
                return 0;
            }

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

            return 0;
        }

        public static async Task<int> Main(string[] args)
        {
            ILogger logger = new ILogger();

            // Self-extracting package check runs before any flag parsing — the whole point of
            // a package is that it needs zero CLI args (`./diskspace-package`). A plain,
            // unmodified aerogel binary has no footer, so this always returns null there and
            // execution falls through to the normal --config flow, unchanged.
            var selfPackage = PackageReader.OpenSelfPackaged();
            if (selfPackage != null)
            {
                using (selfPackage)
                {
                    var configJson = selfPackage.GetEmbeddedConfigJson()
                        ?? throw new InvalidDataException("Self-extracting package has no embedded config.");
                    var config = Configuration.FromString(configJson);
                    await Microapp(logger, config, browserPrefix: null, embeddedPackage: selfPackage);
                }
                return 0;
            }

            var app = new Application(logger);
            return await app.AMain(args);
        }
    }
}