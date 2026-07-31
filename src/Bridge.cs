using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;

namespace Aerogel
{
    /// <summary>
    /// The bridge data plane.
    ///
    /// Replaces the five-round-trip CDP path in WorkSystem.cs (Runtime.evaluate to drain the
    /// outbox, Runtime.evaluate to pop the blob, IO.resolveBlob, IO.read, Runtime.evaluate to
    /// deliver a base64 string) with a single WebSocket round-trip carrying raw binary. See
    /// docs/BRIDGE.md for the full rationale.
    ///
    /// It rides on the FileServer's existing HttpListener, so it is same-origin with the app
    /// and needs no extra port or dependency.
    /// </summary>
    class BridgeServer
    {
        public const string WsPath = "/_aerogel/ws";
        public const string BlobPathPrefix = "/_aerogel/blob/";

        // 8-byte header, so the payload that follows is 8-byte aligned and a typed-array view
        // over it never needs a re-copy on the JS side.
        //   request:  u32 token | u16 fnId  | u16 flags | payload
        //   response: u32 token | u16 status| u16 flags | payload
        private const int HeaderSize = 8;

        private const ushort StatusOk = 0;
        private const ushort StatusError = 1;

        private const ushort FlagWantBlobHandle = 1 << 0;

        private readonly NativeCapability? _native;
        private readonly ILogger _logger;

        /// <summary>
        /// Origin of the page that is allowed to talk to the bridge. This is the *app's*
        /// origin, not the bridge's own — with fileServer:false (which every app config uses)
        /// the page is served by Vite on its own port and the bridge listens elsewhere.
        /// </summary>
        private readonly string _origin;

