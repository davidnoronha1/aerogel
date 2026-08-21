using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.IO.Compression;
using System.Net;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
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
        //
        // A call's fnId may name either a sync function (reply comes back on this same
        // dispatch) or an async one declared via AEROGEL_EXPORT_ASYNC/AEROGEL_EXPORTA_ASYNC
        // (see runtime/aerogel_export.h) — the client doesn't need to say which; the host
        // knows from the manifest and simply defers the StatusOk/StatusError reply until the
        // native side calls back, however long that takes. No new client-facing API: it's the
        // exact same call()/callFn() promise, just resolved later.
        //
        // Request flags:
        //   bit 0 (0x1) FlagMessage — a one-way pub/sub send (see StatusMessage below), not a
        //                             function call. fnId is ignored; payload is
        //                             u16 topicLen | topic | data. Acked with StatusOk (empty)
        //                             once handed to the native library, if it wants messages
        //                             at all (__aerogel_on_message is optional).
        //
        // Response flags:
        //   bit 0 (0x1) FlagCompressed — payload is gzip. Set only when compression was tried
        //                                and actually shrank the payload (see TryGzip).
        private const int HeaderSize = 8;

        private const ushort StatusOk = 0;
        private const ushort StatusError = 1;
        private const ushort StatusMessage = 5;    // basic pub/sub, always token 0: u16 topicLen | topic | data

        private const ushort FlagMessage = 0x1;
        private const ushort FlagCompressed = 0x1; // response-side; same bit, opposite direction

        /// <summary>
        /// Sockets currently attached to this bridge, so a native ag_send()/JS onMessage()
        /// broadcast (which isn't a reply to anything) has somewhere to go. Registered once
        /// the handshake succeeds, removed when the connection ends.
        /// </summary>
        private readonly ConcurrentDictionary<WebSocket, SemaphoreSlim> _connections = new();

        /// <summary>
        /// Above this size, a response payload is gzipped before being framed — small calls pay
        /// pure round-trip cost anyway (docs/BRIDGE.md §5), so compressing them just burns CPU
        /// for nothing.
        /// </summary>
        private const int CompressionThreshold = 8 * 1024;

        /// <summary>
        /// Async calls awaiting their deferred reply, keyed by the call's own token — see
        /// DeliverAsyncResult. An entry lives here from the moment an async function's
        /// delegate is invoked until it (eventually) calls back via async_result.
        /// </summary>
        private readonly ConcurrentDictionary<uint, (WebSocket Socket, SemaphoreSlim SendLock)> _pendingAsyncCalls = new();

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

        private sealed record BlobHandle(IntPtr Ptr, uint Len, string Mime, bool Owned, DateTime Expires);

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
                  .Append("\",\"async\":").Append(fns[i].IsAsync ? "true" : "false")
                  .Append('}');
            }
            sb.Append("],\"messages\":[");
            var msgs = _native?.Messages;
            for (int i = 0; msgs != null && i < msgs.Count; i++)
            {
                var m = msgs[i];
                if (i > 0) sb.Append(',');
                sb.Append("{\"name\":\"").Append(JsonEscape(m.Name))
                  .Append("\",\"size\":").Append(m.Size)
                  .Append(",\"align\":").Append(m.Align)
                  .Append(",\"fields\":[");
                for (int j = 0; j < m.Fields.Count; j++)
                {
                    var f = m.Fields[j];
                    if (j > 0) sb.Append(',');
                    sb.Append("{\"name\":\"").Append(JsonEscape(f.Name))
                      .Append("\",\"type\":").Append(f.Type)
                      .Append(",\"elem\":").Append(f.ElemType)
                      .Append(",\"offset\":").Append(f.Offset)
                      .Append(",\"msg\":");
                    if (f.Msg == null) sb.Append("null");
                    else sb.Append('"').Append(JsonEscape(f.Msg)).Append('"');
                    sb.Append('}');
                }
                sb.Append("]}");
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
            // Registered for the connection's lifetime so BroadcastMessage (native ag_send(),
            // unsolicited) has somewhere to write regardless of what's in flight.
            _connections[socket] = sendLock;

            try
            {
                while (socket.State == WebSocketState.Open)
                {
                    var frame = await ReceiveFullMessageAsync(socket);
                    if (frame == null) break;                    // clean close
                    if (frame.Length < HeaderSize) continue;     // runt frame, ignore

                    uint token = BinaryPrimitives.ReadUInt32LittleEndian(frame.AsSpan(0, 4));
                    ushort fnId = BinaryPrimitives.ReadUInt16LittleEndian(frame.AsSpan(4, 2));
                    ushort flags = BinaryPrimitives.ReadUInt16LittleEndian(frame.AsSpan(6, 2));

                    // Dispatched off the receive loop so one slow native call does not stall
                    // unrelated calls behind it.
                    _ = Task.Run(() => DispatchAsync(socket, sendLock, token, fnId, flags, frame));
                }
            }
            finally
            {
                _connections.TryRemove(socket, out _);
            }
        }

        private async Task DispatchAsync(
            WebSocket socket, SemaphoreSlim sendLock,
            uint token, ushort fnId, ushort flags, byte[] frame)
        {
            try
            {
                if ((flags & FlagMessage) != 0)
                {
                    await DispatchMessageAsync(socket, sendLock, token, frame);
                    return;
                }

                var fns = _native?.ExportedFunctions;
                if (fns == null || fnId >= fns.Count)
                {
                    await SendErrorAsync(socket, sendLock, token, $"unknown function id {fnId}");
                    return;
                }

                var fn = fns[fnId];

                if (fn.IsAsync)
                {
                    // The reply to `token` is deferred until the native side calls back via
                    // async_result — DeliverAsyncResult sends it whenever that happens,
                    // inline (a fast validation failure) or from a background thread minutes
                    // later. Nothing here waits for it.
                    _pendingAsyncCalls[token] = (socket, sendLock);
                    await _nativeLock.WaitAsync();
                    try
                    {
                        unsafe
                        {
                            fixed (byte* inPtr = frame.AsSpan(HeaderSize))
                            {
                                fn.AsyncDelegate!((IntPtr)inPtr, (uint)(frame.Length - HeaderSize), token);
                            }
                        }
                    }
                    finally
                    {
                        _nativeLock.Release();
                    }
                    return;
                }

                // The native result is not copied into managed memory: CallRaw hands back the
                // buffer the library allocated, and SendNativeAsync writes it straight to the
                // socket. Two full-payload memcpys used to happen here for nothing.
                await _nativeLock.WaitAsync();
                IntPtr ptr;
                uint len;
                try
                {
                    (ptr, len) = InvokeNative(fn.Name, frame);
                }
                finally
                {
                    _nativeLock.Release();
                }

                if (ptr == IntPtr.Zero)
                {
                    // The glue leaves outputData null when input validation fails
                    // (ag_validate_root in runtime/aerogel.h) or an allocation failed.
                    await SendErrorAsync(socket, sendLock, token,
                        $"'{fn.Name}' returned no data (bad input or native-side error)");
                    return;
                }

                try
                {
                    await SendResultAsync(socket, sendLock, token, StatusOk, ptr, len);
                }
                finally
                {
                    _native!.FreeOutput(ptr);
                }
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, $"Bridge call {fnId} failed");
                try { await SendErrorAsync(socket, sendLock, token, ex.Message); } catch { }
            }
        }

        /// <summary>
        /// A one-way pub/sub send from JS to native (window["🦆"].send(topic, bytes)). Relayed
        /// to the library's optional __aerogel_on_message export if it declared one; a library
        /// that doesn't want inbound messages just doesn't export it, and this quietly no-ops.
        /// Always acked so the JS promise resolves, regardless of whether anything was there
        /// to receive it.
        /// </summary>
        private async Task DispatchMessageAsync(WebSocket socket, SemaphoreSlim sendLock, uint token, byte[] frame)
        {
            if (frame.Length >= HeaderSize + 2)
            {
                ushort topicLen = BinaryPrimitives.ReadUInt16LittleEndian(frame.AsSpan(HeaderSize, 2));
                int topicStart = HeaderSize + 2;
                if (topicStart + topicLen <= frame.Length)
                {
                    var topic = Encoding.UTF8.GetString(frame, topicStart, topicLen);
                    var dataStart = topicStart + topicLen;
                    // Span<byte> is a ref struct and cannot be held across an `await`, so it's
                    // sliced fresh from `frame` (a plain byte[], safe to hold) right at the
                    // point of use, after the lock is already acquired.
                    await _nativeLock.WaitAsync();
                    try { _native?.TrySendMessageToNative(topic, frame.AsSpan(dataStart)); }
                    finally { _nativeLock.Release(); }
                }
            }
            await SendAsync(socket, sendLock, token, StatusOk, 0, ReadOnlyMemory<byte>.Empty);
        }

        /// <summary>
        /// Delivers the deferred reply for an async function, wherever DispatchAsync's call
        /// left off — see the async_result host API slot in runtime/aerogel.h. `data` is an
        /// arena buffer the host now owns (freed the same way any other call result is); NULL
        /// means the native side reported failure with no payload.
        /// </summary>
        internal void DeliverAsyncResult(uint token, IntPtr data, uint len)
        {
            if (!_pendingAsyncCalls.TryRemove(token, out var target))
            {
                if (data != IntPtr.Zero) _native?.FreeOutput(data);
                return;
            }

            _ = Task.Run(async () =>
            {
                try
                {
                    if (data == IntPtr.Zero)
                        await SendErrorAsync(target.Socket, target.SendLock, token, "async call returned no data");
                    else
                        await SendResultAsync(target.Socket, target.SendLock, token, StatusOk, data, len);
                }
                finally
                {
                    if (data != IntPtr.Zero) _native?.FreeOutput(data);
                }
            });
        }

        /// <summary>
        /// Broadcasts a native ag_send()/JS-bound pub/sub message to every attached socket.
        /// Always token 0 (unsolicited — not a reply to anything) with StatusMessage.
        /// </summary>
        internal void BroadcastMessage(string topic, ReadOnlySpan<byte> data)
        {
            // Unlike a call reply, this copy is not optional: `data` points at memory the
            // synchronous ag_send() callback owns only for the duration of this call — it may
            // be freed or reused the instant SendMessageCallback returns to native code, and
            // the sends below are fire-and-forget across (possibly several) connections, so
            // nothing can hold the native pointer open long enough to stream it zero-copy.
            var topicBytes = Encoding.UTF8.GetBytes(topic);
            var payload = new byte[2 + topicBytes.Length + data.Length];
            BinaryPrimitives.WriteUInt16LittleEndian(payload.AsSpan(0, 2), (ushort)topicBytes.Length);
            topicBytes.CopyTo(payload.AsSpan(2));
            data.CopyTo(payload.AsSpan(2 + topicBytes.Length));

            foreach (var (socket, sendLock) in _connections)
                _ = SendAsync(socket, sendLock, 0, StatusMessage, 0, payload);
        }

        /// <summary>
        /// Sends a native result, compressing first when it's large enough that the round trip
        /// (not the bytes) stops being the whole cost — see CompressionThreshold. Falls back to
        /// the zero-copy path whenever compression doesn't actually shrink the payload.
        /// </summary>
        private static async Task SendResultAsync(
            WebSocket socket, SemaphoreSlim sendLock, uint token, ushort status, IntPtr ptr, uint len)
        {
            if (len > CompressionThreshold)
            {
                MemoryStream? gz;
                unsafe { gz = TryGzip(new ReadOnlySpan<byte>((void*)ptr, (int)len)); }
                if (gz != null)
                {
                    using (gz)
                    {
                        // GetBuffer(), not ToArray(): the latter copies the whole thing into a
                        // right-sized array. The buffer can be longer than Length (rounded up
                        // capacity), so the ReadOnlyMemory slice below is what makes only the
                        // real bytes visible to SendAsync — no separate copy either way.
                        var payload = new ReadOnlyMemory<byte>(gz.GetBuffer(), 0, (int)gz.Length);
                        await SendAsync(socket, sendLock, token, status, FlagCompressed, payload);
                    }
                    return;
                }
            }
            await SendNativeAsync(socket, sendLock, token, status, ptr, len);
        }

        /// <summary>
        /// Returns the gzip output stream, or null if compression didn't pay for itself
        /// (already-compressed data, or a payload too small for gzip's own header overhead to
        /// be worth it) — callers fall back to sending the original bytes uncompressed. Caller
        /// owns and disposes the returned stream.
        /// </summary>
        private static MemoryStream? TryGzip(ReadOnlySpan<byte> data)
        {
            var output = new MemoryStream(data.Length / 2 + 64);
            using (var gz = new GZipStream(output, CompressionLevel.Fastest, leaveOpen: true))
            {
                gz.Write(data);
            }
            if (output.Length < data.Length) return output;
            output.Dispose();
            return null;
        }

        // The payload Span lives entirely in here — a ref struct cannot be declared in an
        // async method, so it never appears in DispatchAsync's frame.
        private (IntPtr Ptr, uint Len) InvokeNative(string name, byte[] frame)
            => _native!.CallRaw(name, frame.AsSpan(HeaderSize));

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

        /// <summary>
        /// Above this, payload goes as its own final fragment instead of being copied into a
        /// combined header+payload buffer — same threshold and Nagle/delayed-ACK reasoning as
        /// SendNativeAsync below. Below it, one write (with its small copy) beats two small
        /// TCP segments.
        /// </summary>
        private const int SingleWriteThreshold = 64 * 1024;

        private static async Task SendAsync(
            WebSocket socket, SemaphoreSlim sendLock,
            uint token, ushort status, ushort flags, ReadOnlyMemory<byte> payload)
        {
            await sendLock.WaitAsync();
            try
            {
                if (socket.State != WebSocketState.Open) return;

                if (payload.Length <= SingleWriteThreshold)
                {
                    var frame = new byte[HeaderSize + payload.Length];
                    BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(0, 4), token);
                    BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(4, 2), status);
                    BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(6, 2), flags);
                    payload.Span.CopyTo(frame.AsSpan(HeaderSize));
                    await socket.SendAsync(frame, WebSocketMessageType.Binary, true, CancellationToken.None);
                }
                else
                {
                    var header = new byte[HeaderSize];
                    BinaryPrimitives.WriteUInt32LittleEndian(header.AsSpan(0, 4), token);
                    BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(4, 2), status);
                    BinaryPrimitives.WriteUInt16LittleEndian(header.AsSpan(6, 2), flags);
                    await socket.SendAsync(header, WebSocketMessageType.Binary, false, CancellationToken.None);
                    // payload is already managed memory (a gzip result or a broadcast buffer) —
                    // sent as-is, no NativeMemory wrapper needed.
                    await socket.SendAsync(payload, WebSocketMessageType.Binary, true, CancellationToken.None);
                }
            }
            finally
            {
                sendLock.Release();
            }
        }

        private static Task SendErrorAsync(WebSocket socket, SemaphoreSlim sendLock, uint token, string message) =>
            SendAsync(socket, sendLock, token, StatusError, 0, Encoding.UTF8.GetBytes(message));

        /// <summary>
        /// Wraps a native allocation as ReadOnlyMemory so it can go straight to the socket.
        /// </summary>
        private sealed unsafe class NativeMemory : System.Buffers.MemoryManager<byte>
        {
            private readonly byte* _ptr;
            private readonly int _len;
            public NativeMemory(IntPtr ptr, uint len) { _ptr = (byte*)ptr; _len = (int)len; }
            public override Span<byte> GetSpan() => new(_ptr, _len);
            public override System.Buffers.MemoryHandle Pin(int i = 0) => new(_ptr + i);
            public override void Unpin() { }
            protected override void Dispose(bool disposing) { }
        }

        /// <summary>
        /// Sends a native buffer without ever copying it into managed memory: the 8-byte
        /// header goes as a non-final fragment, the payload as the final one, and the browser
        /// reassembles them into a single message. Previously the payload was memcpy'd twice —
        /// once by Marshal.Copy and once into the framing array — which on a large result
        /// dominated everything the format could save.
        /// </summary>
        private static async Task SendNativeAsync(
            WebSocket socket, SemaphoreSlim sendLock, uint token, ushort status, IntPtr ptr, uint len)
        {
            // Below SingleWriteThreshold, send header+payload as ONE write. Splitting them
            // costs two small TCP segments, and Nagle holds the second until the first is
            // ACKed — measured at ~41 ms per call versus ~0.3 ms, a textbook delayed-ACK
            // stall. Above it the copy is what actually costs, so the split wins.
            await sendLock.WaitAsync();
            try
            {
                if (socket.State != WebSocketState.Open) return;

                if (len <= SingleWriteThreshold)
                {
                    var frame = new byte[HeaderSize + len];
                    WriteHeader(frame, token, status);
                    unsafe { new ReadOnlySpan<byte>((void*)ptr, (int)len).CopyTo(frame.AsSpan(HeaderSize)); }
                    await socket.SendAsync(frame, WebSocketMessageType.Binary, true, CancellationToken.None);
                }
                else
                {
                    var header = new byte[HeaderSize];
                    WriteHeader(header, token, status);
                    using var payload = new NativeMemory(ptr, len);
                    await socket.SendAsync(header, WebSocketMessageType.Binary, false, CancellationToken.None);
                    await socket.SendAsync(payload.Memory, WebSocketMessageType.Binary, true, CancellationToken.None);
                }
            }
            finally
            {
                sendLock.Release();
            }
        }

        private static void WriteHeader(byte[] frame, uint token, ushort status)
        {
            BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(0, 4), token);
            BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(4, 2), status);
            BinaryPrimitives.WriteUInt16LittleEndian(frame.AsSpan(6, 2), 0);
        }

        // --- blob publishing (called from native code) -----------------------------------
        //
        // ag_blob() in runtime/aerogel.h routes here. A 1 MB image never enters the message:
        // native hands over (ptr, len, mime), gets back a u64 the message carries as a blob
        // field, and the browser resolves that to /_aerogel/blob/{id} — streamed straight off
        // the native pointer, never touching the JS heap.

        private static BridgeServer? s_current;

        [System.Runtime.InteropServices.UnmanagedCallersOnly(
            CallConvs = new[] { typeof(System.Runtime.CompilerServices.CallConvCdecl) })]
        private static ulong PublishBlobCallback(IntPtr data, uint len, IntPtr mime, int owned)
        {
            var self = s_current;
            if (self == null || data == IntPtr.Zero || len == 0) return 0;
            var mimeStr = System.Runtime.InteropServices.Marshal.PtrToStringAnsi(mime) ?? "application/octet-stream";
            return self.RegisterBlob(data, len, mimeStr, owned != 0);
        }

        internal ulong RegisterBlob(IntPtr ptr, uint len, string mime, bool owned)
        {
            var id = BitConverter.ToUInt64(RandomNumberGenerator.GetBytes(8));
            if (id == 0) id = 1;
            _blobs[id] = new BlobHandle(ptr, len, mime, owned, DateTime.UtcNow.AddMinutes(5));
            SweepExpiredBlobs();
            return id;
        }

        // --- basic pub/sub (called from native code) --------------------------------------
        //
        // ag_send() in runtime/aerogel.h routes here — a named message straight to every
        // attached page, independent of any call. See BroadcastMessage/StatusMessage above.

        [System.Runtime.InteropServices.UnmanagedCallersOnly(
            CallConvs = new[] { typeof(System.Runtime.CompilerServices.CallConvCdecl) })]
        private static void SendMessageCallback(IntPtr topic, IntPtr data, uint len)
        {
            var self = s_current;
            if (self == null || topic == IntPtr.Zero) return;
            var topicStr = System.Runtime.InteropServices.Marshal.PtrToStringAnsi(topic) ?? "";
            unsafe
            {
                var span = data == IntPtr.Zero || len == 0
                    ? ReadOnlySpan<byte>.Empty
                    : new ReadOnlySpan<byte>((void*)data, (int)len);
                self.BroadcastMessage(topicStr, span);
            }
        }

        // --- async function results (called from native code, any thread) -----------------

        [System.Runtime.InteropServices.UnmanagedCallersOnly(
            CallConvs = new[] { typeof(System.Runtime.CompilerServices.CallConvCdecl) })]
        private static void AsyncResultCallback(uint token, IntPtr data, uint len)
        {
            s_current?.DeliverAsyncResult(token, data, len);
        }

        /// <summary>
        /// Hands the native library the callback table. Safe to call for protobuf libraries
        /// too — they simply don't export __aerogel_set_host.
        /// </summary>
        public unsafe void InstallHostApi()
        {
            s_current = this;
            _native?.InstallHostApi(&PublishBlobCallback, &SendMessageCallback, &AsyncResultCallback);
        }

        // --- blob handles ---------------------------------------------------------------

        /// <summary>
        /// AG_BLOB_OWNED means the library handed us the buffer and we free it; AG_BLOB_BORROWED
        /// means it is static or library-owned and must outlive us.
        /// </summary>
        private void ReleaseBlob(BlobHandle h)
        {
            if (h.Owned) _native?.FreeOutput(h.Ptr);
        }

        private void SweepExpiredBlobs(bool all = false)
        {
            var now = DateTime.UtcNow;
            foreach (var (id, handle) in _blobs)
            {
                if ((all || handle.Expires <= now) && _blobs.TryRemove(id, out var removed))
                    ReleaseBlob(removed);
            }
        }

        /// <summary>
        /// Streams a parked native buffer straight off its pointer — no managed copy — and
        /// frees it afterwards. Handles are one-shot, so a guessed id cannot be replayed.
        /// </summary>
        private static bool IsCompressibleMime(string mime)
        {
            var m = mime.AsSpan();
            int semi = m.IndexOf(';');
            if (semi >= 0) m = m[..semi];
            return m.StartsWith("text/", StringComparison.OrdinalIgnoreCase)
                || m.Equals("application/json", StringComparison.OrdinalIgnoreCase)
                || m.Equals("application/octet-stream", StringComparison.OrdinalIgnoreCase)
                || m.EndsWith("+xml", StringComparison.OrdinalIgnoreCase)
                || m.EndsWith("+json", StringComparison.OrdinalIgnoreCase);
        }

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
                ctx.Response.ContentType = handle.Mime;
                // The page is cross-origin from the bridge whenever Vite is serving it, so
                // fetch(url).arrayBuffer() needs this. <img>/<video> would work without it.
                ctx.Response.Headers["Access-Control-Allow-Origin"] = _origin;

                // Already-compressed formats (images, video, audio, archives, fonts) get
                // bigger, not smaller, under a second gzip pass and waste CPU doing it — only
                // worth trying for the text/structured-data blobs a native side might publish.
                var acceptEncoding = ctx.Request.Headers["Accept-Encoding"] ?? "";
                bool compressible = IsCompressibleMime(handle.Mime) && handle.Len > CompressionThreshold;

                if (compressible && acceptEncoding.Contains("br", StringComparison.OrdinalIgnoreCase))
                {
                    ctx.Response.Headers["Content-Encoding"] = "br";
                    unsafe
                    {
                        using var native = new UnmanagedMemoryStream((byte*)handle.Ptr, handle.Len);
                        using var br = new BrotliStream(ctx.Response.OutputStream, CompressionLevel.Fastest);
                        native.CopyTo(br);
                    }
                }
                else if (compressible && acceptEncoding.Contains("gzip", StringComparison.OrdinalIgnoreCase))
                {
                    ctx.Response.Headers["Content-Encoding"] = "gzip";
                    unsafe
                    {
                        using var native = new UnmanagedMemoryStream((byte*)handle.Ptr, handle.Len);
                        using var gz = new GZipStream(ctx.Response.OutputStream, CompressionLevel.Fastest);
                        native.CopyTo(gz);
                    }
                }
                else
                {
                    ctx.Response.ContentLength64 = handle.Len;
                    unsafe
                    {
                        using var native = new UnmanagedMemoryStream((byte*)handle.Ptr, handle.Len);
                        native.CopyTo(ctx.Response.OutputStream);
                    }
                }
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Failed to serve blob");
            }
            finally
            {
                ReleaseBlob(handle);
                try { ctx.Response.OutputStream.Close(); } catch { }
            }

            await Task.CompletedTask;
        }
    }
}
