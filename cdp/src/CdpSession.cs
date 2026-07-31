using System.Collections.Concurrent;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;

namespace CdpClient
{
    /// <summary>
    /// Thrown when the browser answers a command with an "error" member.
    /// </summary>
    public class CdpException : Exception
    {
        public int Code { get; }

        public CdpException(int code, string message) : base($"CDP error {code}: {message}")
            => Code = code;
    }

    /// <summary>
    /// A minimal Chrome DevTools Protocol client: JSON-RPC over the browser's debugger
    /// WebSocket.
    ///
    /// Deliberately reflection-free — the host publishes with PublishAot and PublishTrimmed,
    /// so outgoing messages are written with Utf8JsonWriter and incoming ones are read as
    /// JsonElement rather than deserialized into generated types.
    ///
    /// Note this is only the *control* plane: window/target management, script injection,
    /// lifecycle. Application data goes over the bridge WebSocket instead (see
    /// docs/BRIDGE.md) — routing it through Runtime.evaluate costs five round-trips and two
    /// base64 conversions per call.
    /// </summary>
    public class CdpSession : IDisposable
    {
        private readonly ClientWebSocket _socket;
        private readonly ConcurrentDictionary<int, TaskCompletionSource<JsonElement>> _pending = new();
        private readonly ConcurrentDictionary<string, List<Subscription>> _handlers = new();
        private readonly SemaphoreSlim _sendLock = new(1, 1);
        private readonly CancellationTokenSource _cts = new();
        private int _nextId;

        private CdpSession(ClientWebSocket socket) => _socket = socket;

        public static async Task<CdpSession> ConnectAsync(string url, CancellationToken ct = default)
        {
            var socket = new ClientWebSocket();
            await socket.ConnectAsync(new Uri(url), ct);
            var session = new CdpSession(socket);
            _ = session.ReadLoopAsync();
            return session;
        }

        /// <summary>
        /// Sends a command and resolves with its "result" object (not the whole envelope).
        /// </summary>
        public Task<JsonElement> SendAsync(string method, params (string, object?)[] args)
            => SendAsync(method, null, args);

        internal async Task<JsonElement> SendAsync(string method, string? sessionId, params (string, object?)[] args)
        {
            var id = Interlocked.Increment(ref _nextId);
            var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
            _pending[id] = tcs;

            var payload = BuildCommand(id, method, sessionId, args);

            await _sendLock.WaitAsync(_cts.Token);
            try
            {
                await _socket.SendAsync(payload, WebSocketMessageType.Text, true, _cts.Token);
            }
            catch
            {
                _pending.TryRemove(id, out _);
                throw;
            }
            finally
            {
                _sendLock.Release();
            }

            return await tcs.Task;
        }

        private static byte[] BuildCommand(int id, string method, string? sessionId, (string, object?)[] args)
        {
            var buffer = new MemoryStream();
            using (var w = new Utf8JsonWriter(buffer))
            {
                w.WriteStartObject();
                w.WriteNumber("id", id);
                w.WriteString("method", method);
                if (sessionId != null) w.WriteString("sessionId", sessionId);

                // CDP tolerates an absent params, but not a null one.
                if (args.Length > 0)
                {
                    w.WriteStartObject("params");
                    foreach (var (name, value) in args) WriteValue(w, name, value);
                    w.WriteEndObject();
                }

                w.WriteEndObject();
            }
            return buffer.ToArray();
        }

        // Only the primitive shapes the call sites actually pass. Anything else would need
        // reflection to serialize, which AOT/trimming rules out — fail loudly instead.
        private static void WriteValue(Utf8JsonWriter w, string name, object? value)
        {
            switch (value)
            {
                case null: w.WriteNull(name); break;
                case string s: w.WriteString(name, s); break;
                case bool b: w.WriteBoolean(name, b); break;
                case int i: w.WriteNumber(name, i); break;
                case long l: w.WriteNumber(name, l); break;
                case uint ui: w.WriteNumber(name, ui); break;
                case double d: w.WriteNumber(name, d); break;
                default:
                    throw new ArgumentException(
                        $"CDP parameter '{name}' has unsupported type {value.GetType()}. " +
                        "Only string/bool/int/long/uint/double/null are supported (AOT-safe by design).");
            }
        }

        private async Task ReadLoopAsync()
        {
            var chunk = new byte[64 * 1024];
            try
            {
                while (_socket.State == WebSocketState.Open && !_cts.IsCancellationRequested)
                {
                    // CDP messages get large — the legacy bridge path pushes base64 payloads
                    // through Runtime.evaluate — so reassemble fragments before parsing.
                    using var ms = new MemoryStream();
                    WebSocketReceiveResult result;
                    do
                    {
                        result = await _socket.ReceiveAsync(chunk, _cts.Token);
                        if (result.MessageType == WebSocketMessageType.Close) return;
                        ms.Write(chunk, 0, result.Count);
                    } while (!result.EndOfMessage);

                    Dispatch(ms.ToArray());
                }
            }
            catch (OperationCanceledException) { }
            catch (WebSocketException) { }
            finally
            {
                FailAllPending(new IOException("CDP connection closed"));
            }
        }

