using System.Collections.Concurrent;
using System.Net.Sockets;
using System.Text.Json;
using WsClient;

namespace BidiClient
{
    /// <summary>
    /// Thrown when the browser answers a BiDi command with an error type.
    /// </summary>
    public class BidiException : Exception
    {
        public string Error { get; }
        public string? ErrorMessage { get; }

        public BidiException(string error, string message) : base($"BiDi error {error}: {message}")
        {
            Error = error;
            ErrorMessage = message;
        }
    }

    /// <summary>
    /// A minimal W3C WebDriver BiDi client: JSON-RPC over the browser's BiDi WebSocket.
    ///
    /// Reflection-free — host publishes with PublishAot and PublishTrimmed, so outgoing
    /// messages are written with Utf8JsonWriter and incoming ones are read as JsonElement.
    /// </summary>
    public class BidiSession : IDisposable
    {
        private readonly RawWebSocket _socket;
        private readonly ConcurrentDictionary<int, TaskCompletionSource<JsonElement>> _pending = new();
        private readonly ConcurrentDictionary<string, List<Func<JsonElement, Task>>> _handlers = new();
        private readonly SemaphoreSlim _sendLock = new(1, 1);
        private readonly CancellationTokenSource _cts = new();
        private int _nextId;

        private BidiSession(RawWebSocket socket) => _socket = socket;

        public static async Task<BidiSession> ConnectAsync(string url, CancellationToken ct = default)
        {
            var socket = await RawWebSocket.ConnectAsync(new Uri(url), ct);
            var session = new BidiSession(socket);
            _ = session.ReadLoopAsync();
            return session;
        }

