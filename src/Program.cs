using System.CommandLine;
using System.CommandLine.Invocation;
using System.Reflection.Metadata;
using ChromeProtocol.Domains;
using Microsoft.Extensions.Logging;

namespace Aerogel
{
    class Application
    {
        private readonly ILogger _logger;
        public Application(ILogger logger)
        {
            _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        }

        public static async Task Microapp(ILogger _logger, Configuration config)
        {
            var tasks = new List<Task>();
            var appId = config.GetNullable<string>("appId");
            var fileServer = config.Get("fileServer", true);
            var port = config.Get("port", 8080);
            var appDirectory = config.GetNullable<string>("appDirectory");
            var launchBrowser = config.Get("launchBrowser", true);
            var loadLibrary = config.GetNullable<IEnumerable<string>>("loadLibrary");

            if (fileServer)
            {
                var server = new FileServer(
                baseDirectory: appDirectory != null ? new DirectoryInfo(appDirectory).FullName : "./www",
                prefix: $"http://localhost:{port}/",
                logger: _logger);
                tasks.Add(server.StartAsync());
            }

            if (loadLibrary == null || loadLibrary.Count() == 0)
            {
                _logger.LogWarning("No native specified to load, only launching browser.");
            }

            var nativeCapabilities = loadLibrary != null && loadLibrary.Count() > 0 ? new NativeCapability(new FileInfo(loadLibrary.First()), _logger) : null;


            if (launchBrowser == true)
            {
                var debuggingPort = new Random().Next(10_000, 60_000); // Random port for remote debugging
                var dataDir = appId != null ? Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData) + $"/aerogel/{appId}" : Path.GetTempPath() + "/aerogel";
                _logger.LogInformation("Storing browser data in {DataDir} for app with id: {AppId}", dataDir, appId);
                var browser = new BrowserConn(
                    logger: _logger,
                    remoteDebuggingPort: debuggingPort, // Example offset for remote debugging
                    userDataDir: dataDir,
                    nativeCapabilities: nativeCapabilities != null ? new List<NativeCapability> { nativeCapabilities } : new List<NativeCapability>());
                tasks.Add(browser.LaunchWithDebugging($"http://localhost:{port}/"));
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

            var configOption = new Option<FileInfo>("--config")
            {
                Description = "Path to configuration file",
                Required = true
            };
            command.Options.Add(configOption);


            command.SetAction(async (parseResult) =>
            {
                var configFile = parseResult.GetValue(configOption);
                if (null == configFile)
                {
                    throw new ArgumentException("Config file not given.");
                }
                _logger.LogInformation("Loading configuration from {ConfigFile}", configFile.FullName);
                var config = Configuration.FromFile(configFile);
                if (config.Get("performInstallOnFirstRun", false))
                {
                    var install = new Installer(_logger, config);
                    await install.PerformInstallation();
                }
                else
                {
                    await Microapp(_logger,config);
                }
            });

            ParseResult result = command.Parse(args);
            return await result.InvokeAsync();
        }

        public static async Task<int> Main(string[] args)
        {
            using ILoggerFactory factory = LoggerFactory.Create(builder => builder.AddFilter("aerogel", LogLevel.Debug).AddConsole());
            ILogger logger = factory.CreateLogger("aerogel");
            var app = new Application(logger);
            return await app.AMain(args);
        }
    }
}