        private void Dispatch(byte[] raw)
        {
            JsonDocument doc;
            try { doc = JsonDocument.Parse(raw); }
            catch (JsonException) { return; }

            using (doc)
            {
                var root = doc.RootElement;

                if (root.TryGetProperty("id", out var idEl) && idEl.TryGetInt32(out var id))
                {
                    if (!_pending.TryRemove(id, out var tcs)) return;

                    if (root.TryGetProperty("error", out var err))
                    {
                        var code = err.TryGetProperty("code", out var c) && c.TryGetInt32(out var ci) ? ci : 0;
                        var msg = err.TryGetProperty("message", out var m) ? m.GetString() ?? "" : "";
                        tcs.TrySetException(new CdpException(code, msg));
                        return;
                    }

                    // Clone() detaches the element from the document's pooled buffer. Callers
                    // hold these across awaits (WorkSystem.cs reads .GetProperty("result")
                    // long after this method returns), so returning an attached element would
                    // hand them freed memory.
                    tcs.TrySetResult(root.TryGetProperty("result", out var res)
                        ? res.Clone()
                        : default);
                    return;
                }

                // No id -> an event.
                if (!root.TryGetProperty("method", out var methodEl)) return;
                var method = methodEl.GetString();
                if (method == null || !_handlers.TryGetValue(method, out var list)) return;

                var sessionId = root.TryGetProperty("sessionId", out var sidEl) ? sidEl.GetString() : null;
                var payload = root.TryGetProperty("params", out var p) ? p.Clone() : default;

                Subscription[] snapshot;
                lock (list) snapshot = list.ToArray();

                foreach (var sub in snapshot)
                {
                    // A scoped subscription only sees its own target's events; a null filter
                    // (browser-level) sees everything.
                    if (sub.SessionId != null && sub.SessionId != sessionId) continue;

                    // Off the read loop, deliberately. Handlers call back into SendAsync
                    // (JSApi.cs's Runtime.bindingCalled -> RecieveNewWorkItem -> SendAsync),
                    // and awaiting them inline would block the very loop that must read the
                    // reply — a guaranteed deadlock on the first call.
                    var handler = sub.Handler;
                    _ = Task.Run(() => InvokeHandlerAsync(handler, payload));
                }
            }
        }

        private readonly record struct Subscription(string? SessionId, Func<JsonElement, Task> Handler);

        private static async Task InvokeHandlerAsync(Func<JsonElement, Task> handler, JsonElement payload)
        {
            try { await handler(payload); }
            catch (Exception ex) { Console.WriteLine($"[CDP] event handler threw: {ex}"); }
        }

        /// <summary>
        /// Subscribes to an event. <paramref name="sessionId"/> filters to a single attached
        /// target; null receives events from every session.
        /// </summary>
        internal void On(string method, string? sessionId, Func<JsonElement, Task> handler)
        {
            var list = _handlers.GetOrAdd(method, _ => new List<Subscription>());
            lock (list) list.Add(new Subscription(sessionId, handler));
        }

        public void On(string method, Func<JsonElement, Task> handler) => On(method, null, handler);

        /// <summary>
        /// A view over this connection bound to one attached target. CDP multiplexes every
        /// session over the single browser socket, tagged by sessionId.
        /// </summary>
        public CdpScopedSession CreateScoped(string? sessionId) => new(this, sessionId);

        private void FailAllPending(Exception ex)
        {
            foreach (var key in _pending.Keys)
                if (_pending.TryRemove(key, out var tcs))
                    tcs.TrySetException(ex);
        }

        public void Dispose()
        {
            _cts.Cancel();
            FailAllPending(new ObjectDisposedException(nameof(CdpSession)));
            try { _socket.Dispose(); } catch { }
            _cts.Dispose();
        }
    }

    /// <summary>
    /// Commands and events scoped to one attached target's sessionId.
    /// </summary>
    public class CdpScopedSession
    {
        private readonly CdpSession _session;
        private readonly string? _sessionId;

        internal CdpScopedSession(CdpSession session, string? sessionId)
        {
            _session = session;
            _sessionId = sessionId;
        }

        public Task<JsonElement> SendAsync(string method, params (string, object?)[] args)
            => _session.SendAsync(method, _sessionId, args);

        public void On(string method, Func<JsonElement, Task> handler)
            => _session.On(method, _sessionId, handler);
    }
}
