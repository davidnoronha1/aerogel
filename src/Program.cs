using System.CommandLine;
using System.CommandLine.Invocation;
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
        public async Task<int> AMain(string[] args)
        {

            var command = new RootCommand
            {
                Description = "Aerogel Development Environment",
            };

            var portOption = new Option<int>(
                name: "--port",
                description: "Port to run the builtin file server on",
                getDefaultValue: () => new Random().Next(2000, 8001));
            command.AddOption(portOption);

            var noServerOption = new Option<bool>(
                name: "--no-server",
                description: "Do not start the builtin file server");
            command.AddOption(noServerOption);

            var launchBrowserOption = new Option<bool>(
                name: "--launch-browser",
                description: "Launch the default web browser to the server URL",
                getDefaultValue: () => true);
            command.AddOption(launchBrowserOption);

            var appDirectoryOption = new Option<DirectoryInfo>(
               name: "--app-directory",
               description: "Directory of the web application to serve",
               getDefaultValue: () => new DirectoryInfo("./www"));
            command.AddOption(appDirectoryOption);

            var loadLibraryOption = new Option<List<FileInfo>>(
                name: "--load-library",
                description: "Load a specific library (e.g., 'aerogel')"
            )
            {
                AllowMultipleArgumentsPerToken = true
            };
            command.AddOption(loadLibraryOption);



            command.SetHandler(async (port, noServer, launchBrowser, loadLibrary, appDirectory) =>
            {
                var tasks = new List<Task>();


                if (!noServer)
                {
                    var server = new FileServer(
                    baseDirectory: appDirectory?.FullName ?? "./www",
                    prefix: $"http://localhost:{port}/",
                    logger: _logger);
                    tasks.Add(server.StartAsync());
                }

                if (loadLibrary == null || loadLibrary.Count == 0)
                {
                    _logger.LogWarning("No native specified to load, only launching browser.");
                }

                var nativeCapabilities = loadLibrary != null && loadLibrary.Count > 0 ? new NativeCapability(loadLibrary.First(), _logger) : null;


                if (launchBrowser == true)
                {
                    var debuggingPort = new Random().Next(10_000, 60_000); // Random port for remote debugging
                    var dataDir = Path.Join(System.IO.Path.GetTempPath(), "aerogel"); // Use system temp path for user data dir
                    var browser = new BrowserConn(
                        logger: _logger,
                        remoteDebuggingPort: debuggingPort, // Example offset for remote debugging
                        userDataDir: dataDir,
                        nativeCapabilities: nativeCapabilities != null ? new List<NativeCapability> { nativeCapabilities } : new List<NativeCapability>());
                    tasks.Add(browser.LaunchWithDebugging($"http://localhost:{port}/"));
                }

                await Task.WhenAll(tasks);
                nativeCapabilities?.Dispose();
            }, portOption, noServerOption, launchBrowserOption, loadLibraryOption, appDirectoryOption);

            return await command.InvokeAsync(args);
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