        /// <summary>
        /// Sends a BiDi command and resolves with its "result" object.
        /// </summary>
        public async Task<JsonElement> SendAsync(string method, params (string, object?)[] args)
        {
            var id = Interlocked.Increment(ref _nextId);
            var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
            _pending[id] = tcs;

            var payload = BuildCommand(id, method, args);

            await _sendLock.WaitAsync(_cts.Token);
            try
            {
                await _socket.SendAsync(payload, WsMessageType.Text, true, _cts.Token);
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

        private static byte[] BuildCommand(int id, string method, (string, object?)[] args)
        {
            var buffer = new MemoryStream();
            using (var w = new Utf8JsonWriter(buffer))
            {
                w.WriteStartObject();
                w.WriteNumber("id", id);
                w.WriteString("method", method);

                if (args.Length > 0)
                {
                    w.WriteStartObject("params");
                    foreach (var (name, value) in args)
                    {
                        WriteProperty(w, name, value);
                    }
                    w.WriteEndObject();
                }
                else
                {
                    w.WriteStartObject("params");
                    w.WriteEndObject();
                }

                w.WriteEndObject();
            }
            return buffer.ToArray();
        }

        private static void WriteProperty(Utf8JsonWriter w, string name, object? value)
        {
            switch (value)
            {
                case null:
                    w.WriteNull(name);
                    break;
                case string s:
                    w.WriteString(name, s);
                    break;
                case bool b:
                    w.WriteBoolean(name, b);
                    break;
                case int i:
                    w.WriteNumber(name, i);
                    break;
                case long l:
                    w.WriteNumber(name, l);
                    break;
                case uint ui:
                    w.WriteNumber(name, ui);
                    break;
                case double d:
                    w.WriteNumber(name, d);
                    break;
                case JsonElement je:
                    w.WritePropertyName(name);
                    je.WriteTo(w);
                    break;
                case IEnumerable<string> strArr:
                    w.WriteStartArray(name);
                    foreach (var item in strArr) w.WriteStringValue(item);
                    w.WriteEndArray();
                    break;
                case IDictionary<string, object?> dict:
                    w.WriteStartObject(name);
                    foreach (var kvp in dict) WriteProperty(w, kvp.Key, kvp.Value);
                    w.WriteEndObject();
                    break;
                case IEnumerable<(string, object?)> tuples:
                    w.WriteStartObject(name);
                    foreach (var (k, v) in tuples) WriteProperty(w, k, v);
                    w.WriteEndObject();
                    break;
                default:
                    throw new ArgumentException(
                        $"BiDi parameter '{name}' has unsupported type {value.GetType()}. " +
                        "Only string/bool/int/long/uint/double/null/string[]/dict are supported (AOT-safe by design).");
            }
        }

        private async Task ReadLoopAsync()
        {
            var chunk = new byte[64 * 1024];
            try
            {
                while (_socket.State == WsState.Open && !_cts.IsCancellationRequested)
                {
                    using var ms = new MemoryStream();
                    WsReceiveResult result;
                    do
                    {
                        result = await _socket.ReceiveAsync(chunk, _cts.Token);
                        if (result.MessageType == WsMessageType.Close) return;
                        ms.Write(chunk, 0, result.Count);
                    } while (!result.EndOfMessage);

                    Dispatch(ms.ToArray());
                }
            }
            catch (OperationCanceledException) { }
            catch (IOException) { }
            catch (SocketException) { }
            finally
            {
                FailAllPending(new IOException("BiDi connection closed"));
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
                var type = root.TryGetProperty("type", out var typeEl) ? typeEl.GetString() : null;

                if (type == "success" || (root.TryGetProperty("id", out var idEl) && idEl.TryGetInt32(out var id) && type != "event" && type != "error"))
                {
                    if (!root.TryGetProperty("id", out var cmdIdEl) || !cmdIdEl.TryGetInt32(out var cmdId)) return;
                    if (!_pending.TryRemove(cmdId, out var tcs)) return;

                    tcs.TrySetResult(root.TryGetProperty("result", out var res)
                        ? res.Clone()
                        : default);
                    return;
                }

                if (type == "error")
                {
                    if (!root.TryGetProperty("id", out var cmdIdEl) || !cmdIdEl.TryGetInt32(out var cmdId)) return;
                    if (!_pending.TryRemove(cmdId, out var tcs)) return;

                    var err = root.TryGetProperty("error", out var errEl) ? errEl.GetString() ?? "unknown" : "unknown";
                    var msg = root.TryGetProperty("message", out var msgEl) ? msgEl.GetString() ?? "" : "";
                    tcs.TrySetException(new BidiException(err, msg));
                    return;
                }

                // Event
                if (type == "event" || root.TryGetProperty("method", out _))
                {
                    if (!root.TryGetProperty("method", out var methodEl)) return;
                    var method = methodEl.GetString();
                    if (method == null || !_handlers.TryGetValue(method, out var list)) return;

                    var payload = root.TryGetProperty("params", out var p) ? p.Clone() : default;

                    Func<JsonElement, Task>[] snapshot;
                    lock (list) snapshot = list.ToArray();

                    foreach (var handler in snapshot)
                    {
                        _ = Task.Run(() => InvokeHandlerAsync(handler, payload));
                    }
                }
            }
        }

        private static async Task InvokeHandlerAsync(Func<JsonElement, Task> handler, JsonElement payload)
        {
            try { await handler(payload); }
            catch (Exception ex) { Console.WriteLine($"[BiDi] event handler threw: {ex}"); }
        }

        public void On(string method, Func<JsonElement, Task> handler)
        {
            var list = _handlers.GetOrAdd(method, _ => new List<Func<JsonElement, Task>>());
            lock (list) list.Add(handler);
        }

        private void FailAllPending(Exception ex)
        {
            foreach (var key in _pending.Keys)
                if (_pending.TryRemove(key, out var tcs))
                    tcs.TrySetException(ex);
        }

        public void Dispose()
        {
            _cts.Cancel();
            FailAllPending(new ObjectDisposedException(nameof(BidiSession)));
            try { _socket.Dispose(); } catch { }
            _cts.Dispose();
        }
    }
}
