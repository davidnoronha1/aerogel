using System;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Extensions.Logging;
using System.Web;

namespace Aerogel
{
    class FileServer
    {
        private readonly HttpListener _listener = new();
        private readonly string _baseDirectory;
        private readonly string _prefix;
        private readonly ILogger _logger;

        public FileServer(ILogger logger, string baseDirectory = "./", string prefix = "http://localhost:8080/")
        {
            _baseDirectory = Path.GetFullPath(baseDirectory);
            _prefix = prefix;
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
            string? rawUrl = HttpUtility.UrlDecode(context.Request.RawUrl?.TrimStart('/'));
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
                await ServeFileAsync(context, requestedPath);
            }
            else
            {
                await SendResponseAsync(context, 404, "404 - Not Found");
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