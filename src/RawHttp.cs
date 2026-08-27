using System.Net;
using System.Net.Sockets;
using System.Text;

namespace Aerogel
{
    /// <summary>
    /// Thrown when a request completes but the server answered with a non-2xx status —
    /// mirrors HttpRequestException closely enough for the retry loop in RemoteDebugging.cs.
    /// </summary>
    class HttpStatusException : Exception
    {
        public HttpStatusException(string message) : base(message) { }
    }

    partial class Util
    {
        /// <summary>
        /// A minimal single-shot HTTP/1.1 GET over a raw socket, returning the response body.
        /// Everything this talks to is plaintext http://127.0.0.1 (the local Chrome DevTools
        /// endpoint), so unlike HttpClient this never needs to reference TLS — which keeps
        /// System.Net.Security/System.Security.Cryptography's AOT footprint out of the build.
        /// </summary>
        public static async Task<string> HttpGetAsync(string url, CancellationToken ct = default)
        {
            var uri = new Uri(url);
            var address = IPAddress.TryParse(uri.Host, out var ip) ? ip : (await Dns.GetHostAddressesAsync(uri.Host, ct))[0];

            using var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
            await socket.ConnectAsync(new IPEndPoint(address, uri.Port), ct);
            using var stream = new NetworkStream(socket, ownsSocket: false);

            var request = $"GET {uri.PathAndQuery} HTTP/1.1\r\nHost: {uri.Host}:{uri.Port}\r\nConnection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(request), ct);

            // Chrome's DevTools HTTP server keeps the connection alive regardless of the
            // "Connection: close" header above, so reading until EOF hangs forever — we have
            // to read exactly Content-Length body bytes instead of waiting for the socket to close.
            using var ms = new MemoryStream();
            var buffer = new byte[8192];
            int headerEnd = -1;
            int n;
            while (headerEnd < 0 && (n = await stream.ReadAsync(buffer, ct)) > 0)
            {
                ms.Write(buffer, 0, n);
                headerEnd = IndexOfHeaderEnd(ms.GetBuffer(), (int)ms.Length);
            }

            if (headerEnd < 0)
                throw new HttpStatusException($"Malformed HTTP response from {url}");

            var headerText = Encoding.ASCII.GetString(ms.GetBuffer(), 0, headerEnd);
            var statusLineEnd = headerText.IndexOf("\r\n", StringComparison.Ordinal);
            var statusLine = headerText[..statusLineEnd];
            var parts = statusLine.Split(' ', 3);
            if (parts.Length < 2 || !int.TryParse(parts[1], out var statusCode) || statusCode is < 200 or >= 300)
                throw new HttpStatusException($"Request to {url} failed: {statusLine}");

            var contentLength = ParseContentLength(headerText);
            var bodyStartOffset = headerEnd + 4;
            var bodyBytesSoFar = (int)ms.Length - bodyStartOffset;

            if (contentLength >= 0)
            {
                while (bodyBytesSoFar < contentLength && (n = await stream.ReadAsync(buffer, ct)) > 0)
                {
                    ms.Write(buffer, 0, n);
                    bodyBytesSoFar += n;
                }
            }
            else
            {
                // No Content-Length given — fall back to reading until the server actually closes.
                while ((n = await stream.ReadAsync(buffer, ct)) > 0)
                    ms.Write(buffer, 0, n);
            }

            return Encoding.UTF8.GetString(ms.GetBuffer(), bodyStartOffset, (int)ms.Length - bodyStartOffset);
        }

        private static int IndexOfHeaderEnd(byte[] buffer, int length)
        {
            const string marker = "\r\n\r\n";
            for (int i = 0; i <= length - marker.Length; i++)
            {
                if (buffer[i] == '\r' && buffer[i + 1] == '\n' && buffer[i + 2] == '\r' && buffer[i + 3] == '\n')
                    return i;
            }
            return -1;
        }

        private static int ParseContentLength(string headerText)
        {
            foreach (var line in headerText.Split("\r\n"))
            {
                var colon = line.IndexOf(':');
                if (colon < 0) continue;
                if (!line[..colon].Equals("Content-Length", StringComparison.OrdinalIgnoreCase)) continue;
                return int.TryParse(line[(colon + 1)..].Trim(), out var len) ? len : -1;
            }
            return -1;
        }
    }
}
