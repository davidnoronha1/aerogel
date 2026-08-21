using System.Reflection;

namespace Aerogel
{
  partial class BrowserConn
  {
    /// <summary>
    /// ws:// URL of the bridge data plane.
    /// </summary>
    public string? BridgeUrl { get; set; }

    /// <summary>
    /// Per-process bridge secret. Baked into the shim source, which only the attached target
    /// receives via Page.addScriptToEvaluateOnNewDocument, so an unrelated page in the same
    /// browser cannot open the socket. See docs/BRIDGE.md §2.
    /// </summary>
    public string? BridgeToken { get; set; }

    /// <summary>
    /// http:// origin of the bridge listener — equal to the app's own origin when the file
    /// server hosts the bridge, a separate port when Vite is serving the page. Blob handle
    /// fields are resolved against this.
    /// </summary>
    public string? BridgeOrigin { get; set; }

    /// <summary>
    /// The arena runtime (runtime/aerogel.js) ships as an embedded resource rather than a
    /// string literal here, so it stays real, lintable JavaScript.
    /// </summary>
    private static string LoadRuntimeJs()
    {
      var asm = Assembly.GetExecutingAssembly();
      var name = Array.Find(asm.GetManifestResourceNames(), n => n.EndsWith("aerogel.js", StringComparison.Ordinal))
                 ?? throw new InvalidOperationException("Embedded resource 'aerogel.js' not found.");
      using var stream = asm.GetManifestResourceStream(name)!;
      using var reader = new StreamReader(stream);
      return reader.ReadToEnd();
    }

    private string BuildJSApiSource() =>
        LoadRuntimeJs() + "\n" + ShimTemplate
            .Replace("__AEROGEL_BRIDGE_URL__", BridgeUrl ?? "")
            .Replace("__AEROGEL_BRIDGE_ORIGIN__", BridgeOrigin ?? "")
            .Replace("__AEROGEL_BRIDGE_TOKEN__", BridgeToken ?? "");

