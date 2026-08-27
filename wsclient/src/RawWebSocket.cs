using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace WsClient
{
    public enum WsMessageType { Text, Binary, Close }

    public enum WsState { Open, Closed }

    public readonly struct WsReceiveResult
    {
        public required WsMessageType MessageType { get; init; }
        public required int Count { get; init; }
        public required bool EndOfMessage { get; init; }
    }

    /// <summary>
    /// A minimal RFC 6455 WebSocket client over a raw <see cref="Socket"/>.
    ///
    /// The browser debugger endpoints this talks to (CDP and WebDriver BiDi) are always plaintext
    /// ws://127.0.0.1:port — never wss:// — so unlike <c>System.Net.WebSockets.ClientWebSocket</c>
    /// this never needs to reference TLS. That keeps System.Net.Security/System.Net.Http's
    /// AOT footprint (several hundred KB of TLS/ASN.1/cert code, permanently reachable from
    /// ClientWebSocket regardless of scheme) out of the build entirely.
    /// </summary>
    public sealed class RawWebSocket : IDisposable
    {
        private readonly Socket _socket;
        private readonly NetworkStream _stream;
        private readonly SemaphoreSlim _sendLock = new(1, 1);

        // Frame-read state, carried across ReceiveAsync calls so a payload larger than the
        // caller's buffer — or a message fragmented across multiple WS frames — reads correctly.
        private long _frameRemaining;
        private bool _frameFin;
        private byte[]? _frameMaskKey;
        private int _maskOffset;
        private byte _messageOpcode;

        public WsState State { get; private set; } = WsState.Open;

        private RawWebSocket(Socket socket)
        {
            _socket = socket;
            _stream = new NetworkStream(socket, ownsSocket: true);
        }

        public static async Task<RawWebSocket> ConnectAsync(Uri uri, CancellationToken ct = default)
        {
            var address = IPAddress.TryParse(uri.Host, out var ip) ? ip : (await Dns.GetHostAddressesAsync(uri.Host, ct))[0];
            var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
            try
            {
                await socket.ConnectAsync(new IPEndPoint(address, uri.Port), ct);
            }
            catch
            {
                socket.Dispose();
                throw;
            }

            var ws = new RawWebSocket(socket);
            try
            {
                await ws.HandshakeAsync(uri, ct);
            }
            catch
            {
                ws.Dispose();
                throw;
            }
            return ws;
        }

        private async Task HandshakeAsync(Uri uri, CancellationToken ct)
        {
            var keyBytes = new byte[16];
            Random.Shared.NextBytes(keyBytes);
            var key = Convert.ToBase64String(keyBytes);

            var request =
                $"GET {uri.PathAndQuery} HTTP/1.1\r\n" +
                $"Host: {uri.Host}:{uri.Port}\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                $"Sec-WebSocket-Key: {key}\r\n" +
                "Sec-WebSocket-Version: 13\r\n" +
                "\r\n";

            await _stream.WriteAsync(Encoding.ASCII.GetBytes(request), ct);

            var header = Encoding.ASCII.GetString(await ReadUntilHeaderEndAsync(ct));

            var statusEnd = header.IndexOf("\r\n", StringComparison.Ordinal);
            if (statusEnd < 0 || !header.AsSpan(0, statusEnd).Contains("101", StringComparison.Ordinal))
                throw new IOException($"WebSocket handshake failed: {header.TrimEnd()}");

            var expectedAccept = ComputeAcceptKey(key);
            if (header.IndexOf($"Sec-WebSocket-Accept: {expectedAccept}", StringComparison.OrdinalIgnoreCase) < 0)
                throw new IOException("WebSocket handshake failed: Sec-WebSocket-Accept mismatch");
        }

        private async Task<byte[]> ReadUntilHeaderEndAsync(CancellationToken ct)
        {
            using var ms = new MemoryStream();
            var one = new byte[1];
            while (true)
            {
                int n = await _stream.ReadAsync(one, ct);
                if (n == 0) throw new IOException("Connection closed during WebSocket handshake");
                ms.WriteByte(one[0]);
                if (ms.Length < 4) continue;

                var buf = ms.GetBuffer();
                int len = (int)ms.Length;
                if (buf[len - 4] == '\r' && buf[len - 3] == '\n' && buf[len - 2] == '\r' && buf[len - 1] == '\n')
                    return ms.ToArray();
            }
        }

        private static string ComputeAcceptKey(string key)
        {
            const string Guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
            var hash = SHA1.HashData(Encoding.ASCII.GetBytes(key + Guid));
            return Convert.ToBase64String(hash);
        }

        public async Task SendAsync(ReadOnlyMemory<byte> payload, WsMessageType type, bool endOfMessage, CancellationToken ct)
        {
            byte opcode = type switch
            {
                WsMessageType.Text => (byte)0x1,
                WsMessageType.Binary => (byte)0x2,
                WsMessageType.Close => (byte)0x8,
                _ => throw new ArgumentOutOfRangeException(nameof(type)),
            };

            await _sendLock.WaitAsync(ct);
            try
            {
                await WriteFrameAsync(payload, opcode, endOfMessage, ct);
            }
            finally
            {
                _sendLock.Release();
            }
        }

        private async Task WriteFrameAsync(ReadOnlyMemory<byte> payload, byte opcode, bool fin, CancellationToken ct)
        {
            var maskKey = new byte[4];
            Random.Shared.NextBytes(maskKey);

            var header = new List<byte>(14) { (byte)((fin ? 0x80 : 0) | opcode) };
            int len = payload.Length;
            if (len <= 125)
            {
                header.Add((byte)(0x80 | len));
            }
            else if (len <= ushort.MaxValue)
            {
                header.Add(0x80 | 126);
                header.Add((byte)(len >> 8));
                header.Add((byte)len);
            }
            else
            {
                header.Add(0x80 | 127);
                for (int shift = 56; shift >= 0; shift -= 8)
                    header.Add((byte)((long)len >> shift));
            }
            header.AddRange(maskKey);

            var masked = payload.ToArray();
            for (int i = 0; i < masked.Length; i++)
                masked[i] ^= maskKey[i % 4];

            await _stream.WriteAsync(header.ToArray(), ct);
            if (masked.Length > 0) await _stream.WriteAsync(masked, ct);
        }

        /// <summary>
        /// Reads up to <paramref name="buffer"/>'s length worth of the current (or next) WS
        /// message's payload — mirroring ClientWebSocket.ReceiveAsync's contract closely enough
        /// for session reassembly loops. Ping/pong/close are handled transparently.
        /// </summary>
        public async Task<WsReceiveResult> ReceiveAsync(Memory<byte> buffer, CancellationToken ct)
        {
            while (true)
            {
                if (_frameRemaining == 0)
                {
                    var (opcode, fin, len, maskKey) = await ReadFrameHeaderAsync(ct);

                    if (opcode == 0x8) // close
                    {
                        State = WsState.Closed;
                        return new WsReceiveResult { MessageType = WsMessageType.Close, Count = 0, EndOfMessage = true };
                    }
                    if (opcode == 0x9) // ping — echo back as pong, keep waiting for real data
                    {
                        var pingPayload = await ReadExactAsync((int)len, maskKey, ct);
                        await SendControlFrameAsync(0xA, pingPayload, ct);
                        continue;
                    }
                    if (opcode == 0xA) // pong — nothing to do
                    {
                        await ReadExactAsync((int)len, maskKey, ct);
                        continue;
                    }

                    if (opcode != 0x0) _messageOpcode = opcode; // 0x0 = continuation, keep prior type
                    _frameRemaining = len;
                    _frameFin = fin;
                    _frameMaskKey = maskKey;
                    _maskOffset = 0;

                    if (len == 0 && fin)
                    {
                        var mt = MessageTypeFor(_messageOpcode);
                        _messageOpcode = 0;
                        return new WsReceiveResult { MessageType = mt, Count = 0, EndOfMessage = true };
                    }
                    if (len == 0) continue; // empty non-final fragment; go read the next one
                }

                int toRead = (int)Math.Min(_frameRemaining, buffer.Length);
                await ReadExactAsync(buffer[..toRead], ct);
                if (_frameMaskKey != null)
                {
                    var span = buffer.Span;
                    for (int i = 0; i < toRead; i++)
                        span[i] ^= _frameMaskKey[(_maskOffset + i) % 4];
                }
                _maskOffset += toRead;
                _frameRemaining -= toRead;

                bool endOfMessage = _frameRemaining == 0 && _frameFin;
                var messageType = MessageTypeFor(_messageOpcode);
                if (endOfMessage) _messageOpcode = 0;
                return new WsReceiveResult { MessageType = messageType, Count = toRead, EndOfMessage = endOfMessage };
            }
        }

        private static WsMessageType MessageTypeFor(byte opcode) => opcode == 0x2 ? WsMessageType.Binary : WsMessageType.Text;

        private async Task SendControlFrameAsync(byte opcode, byte[] payload, CancellationToken ct)
        {
            await _sendLock.WaitAsync(ct);
            try
            {
                await WriteFrameAsync(payload, opcode, fin: true, ct);
            }
            finally
            {
                _sendLock.Release();
            }
        }

        private async Task<(byte opcode, bool fin, long length, byte[]? maskKey)> ReadFrameHeaderAsync(CancellationToken ct)
        {
            var b = new byte[2];
            await ReadExactAsync(b, ct);

            bool fin = (b[0] & 0x80) != 0;
            byte opcode = (byte)(b[0] & 0x0F);
            bool masked = (b[1] & 0x80) != 0;
            long length = b[1] & 0x7F;

            if (length == 126)
            {
                var ext = new byte[2];
                await ReadExactAsync(ext, ct);
                length = (ext[0] << 8) | ext[1];
            }
            else if (length == 127)
            {
                var ext = new byte[8];
                await ReadExactAsync(ext, ct);
                length = 0;
                for (int i = 0; i < 8; i++) length = (length << 8) | ext[i];
            }

            byte[]? maskKey = null;
            if (masked)
            {
                byte[] mask = new byte[4];
                await ReadExactAsync(mask, ct);
                maskKey = mask;
            }

            return (opcode, fin, length, maskKey);
        }

        private async Task<byte[]> ReadExactAsync(int count, byte[]? maskKey, CancellationToken ct)
        {
            var buf = new byte[count];
            await ReadExactAsync(buf, ct);
            if (maskKey != null)
                for (int i = 0; i < count; i++) buf[i] ^= maskKey[i % 4];
            return buf;
        }

        private async Task ReadExactAsync(Memory<byte> buffer, CancellationToken ct)
        {
            int offset = 0;
            while (offset < buffer.Length)
            {
                int n = await _stream.ReadAsync(buffer[offset..], ct);
                if (n == 0) throw new IOException("WebSocket connection closed unexpectedly");
                offset += n;
            }
        }

        public void Dispose()
        {
            State = WsState.Closed;
            try { _stream.Dispose(); } catch { }
            try { _socket.Dispose(); } catch { }
        }
    }
}
