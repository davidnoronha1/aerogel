
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
namespace Aerogel
{
    /// <summary>
    /// Resolves a request path to file bytes + content type, regardless of whether the app's
    /// assets live on disk or inside a gzip package — FileServer routes every read through
    /// this instead of branching on which one it has.
    /// </summary>
    internal interface IAssetSource
    {
        (byte[] Bytes, string ContentType)? TryRead(string relativePath);
    }

    internal sealed class DiskAssetSource : IAssetSource
    {
        public readonly string BaseDirectory;

        public DiskAssetSource(string baseDirectory)
        {
            BaseDirectory = Path.GetFullPath(baseDirectory);
        }

        public (byte[] Bytes, string ContentType)? TryRead(string relativePath)
        {
            var requestedPath = ResolvePath(relativePath);
            if (requestedPath == null || !File.Exists(requestedPath)) return null;
            return (File.ReadAllBytes(requestedPath), Util.GetMimeType(Path.GetExtension(requestedPath)));
        }

        /// <summary>Resolves relativePath under BaseDirectory, or null on directory traversal.</summary>
        public string? ResolvePath(string relativePath)
        {
            var requestedPath = Path.Combine(BaseDirectory, relativePath);
            return requestedPath.StartsWith(BaseDirectory, StringComparison.OrdinalIgnoreCase) ? requestedPath : null;
        }
    }

    internal sealed class PackageAssetSource : IAssetSource
    {
        private readonly PackageReader _package;

        public PackageAssetSource(PackageReader package) => _package = package;

        public (byte[] Bytes, string ContentType)? TryRead(string relativePath)
        {
            var bytes = _package.TryGetAsset(relativePath);
            if (bytes == null) return null;
            var contentType = _package.GetContentType(relativePath) ?? Util.GetMimeType(Path.GetExtension(relativePath));
            return (bytes, contentType);
        }
    }

    partial class FileServer
    {
        [GeneratedRegex(@"https?://localhost:\d+")]
        private static partial Regex LocalhostOriginRegex();

        private readonly HttpListener _listener = new();
        private readonly string _prefix;
        private readonly string _origin;
        private readonly ILogger _logger;

        /// <summary>
        /// When set, requests under /_aerogel/ are handed to the bridge (WebSocket data plane
        /// and blob handles) instead of being resolved against the served directory.
        /// </summary>
        public BridgeServer? Bridge { get; set; }

        /// <summary>
        /// Swaps the asset source at runtime — set to a PackageAssetSource to serve a package's
        /// assets instead of the disk directory this FileServer was constructed with.
        /// </summary>
        public IAssetSource Assets { get; set; }

        public string Origin => _origin;

        public FileServer(ILogger logger, string baseDirectory = "./", string prefix = "http://localhost:8080/")
        {
            Assets = new DiskAssetSource(baseDirectory);
            _prefix = prefix;
            _origin = new Uri(_prefix).GetLeftPart(UriPartial.Authority);
            _listener.Prefixes.Add(_prefix);
            _logger = logger ?? throw new ArgumentNullException(nameof(logger));
        }

        public async Task StartAsync(CancellationToken cancellationToken = default)
        {
            _listener.Start();
            _logger.LogInformation($"Serving at {_prefix}");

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

            // Directory listing and the manifest.json origin-rewrite only make sense against a
            // real directory tree — packages have neither, so these stay disk-only.
            if (Assets is DiskAssetSource disk)
            {
                var requestedPath = disk.ResolvePath(rawUrl);
                if (requestedPath == null)
                {
                    await SendResponseAsync(context, 403, "403 - Forbidden");
                    return;
                }

                if (Directory.Exists(requestedPath))
                {
                    string indexFile = Path.Combine(requestedPath, "index.html");
                    if (File.Exists(indexFile))
                        rawUrl = Path.GetRelativePath(disk.BaseDirectory, indexFile).Replace(Path.DirectorySeparatorChar, '/');
                    else
                    {
                        await ServeDirectoryListingAsync(context, requestedPath, rawUrl);
                        return;
                    }
                }
                else if (rawUrl.EndsWith("manifest.json", StringComparison.OrdinalIgnoreCase) && File.Exists(requestedPath))
                {
                    await ServeManifestAsync(context, requestedPath);
                    return;
                }
            }

            await ServeAssetAsync(context, rawUrl);
        }

        private async Task ServeAssetAsync(HttpListenerContext context, string rawUrl)
        {
            try
            {
                var asset = Assets.TryRead(rawUrl);
                if (asset == null)
                {
                    await SendResponseAsync(context, 404, "404 - Not Found");
                    return;
                }
                var (bytes, contentType) = asset.Value;
                context.Response.ContentType = contentType;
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
