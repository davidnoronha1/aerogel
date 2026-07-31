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

            using var ms = new MemoryStream();
            var buffer = new byte[8192];
            int n;
            while ((n = await stream.ReadAsync(buffer, ct)) > 0)
                ms.Write(buffer, 0, n);

            return ParseResponseBody(ms.ToArray(), url);
        }

        private static string ParseResponseBody(byte[] raw, string url)
        {
            var text = Encoding.ASCII.GetString(raw);
            var headerEnd = text.IndexOf("\r\n\r\n", StringComparison.Ordinal);
            if (headerEnd < 0)
                throw new HttpStatusException($"Malformed HTTP response from {url}");

            var statusLineEnd = text.IndexOf("\r\n", StringComparison.Ordinal);
            var statusLine = text[..statusLineEnd];
            var parts = statusLine.Split(' ', 3);
            if (parts.Length < 2 || !int.TryParse(parts[1], out var statusCode) || statusCode is < 200 or >= 300)
                throw new HttpStatusException($"Request to {url} failed: {statusLine}");

            // Content-Length is reliable here (Chrome's /json/version response always sets it),
            // and we sent Connection: close, so falling back to "everything after the header
            // block" if it's ever missing is also safe.
            var bodyBytes = headerEnd + 4;
            var bodyStart = raw.AsSpan(bodyBytes);
            return Encoding.UTF8.GetString(bodyStart);
        }
    }
}