    // Two layers, deliberately:
    //
    //   callFn(name, Uint8Array) -> Promise<Uint8Array>   raw bytes, format-agnostic
    //   call(name, object)       -> Promise<View>         arena messages, schema-driven
    //
    // The bridge only ever moves bytes, so callFn works for any encoding — it is what
    // gsnode and demo still use with protobuf. call() is the flat-arena layer built on top,
    // using descriptors the native library emits at load time.
    //
    // Neither one needs special handling for an async-declared native function (see
    // AEROGEL_EXPORT_ASYNC in runtime/aerogel_export.h) — the host just defers the reply
    // until the native side is actually done, however long that takes, and delivers it
    // through the exact same status/token path as any other call. The promise these return
    // simply resolves later; there is no separate "started" event or exposed correlation id.
    private const string ShimTemplate = """
      window["🦆"] = {
        _url: "__AEROGEL_BRIDGE_URL__",
        _origin: "__AEROGEL_BRIDGE_ORIGIN__",
        _token: "__AEROGEL_BRIDGE_TOKEN__",
        _ws: null,
        _fns: null,
        _schema: null,
        manifest: null,
        _pending: new Map(),
        _messageHandlers: new Map(), // topic -> Set<callback>
        _tok: 0,
        ready: null,

        _connect() {
          return new Promise((resolve, reject) => {
            let ws;
            try {
              ws = new WebSocket(this._url);
            } catch (e) {
              return reject(new Error("[🦆] could not open the bridge socket: " + e.message));
            }
            ws.binaryType = "arraybuffer";
            let settled = false;
            const fail = (m) => { if (!settled) { settled = true; reject(new Error(m)); } };

            ws.onopen = () => ws.send(this._token);

            ws.onmessage = (ev) => {
              // The one text frame is the post-handshake manifest; everything after is binary.
              if (typeof ev.data === "string") {
                this.manifest = JSON.parse(ev.data);
                this._fns = new Map(this.manifest.functions.map((f) => [f.name, f]));
                this._schema = AEROGEL.compileSchema(this.manifest.messages || [], this._origin);
                this._ws = ws;
                settled = true;
                console.log(
                  `%c🦆 aerogel ready`,
                  "font-weight:bold;color:#FF7F50",
                  `${this.manifest.functions.length} fns, ${(this.manifest.messages || []).length} messages`
                );
                return resolve(this);
              }
              this._onFrame(ev.data);
            };

            ws.onerror = () => fail("[🦆] bridge socket error");
            ws.onclose = () => {
              this._ws = null;
              for (const p of this._pending.values()) p.reject(new Error("[🦆] bridge closed"));
              this._pending.clear();
              fail("[🦆] bridge rejected the connection (bad token or origin)");
            };
          });
        },

        // response frame: u32 token | u16 status | u16 flags | payload
        // flags bit 0 (FlagCompressed): payload is gzip — see runtime/aerogel.js's gunzip and
        // Bridge.cs's TryGzip, which only sets it when compression actually paid for itself.
        async _onFrame(frame) {
          const v0 = new DataView(frame, 0, 8);
          const status = v0.getUint16(4, true);
          const flags = v0.getUint16(6, true);

          if (flags & 0x1) {
            const inflated = await AEROGEL.gunzip(new Uint8Array(frame, 8));
            const rebuilt = new Uint8Array(8 + inflated.length);
            rebuilt.set(new Uint8Array(frame, 0, 8), 0);
            rebuilt.set(inflated, 8);
            frame = rebuilt.buffer;
          }

          const v = new DataView(frame, 0, 8);
          const token = v.getUint32(0, true);

          if (status === 5) { // StatusMessage: always token 0, unsolicited pub/sub
            const topicLen = v.getUint16(8, true);
            const topic = new TextDecoder().decode(new Uint8Array(frame, 10, topicLen));
            const data = new Uint8Array(frame, 10 + topicLen);
            const handlers = this._messageHandlers.get(topic);
            if (handlers) for (const cb of handlers) cb(data);
            return;
          }

          const p = this._pending.get(token);
          if (!p) return;
          this._pending.delete(token);
          if (status === 1) {
            p.reject(new Error(new TextDecoder().decode(new Uint8Array(frame, 8))));
          } else {
            p.resolve(frame);
          }
        },

        _nextToken() {
          // Token 0 is reserved for unsolicited pushes from the host.
          this._tok = (this._tok + 1) >>> 0 || 1;
          return this._tok;
        },

        _await(token, ws, payload) {
          return new Promise((resolve, reject) => {
            this._pending.set(token, { resolve, reject });
            ws.send(payload);
          });
        },

        // --- raw byte layer -------------------------------------------------
        // request frame: u32 token | u16 fnId | u16 flags | payload
        async callFn(name, params) {
          await this.ready;
          const fn = this._fns.get(name);
          if (!fn) throw new Error(`[🦆] unknown native function '${name}'`);
          const body = params
            ? (params instanceof Uint8Array ? params : new Uint8Array(params))
            : new Uint8Array(0);
          const frame = new Uint8Array(8 + body.length);
          const v = new DataView(frame.buffer);
          const token = this._nextToken();
          v.setUint32(0, token, true);
          v.setUint16(4, fn.id, true);
          v.setUint16(6, 0, true);
          frame.set(body, 8);
          const reply = await this._await(token, this._ws, frame);
          return new Uint8Array(reply, 8);
        },

        // --- arena message layer --------------------------------------------
        // Resolves to a lazy view over the reply. Nothing is decoded until a
        // field is read, so walking 50 000 sizes costs no string allocations.
        async call(name, input) {
          await this.ready;
          const fn = this._fns.get(name);
          if (!fn) throw new Error(`[🦆] unknown native function '${name}'`);
          if (!this._schema) throw new Error(`[🦆] '${name}' needs a message schema; none was published`);

          const arena = fn.inputType === "void"
            ? this._schema.empty()
            : this._schema.write(fn.inputType, input || {});

          const token = this._nextToken();
          const reply = await this._await(token, this._ws, arena.finish(token, fn.id, 0));
          return this._schema.read(fn.outputType, reply);
        },

        // --- basic pub/sub ---------------------------------------------------
        // Independent of call()/callFn(): a named byte-stream in either direction, not
        // paired to any particular call. See ag_send()/aerogel_host_api in runtime/aerogel.h.

        // request frame (FlagMessage=0x1): u32 token | u16 (unused) | u16 flags | u16 topicLen | topic | data
        async send(topic, data) {
          await this.ready;
          const body = data ? (data instanceof Uint8Array ? data : new Uint8Array(data)) : new Uint8Array(0);
          const topicBytes = new TextEncoder().encode(topic);
          const frame = new Uint8Array(8 + 2 + topicBytes.length + body.length);
          const v = new DataView(frame.buffer);
          const token = this._nextToken();
          v.setUint32(0, token, true);
          v.setUint16(4, 0, true);
          v.setUint16(6, 0x1, true); // FlagMessage
          v.setUint16(8, topicBytes.length, true);
          frame.set(topicBytes, 10);
          frame.set(body, 10 + topicBytes.length);
          await this._await(token, this._ws, frame);
        },

        // cb receives a Uint8Array view over the message payload (valid only for the
        // duration of the callback — copy it if you need to keep it).
        onMessage(topic, cb) {
          let set = this._messageHandlers.get(topic);
          if (!set) this._messageHandlers.set(topic, (set = new Set()));
          set.add(cb);
          return () => set.delete(cb);
        },
      };

      window["🦆"].ready = window["🦆"]._connect();
      window["🦆"].ready.catch((e) => console.error(e.message));
      """;
  }
}
