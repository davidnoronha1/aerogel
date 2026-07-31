
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
namespace Aerogel
{
    partial class FileServer
    {
        [GeneratedRegex(@"https?://localhost:\d+")]
        private static partial Regex LocalhostOriginRegex();

        private readonly HttpListener _listener = new();
        private readonly string _baseDirectory;
        private readonly string _prefix;
        private readonly string _origin;
        private readonly ILogger _logger;

        /// <summary>
        /// When set, requests under /_aerogel/ are handed to the bridge (WebSocket data plane
        /// and blob handles) instead of being resolved against the served directory.
        /// </summary>
        public BridgeServer? Bridge { get; set; }

        public string Origin => _origin;

        public FileServer(ILogger logger, string baseDirectory = "./", string prefix = "http://localhost:8080/")
        {
            _baseDirectory = Path.GetFullPath(baseDirectory);
            _prefix = prefix;
            _origin = new Uri(_prefix).GetLeftPart(UriPartial.Authority);
            _listener.Prefixes.Add(_prefix);
            _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        }

        public async Task StartAsync(CancellationToken cancellationToken = default)
        {
            _listener.Start();
            _logger.LogInformation($"Serving '{_baseDirectory}' at {_prefix}");

            while (!cancellationToken.IsCancellationRequested)
            {
                try
                {
                    var context = await _listener.GetContextAsync();
                    _ = HandleRequestAsync(context); // Fire-and-forget
                }
                catch (HttpListenerException ex) when (ex.ErrorCode == 995) // Operation aborted
                {
                    break;
                }
            }

            _listener.Close();
        }

        private async Task HandleRequestAsync(HttpListenerContext context)
        {
            if (Bridge != null && Bridge.TryHandle(context))
                return;

            string? rawUrl = Uri.UnescapeDataString(context.Request.RawUrl?.TrimStart('/') ?? "");
            if (string.IsNullOrEmpty(rawUrl) || rawUrl == "/")
            {
                rawUrl = "index.html"; // Default to index.html
            }
            string requestedPath = Path.Combine(_baseDirectory, rawUrl);
            // Console.WriteLine($"Request for: {requestedPath}");

            // Prevent directory traversal
            if (!requestedPath.StartsWith(_baseDirectory, StringComparison.OrdinalIgnoreCase))
            {
                await SendResponseAsync(context, 403, "403 - Forbidden");
                return;
            }

            if (Directory.Exists(requestedPath))
            {
                string indexFile = Path.Combine(requestedPath, "index.html");
                if (File.Exists(indexFile))
                {
                    await ServeFileAsync(context, indexFile);
                }
                else
                {
                    await ServeDirectoryListingAsync(context, requestedPath, rawUrl);
                }
            }
            else if (File.Exists(requestedPath))
            {
                if (rawUrl.EndsWith("manifest.json", StringComparison.OrdinalIgnoreCase))
                    await ServeManifestAsync(context, requestedPath);
                else
                    await ServeFileAsync(context, requestedPath);
            }
            else
            {
                await SendResponseAsync(context, 404, "404 - Not Found");
            }
        }

        private async Task ServeManifestAsync(HttpListenerContext context, string filePath)
        {
            try
            {
                string content = await File.ReadAllTextAsync(filePath, Encoding.UTF8);
                content = LocalhostOriginRegex().Replace(content, _origin);
                byte[] bytes = Encoding.UTF8.GetBytes(content);
                context.Response.ContentType = "application/manifest+json";
                context.Response.ContentLength64 = bytes.Length;
                await context.Response.OutputStream.WriteAsync(bytes, 0, bytes.Length);
            }
            catch
            {
                await SendResponseAsync(context, 500, "500 - Internal Server Error");
            }
            finally
            {
                context.Response.OutputStream.Close();
            }
        }

        private async Task ServeFileAsync(HttpListenerContext context, string filePath)
        {
            try
            {
                byte[] fileBytes = await File.ReadAllBytesAsync(filePath);
                context.Response.ContentType = Util.GetMimeType(Path.GetExtension(filePath));
                context.Response.ContentLength64 = fileBytes.Length;
                await context.Response.OutputStream.WriteAsync(fileBytes, 0, fileBytes.Length);
            }
            catch
            {
                await SendResponseAsync(context, 500, "500 - Internal Server Error");
            }
            finally
            {
                context.Response.OutputStream.Close();
            }
        }

        private async Task ServeDirectoryListingAsync(HttpListenerContext context, string directoryPath, string requestPath)
        {
            StringBuilder html = new StringBuilder();
            html.Append("<html><body><h2>Directory Listing</h2><ul>");

            foreach (var dir in Directory.GetDirectories(directoryPath))
            {
                string name = Path.GetFileName(dir) + "/";
                html.AppendFormat("<li><a href=\"{0}/\">{1}</a></li>", name, name);
            }

            foreach (var file in Directory.GetFiles(directoryPath))
            {
                string name = Path.GetFileName(file);
                html.AppendFormat("<li><a href=\"{0}\">{1}</a></li>", name, name);
            }

            html.Append("</ul></body></html>");

            byte[] buffer = Encoding.UTF8.GetBytes(html.ToString());
            context.Response.ContentType = "text/html";
            context.Response.ContentLength64 = buffer.Length;
            await context.Response.OutputStream.WriteAsync(buffer, 0, buffer.Length);
            context.Response.OutputStream.Close();
        }

        private async Task SendResponseAsync(HttpListenerContext context, int statusCode, string message)
        {
            context.Response.StatusCode = statusCode;
            byte[] errorBytes = Encoding.UTF8.GetBytes(message);
            context.Response.ContentType = "text/plain";
            context.Response.ContentLength64 = errorBytes.Length;
            await context.Response.OutputStream.WriteAsync(errorBytes, 0, errorBytes.Length);
            context.Response.OutputStream.Close();
        }
    }
}