        /// <summary>
        /// Random per-process secret. Baked into the injected shim source, which only the
        /// attached target receives. Without it, any page in the browser and any local process
        /// could open this socket and invoke native functions (move_to_trash included).
        /// </summary>
        public string Secret { get; } = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));

        private readonly ConcurrentDictionary<ulong, BlobHandle> _blobs = new();

        /// <summary>
        /// Native libraries here keep global state (diskspace's scan.c, gsnode's gs_init_done)
        /// and were only ever called from the single CDP handler, so they must be assumed
        /// non-reentrant. Calls are serialized; the receive loop is not, so a slow call no
        /// longer blocks reading the next request off the wire.
        /// </summary>
        private readonly SemaphoreSlim _nativeLock = new(1, 1);

        private sealed record BlobHandle(IntPtr Ptr, uint Len, DateTime Expires);

        public BridgeServer(NativeCapability? native, ILogger logger, string origin)
        {
            _native = native;
            _logger = logger;
            _origin = origin;
        }

        /// <summary>
        /// Manifest handed to the client after a successful handshake. Built from
        /// __aerogel_export_functions — the input_type/output_type strings the native library
        /// already declares but that nothing consumed before now. fnId is the index into this
        /// array, and is what request frames carry instead of a function name.
        /// </summary>
        private string BuildManifest()
        {
            var sb = new StringBuilder();
            sb.Append("{\"functions\":[");
            var fns = _native?.ExportedFunctions;
            for (int i = 0; fns != null && i < fns.Count; i++)
            {
                if (i > 0) sb.Append(',');
                sb.Append("{\"id\":").Append(i)
                  .Append(",\"name\":\"").Append(JsonEscape(fns[i].Name))
                  .Append("\",\"inputType\":\"").Append(JsonEscape(fns[i].InputType))
                  .Append("\",\"outputType\":\"").Append(JsonEscape(fns[i].OutputType))
                  .Append("\"}");
            }
            sb.Append("]}");
            return sb.ToString();
        }

        private static string JsonEscape(string s)
        {
            if (s.IndexOfAny(['"', '\\']) < 0) return s;
            return s.Replace("\\", "\\\\").Replace("\"", "\\\"");
        }

        /// <summary>
        /// Returns true if the request belonged to the bridge and has been handled.
        /// </summary>
        /// <summary>
        /// Picks a free loopback port. Same approach as the existing random remote-debugging
        /// port, but probed rather than guessed.
        /// </summary>
        public static int FindFreePort()
        {
            var l = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
            l.Start();
            var port = ((IPEndPoint)l.LocalEndpoint).Port;
            l.Stop();
            return port;
        }

        /// <summary>
        /// Runs the bridge on its own HttpListener. Used when there is no file server to
        /// piggyback on — i.e. the normal case, since every app config sets fileServer:false
        /// and lets Vite serve the page.
        /// </summary>
        public async Task RunStandaloneAsync(int port, CancellationToken ct = default)
        {
            var listener = new HttpListener();
            listener.Prefixes.Add($"http://localhost:{port}/");
            listener.Start();
            _logger.LogInformation($"Bridge listening on http://localhost:{port}{WsPath} (app origin {_origin})");

            while (!ct.IsCancellationRequested)
            {
                HttpListenerContext ctx;
                try
                {
                    ctx = await listener.GetContextAsync();
                }
                catch (HttpListenerException ex) when (ex.ErrorCode == 995)
                {
                    break;
                }

                if (!TryHandle(ctx))
                {
                    ctx.Response.StatusCode = 404;
                    ctx.Response.Close();
                }
            }

            listener.Close();
        }

        public bool TryHandle(HttpListenerContext ctx)
        {
            var path = ctx.Request.Url?.AbsolutePath ?? "";

            if (path == WsPath)
            {
                _ = HandleWebSocketAsync(ctx);
                return true;
            }

            if (path.StartsWith(BlobPathPrefix, StringComparison.Ordinal))
            {
                _ = ServeBlobAsync(ctx, path[BlobPathPrefix.Length..]);
                return true;
            }

            return false;
        }

        // --- WebSocket data plane -------------------------------------------------------

        private async Task HandleWebSocketAsync(HttpListenerContext ctx)
        {
            if (!ctx.Request.IsWebSocketRequest)
            {
                ctx.Response.StatusCode = 400;
                ctx.Response.Close();
                return;
            }

            // Any origin other than the app's own means some other page opened this socket.
            var origin = ctx.Request.Headers["Origin"];
            if (!string.IsNullOrEmpty(origin) && !string.Equals(origin, _origin, StringComparison.OrdinalIgnoreCase))
            {
                // The shim is injected into every new document, so the initial about:blank
                // tries to connect too and reports an opaque "null" origin. Rejecting it is
                // correct; logging it as a warning on every launch is just noise.
                if (origin == "null")
                    _logger.LogDebug("Ignoring bridge connection from an opaque (about:blank) origin");
                else
                    _logger.LogWarning($"Rejected bridge connection from origin '{origin}'");

                ctx.Response.StatusCode = 403;
                ctx.Response.Close();
                return;
            }

            WebSocket socket;
            try
            {
                socket = (await ctx.AcceptWebSocketAsync(subProtocol: null)).WebSocket;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to accept bridge WebSocket");
                return;
            }

            try
            {
                if (!await AuthenticateAsync(socket)) return;
                await SendTextAsync(socket, BuildManifest());
                await PumpAsync(socket);
            }
            catch (WebSocketException)
            {
                // Page navigated or closed; nothing to report.
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Bridge connection failed");
            }
            finally
            {
                // A page that took a blob handle and then navigated away would otherwise park
                // that native buffer until the next blob call happened to sweep it.
                SweepExpiredBlobs(all: true);
                socket.Dispose();
            }
        }

        private async Task<bool> AuthenticateAsync(WebSocket socket)
        {
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            var buffer = new byte[256];
            WebSocketReceiveResult result;
            try
            {
                result = await socket.ReceiveAsync(buffer, cts.Token);
            }
            catch (OperationCanceledException)
            {
                _logger.LogWarning("Bridge client did not present a token within 5s");
                return false;
            }

            var presented = Encoding.UTF8.GetString(buffer, 0, result.Count);
            // Fixed-time compare so a local attacker cannot walk the secret out byte by byte.
            if (!CryptographicOperations.FixedTimeEquals(
                    Encoding.UTF8.GetBytes(presented), Encoding.UTF8.GetBytes(Secret)))
            {
                _logger.LogWarning("Bridge client presented an invalid token");
                await socket.CloseAsync(WebSocketCloseStatus.PolicyViolation, "bad token", CancellationToken.None);
                return false;
            }

            _logger.LogInformation("Bridge client authenticated");
            return true;
        }

        private async Task PumpAsync(WebSocket socket)
        {
            // One outstanding send at a time — WebSocket.SendAsync is not re-entrant.
            var sendLock = new SemaphoreSlim(1, 1);

            while (socket.State == WebSocketState.Open)
            {
                var frame = await ReceiveFullMessageAsync(socket);
                if (frame == null) break;                    // clean close
                if (frame.Length < HeaderSize) continue;     // runt frame, ignore

                uint token = BinaryPrimitives.ReadUInt32LittleEndian(frame.AsSpan(0, 4));
                ushort fnId = BinaryPrimitives.ReadUInt16LittleEndian(frame.AsSpan(4, 2));
                ushort flags = BinaryPrimitives.ReadUInt16LittleEndian(frame.AsSpan(6, 2));

                // Dispatched off the receive loop so one slow native call (scan_step over a
                // big directory) does not stall unrelated calls behind it.
                _ = Task.Run(() => DispatchAsync(socket, sendLock, token, fnId, flags, frame));
            }
        }

        private async Task DispatchAsync(
            WebSocket socket, SemaphoreSlim sendLock,
            uint token, ushort fnId, ushort flags, byte[] frame)
        {
            try
            {
                var fns = _native?.ExportedFunctions;
                if (fns == null || fnId >= fns.Count)
                {
                    await SendErrorAsync(socket, sendLock, token, $"unknown function id {fnId}");
                    return;
                }

                var name = fns[fnId].Name;
                bool wantBlob = (flags & FlagWantBlobHandle) != 0;

                // The payload Span lives entirely inside InvokeNative — a ref struct cannot be
                // declared in an async method, so the span never appears in this frame.
                await _nativeLock.WaitAsync();
                IntPtr ptr;
                uint len;
                byte[] result;
                try
                {
                    (ptr, len, result) = InvokeNative(name, frame, wantBlob);
                }
                finally
                {
                    _nativeLock.Release();
                }

                if (wantBlob)
                {
                    // Bulk path: park the native pointer and hand back a URL. The bytes are
                    // streamed by the browser's network stack and never enter the JS heap.
                    if (ptr == IntPtr.Zero || len == 0)
                    {
                        // malloc(0) is non-null on glibc, so an empty result still owns memory.
                        // _native is non-null here — the fns == null check above returned already.
                        _native!.FreeOutput(ptr);
                        await SendErrorAsync(socket, sendLock, token, $"'{name}' returned no data");
                        return;
                    }
                    // Random rather than sequential: the handle URL is the only thing guarding
                    // this buffer from any other local process, and 1,2,3… is guessable.
                    var id = BitConverter.ToUInt64(RandomNumberGenerator.GetBytes(8));
                    _blobs[id] = new BlobHandle(ptr, len, DateTime.UtcNow.AddMinutes(5));
                    SweepExpiredBlobs();
                    await SendAsync(socket, sendLock, token, StatusOk, flags,
                        Encoding.UTF8.GetBytes($"{BlobPathPrefix}{id}"));
                    return;
                }

                if (result.Length == 0)
                {
                    // The glue's unpack-failure path sets outputDataSize to 0 (native.h's
                    // AEROGEL_EXPORT). Surface it as an error rather than an empty success,
                    // so the JS side does not hand an empty buffer to .decode().
                    await SendErrorAsync(socket, sendLock, token,
                        $"'{name}' returned no data (bad input or native-side error)");
                    return;
                }

                await SendAsync(socket, sendLock, token, StatusOk, 0, result);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, $"Bridge call {fnId} failed");
                try { await SendErrorAsync(socket, sendLock, token, ex.Message); } catch { }
            }
        }

        private (IntPtr Ptr, uint Len, byte[] Result) InvokeNative(string name, byte[] frame, bool wantBlob)
        {
            var payload = frame.AsSpan(HeaderSize);
            if (wantBlob)
            {
                var (p, l) = _native!.CallRaw(name, payload);
                return (p, l, Array.Empty<byte>());
            }
            return (IntPtr.Zero, 0, _native!.CallBytes(name, payload));
        }

        /// <summary>
        /// Reassembles a fragmented WebSocket message. Returns null on close.
        /// There is deliberately no size cap here — the old IO.read path silently truncated
        /// at 1 MB (WorkSystem.cs:74) and that is exactly the bug this replaces.
        /// </summary>
        private static async Task<byte[]?> ReceiveFullMessageAsync(WebSocket socket)
        {
            var chunk = new byte[64 * 1024];
            using var ms = new MemoryStream();
            while (true)
            {
                WebSocketReceiveResult result;
                try
                {
                    result = await socket.ReceiveAsync(chunk, CancellationToken.None);
                }
                catch (WebSocketException)
                {
                    return null;
                }

                if (result.MessageType == WebSocketMessageType.Close)
                {
                    await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, null, CancellationToken.None);
                    return null;
                }

                ms.Write(chunk, 0, result.Count);
                if (result.EndOfMessage) return ms.ToArray();
            }
        }

        private static Task SendTextAsync(WebSocket socket, string text) =>
            socket.SendAsync(
                new ArraySegment<byte>(Encoding.UTF8.GetBytes(text)),
                WebSocketMessageType.Text, true, CancellationToken.None);

        private static async Task SendAsync(
            WebSocket socket, SemaphoreSlim sendLock,
            uint token, ushort status, ushort flags, ReadOnlyMemory<byte> payload)
        {
            var frame = new byte[HeaderSize + payload.Length];
            BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(0, 4), token);
            BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(4, 2), status);
            BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(6, 2), flags);
            payload.Span.CopyTo(frame.AsSpan(HeaderSize));

            await sendLock.WaitAsync();
            try
            {
                if (socket.State == WebSocketState.Open)
                    await socket.SendAsync(frame, WebSocketMessageType.Binary, true, CancellationToken.None);
            }
            finally
            {
                sendLock.Release();
            }
        }

        private static Task SendErrorAsync(WebSocket socket, SemaphoreSlim sendLock, uint token, string message) =>
            SendAsync(socket, sendLock, token, StatusError, 0, Encoding.UTF8.GetBytes(message));

        // --- blob handles ---------------------------------------------------------------

        private void SweepExpiredBlobs(bool all = false)
        {
            var now = DateTime.UtcNow;
            foreach (var (id, handle) in _blobs)
            {
                if ((all || handle.Expires <= now) && _blobs.TryRemove(id, out var removed))
                    _native?.FreeOutput(removed.Ptr);
            }
        }

        /// <summary>
        /// Streams a parked native buffer straight off its pointer — no managed copy — and
        /// frees it afterwards. Handles are one-shot, so a guessed id cannot be replayed.
        /// </summary>
        private async Task ServeBlobAsync(HttpListenerContext ctx, string idText)
        {
            if (!ulong.TryParse(idText, out var id) || !_blobs.TryRemove(id, out var handle))
            {
                ctx.Response.StatusCode = 404;
                ctx.Response.Close();
                return;
            }

            try
            {
                ctx.Response.ContentType = "application/octet-stream";
                ctx.Response.ContentLength64 = handle.Len;
                // The page is cross-origin from the bridge whenever Vite is serving it, so
                // fetch(url).arrayBuffer() needs this. <img>/<video> would work without it.
                ctx.Response.Headers["Access-Control-Allow-Origin"] = _origin;
                unsafe
                {
                    using var native = new UnmanagedMemoryStream((byte*)handle.Ptr, handle.Len);
                    native.CopyTo(ctx.Response.OutputStream);
                }
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to serve blob");
            }
            finally
            {
                _native?.FreeOutput(handle.Ptr);
                try { ctx.Response.OutputStream.Close(); } catch { }
            }

            await Task.CompletedTask;
        }
    }
}
