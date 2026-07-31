namespace Aerogel
{
  partial class BrowserConn
  {
    /// <summary>
    /// ws:// URL of the bridge data plane, or null when the file server is disabled — in
    /// which case the shim silently falls back to the legacy CDP path below.
    /// </summary>
    public string? BridgeUrl { get; set; }

    /// <summary>
    /// Per-process bridge secret. Baked into the shim source, which only the attached target
    /// receives via Page.addScriptToEvaluateOnNewDocument, so an unrelated page in the same
    /// browser cannot open the socket. See docs/BRIDGE.md §2.
    /// </summary>
    public string? BridgeToken { get; set; }

    /// <summary>
    /// http:// origin of the bridge listener. Equal to the app's own origin when the file
    /// server hosts the bridge; a separate port when Vite is serving the page. blobUrl()
    /// prefixes handle paths with this so the URL works in both cases.
    /// </summary>
    public string? BridgeOrigin { get; set; }

    private string BuildJSApiSource() =>
        JSApiTemplate
            .Replace("__AEROGEL_BRIDGE_URL__", BridgeUrl ?? "")
            .Replace("__AEROGEL_BRIDGE_ORIGIN__", BridgeOrigin ?? "")
            .Replace("__AEROGEL_BRIDGE_TOKEN__", BridgeToken ?? "");

    // Kept verbatim from the original shim: callFn(name, Uint8Array) -> Promise<Uint8Array>.
    // diskscan.ts and gst.ts are unchanged; they just stop paying for five CDP round-trips
    // and two base64 conversions per call.
    private const string JSApiTemplate = """
      console.log(
       "%c🦆 DUCKTAPE API LOADED",
       "font-size: 32px; font-weight: bold; color: #FF7F50;"
       );
      window["🦆"] = {
        // --- legacy CDP fallback state (used only if the bridge socket is unavailable) ---
        outbox: [],
        callbacks: {},
        blobStore: [],
        nBlobId: 0,
        nId: 0,

        // --- bridge data plane ---
        _url: "__AEROGEL_BRIDGE_URL__",
        _origin: "__AEROGEL_BRIDGE_ORIGIN__",
        _token: "__AEROGEL_BRIDGE_TOKEN__",
        _ws: null,
        _fnIds: null,
        manifest: null,
        _pending: new Map(),
        _tok: 1,
        _ready: null,

        _connect() {
          if (!this._url) return Promise.resolve(false);
          return new Promise((resolve) => {
            let ws;
            try {
              ws = new WebSocket(this._url);
            } catch (e) {
              console.warn("[🦆] bridge unavailable, using CDP fallback", e);
              return resolve(false);
            }
            ws.binaryType = "arraybuffer";
            let settled = false;
            const done = (v) => { if (!settled) { settled = true; resolve(v); } };

            ws.onopen = () => ws.send(this._token);

            ws.onmessage = (ev) => {
              // The one text frame is the post-handshake manifest; everything after is binary.
              if (typeof ev.data === "string") {
                this.manifest = JSON.parse(ev.data);
                this._fnIds = new Map(this.manifest.functions.map((f) => [f.name, f.id]));
                this._ws = ws;
                console.log(`[🦆] bridge ready, ${this.manifest.functions.length} native fns`);
                return done(true);
              }
              this._onFrame(ev.data);
            };

            ws.onerror = () => {
              if (!settled) console.warn("[🦆] bridge socket failed; falling back to the CDP path");
              done(false);
            };
            ws.onclose = () => {
              this._ws = null;
              for (const p of this._pending.values()) p.reject(new Error("bridge closed"));
              this._pending.clear();
              if (!settled) console.warn("[🦆] bridge rejected the connection (bad token?); falling back to the CDP path");
              done(false);
            };
          });
        },

        // response frame: u32 token | u16 status | u16 flags | payload
        _onFrame(buf) {
          const view = new DataView(buf);
          const token = view.getUint32(0, true);
          const status = view.getUint16(4, true);
          const flags = view.getUint16(6, true);
          const body = new Uint8Array(buf, 8);
          const p = this._pending.get(token);
          if (!p) return;
          this._pending.delete(token);
          if (status === 1) p.reject(new Error(new TextDecoder().decode(body)));
          // Blob handle: absolute so it works when the bridge is on its own port (Vite mode).
          else if (flags & 1) p.resolve(this._origin + new TextDecoder().decode(body));
          else p.resolve(body);
        },

        // request frame: u32 token | u16 fnId | u16 flags | payload
        _send(name, params, flags) {
          const fnId = this._fnIds.get(name);
          if (fnId === undefined) {
            return Promise.reject(new Error(`[🦆] unknown native function '${name}'`));
          }
          const body = params
            ? (params instanceof Uint8Array ? params : new Uint8Array(params))
            : new Uint8Array(0);
          const frame = new Uint8Array(8 + body.length);
          const view = new DataView(frame.buffer);
          const token = this._tok = (this._tok + 1) >>> 0;
          view.setUint32(0, token, true);
          view.setUint16(4, fnId, true);
          view.setUint16(6, flags, true);
          frame.set(body, 8);
          return new Promise((resolve, reject) => {
            this._pending.set(token, { resolve, reject });
            this._ws.send(frame);
          });
        },

        async callFn(name, params) {
          const ok = await this._ready;
          if (!ok || !this._ws) return this._legacyCallFn(name, params);
          return this._send(name, params, 0);
        },

        // Bulk native -> browser. Resolves to a URL instead of bytes: hand it to <img>,
        // createImageBitmap, or fetch(...).arrayBuffer(). The payload streams through the
        // browser's network stack straight off the native pointer and never enters the JS
        // heap unless you ask for it. One-shot — the handle is freed after the first read.
        async blobUrl(name, params) {
          const ok = await this._ready;
          if (!ok || !this._ws) throw new Error("[🦆] blobUrl requires the bridge socket");
          return this._send(name, params, 1);
        },

        // --- legacy CDP path -------------------------------------------------------------
        // Five round-trips, base64 both ways, truncates at 1 MB. Retained only so configs
        // with fileServer: false keep working.
        _legacyCallFn(name, params) {
          const tkn = this.nId++;
          const blobTkn = this.nBlobId++;
          this.blobStore.push(new Blob([params]));
          this.outbox.push({ tkn: tkn, fn: name, msg: blobTkn, kind: 2 });
          window["🦆💬"]("recv");
          return new Promise((res) => {
            window["🦆"].callbacks[tkn.toString()] = res;
          });
        },
        recv(data) {
          const tkn = data.tkn;
          const resp = data.msg;
          const buffer = Uint8Array.from(atob(resp), (c) => c.charCodeAt(0));
          window["🦆"].callbacks[tkn.toString()](buffer);
          delete window["🦆"].callbacks[tkn.toString()];
        },
      };

      window["🦆"]._ready = window["🦆"]._connect();
      window["🦆💬"]('ready');
      setTimeout(() => {
        document.dispatchEvent(new CustomEvent("DUCKApiLoaded"));
        document.addEventListener("DOMContentLoaded", () => {
          if (Object.hasOwn(window, "on-🦆")) {
              window["on-🦆"]()
          }
        });
      }, 1000);
      """;

    void RegisterBinding()
    {
      _pageClient.On("Runtime.bindingCalled", async ret =>
      {
        _logger.LogDebug($"Received binding call: {ret}");
        var payload = ret.GetProperty("payload").GetString() ?? "";

        switch (payload.Trim())
        {
          case "recv":
            await RecieveNewWorkItem();
            break;
          case "ready":
            _logger.LogInformation("DUCK API is ready in the browser.");
            break;
          default:
            _logger.LogWarning("Unknown binding call received: {Payload}", payload);
            break;
        }
      });
    }
  }
}
