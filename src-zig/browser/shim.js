// The bridge client injected into every aerogel page, after runtime/aerogel.js.
// js_api.zig embeds this function and calls it with { token, url, origin, launchArgs }.
(function(config) {
  "use strict";
  // Before the document commits (about:blank) or in an opaque-origin document, the
  // origin is "null" and the host would reject the bridge socket: do not open one.
  if (typeof location !== "undefined" && (location.href === "about:blank" || location.origin === "null")) return;
  if (window["🦆"] && window.aerogel) return;
  let _token = config.token;
  try {
    if (typeof document !== "undefined") {
      const meta = document.querySelector('meta[name="aerogel-bridge-token"]');
      if (meta) {
        const content = meta.getAttribute("content");
        if (content) _token = content;
        if (meta.parentNode) meta.parentNode.removeChild(meta);
      }
    }
  } catch (_) {}

  const _url = config.url;
  const _origin = config.origin;
  let _launchArgs = config.launchArgs;
  let _ws = null;
  let _fns = null;
  let _schema = null;
  let _manifest = null;
  const _pending = new Map();
  const _messageHandlers = new Map();
  const _launchHandlers = new Set();
  // The latest value native code published on each channel, and the open `Channel`s by name.
  const _latest = new Map();
  const _channels = new Map();
  let _tok = 0;

  // Libraries written in C name a missing type "void"; Zig ones leave it empty.
  const isVoid = (type) => !type || type === "void";
  const toBytes = (data) =>
    !data ? new Uint8Array(0) : data instanceof Uint8Array ? data : new Uint8Array(data);

  // Like BroadcastChannel, for what native code publishes. A new one first gets the latest value.
  class Channel extends EventTarget {
    #onmessage = null;
    constructor(name) {
      super();
      this.name = String(name);
      if (!_channels.has(this.name)) _channels.set(this.name, new Set());
      _channels.get(this.name).add(this);
      // Once the caller has had the chance to listen.
      if (_latest.has(this.name)) queueMicrotask(() => _deliver(this));
    }
    get onmessage() { return this.#onmessage; }
    set onmessage(cb) {
      this.removeEventListener("message", this.#onmessage);
      this.#onmessage = typeof cb === "function" ? cb : null;
      this.addEventListener("message", this.#onmessage);
    }
    close() { _channels.get(this.name).delete(this); }
  }

  function _deliver(channel) {
    if (!_channels.get(channel.name).has(channel)) return;
    channel.dispatchEvent(new MessageEvent("message", { data: _latest.get(channel.name), origin: _origin }));
  }

  function _publish(changed) {
    for (const [name, value] of Object.entries(changed)) _latest.set(name, value);
    for (const name of Object.keys(changed)) for (const channel of [...(_channels.get(name) ?? [])]) _deliver(channel);
  }

  function _nextToken() {
    _tok = (_tok + 1) >>> 0 || 1;
    return _tok;
  }

  function _await(token, ws, payload) {
    return new Promise((resolve, reject) => {
      _pending.set(token, { resolve, reject });
      ws.send(payload);
    });
  }

  // Text frames are JSON messages (src-zig/protocol/message.zig), binary ones carry bytes (bridge/wire.zig).
  function _request(ws, method, params) {
    const id = _nextToken();
    return _await(id, ws, JSON.stringify({ id, method, params }));
  }

  function _emit(topic, data) {
    for (const cb of _messageHandlers.get(topic) ?? []) { try { cb(data); } catch (e) { console.error(e); } }
  }

  function _onJson({ id, method, params, result, error }) {
    if (method === "aerogel.reload") return location.reload();
    if (method === "aerogel.channels") return _publish(params);
    if (method === "launch") {
      _launchArgs = params;
      for (const cb of _launchHandlers) { try { cb(params); } catch (e) { console.error(e); } }
    }
    if (method) return _emit(method, params);
    const p = _pending.get(id);
    if (!p) return;
    _pending.delete(id);
    if (error) p.reject(new Error(error.message));
    else p.resolve(result ?? undefined);
  }

  async function _onFrame(frame) {
    if (frame.byteLength < 8) return;
    const v0 = new DataView(frame);
    const token = v0.getUint32(0, true);
    const status = v0.getUint16(4, true);
    const flags = v0.getUint16(6, true);

    if (flags & 0x2) {
      try {
        const inflated = await AEROGEL.gunzip(new Uint8Array(frame, 8));
        const rebuilt = new Uint8Array(8 + inflated.length);
        rebuilt.set(new Uint8Array(frame, 0, 8), 0);
        rebuilt.set(inflated, 8);
        frame = rebuilt.buffer;
      } catch (e) {
        const p = _pending.get(token);
        if (p) {
          _pending.delete(token);
          p.reject(new Error("[🦆] failed to decompress response: " + e.message));
        }
        return;
      }
    }

    const v = new DataView(frame);

    if (flags & 0x1) {
      if (frame.byteLength < 10) return;
      const topicLen = v.getUint16(8, true);
      if (10 + topicLen > frame.byteLength) return;
      return _emit(new TextDecoder().decode(new Uint8Array(frame, 10, topicLen)), new Uint8Array(frame, 10 + topicLen));
    }

    const p = _pending.get(token);
    if (!p) return;
    _pending.delete(token);
    if (status === 1) {
      p.reject(new Error(new TextDecoder().decode(new Uint8Array(frame, 8))));
    } else {
      p.resolve(frame);
    }
  }

  function _connect() {
    return new Promise((resolve, reject) => {
      let ws;
      try {
        ws = new WebSocket(_url);
      } catch (e) {
        return reject(new Error("[🦆] could not open the bridge socket: " + e.message));
      }
      ws.binaryType = "arraybuffer";
      let settled = false;
      const fail = (m) => { if (!settled) { settled = true; reject(new Error(m)); } };

      ws.onopen = () => _request(ws, "aerogel.hello", { token: _token }).then((manifest) => {
        _manifest = manifest;
        _fns = new Map(manifest.functions.map((f) => [f.name, f]));
        _schema = AEROGEL.compileSchema(manifest.messages, _origin);
        _ws = ws;
        settled = true;
        _publish(manifest.channels);
        console.log(
          `%c🦆 aerogel ready`,
          "font-weight:bold;color:#FF7F50",
          `${manifest.functions.length} fns, ${manifest.messages.length} messages`
        );
        resolve(bridgeApi);
      }).catch((e) => fail("[🦆] bridge handshake failed: " + e.message));

      ws.onmessage = ({ data }) => typeof data === "string" ? _onJson(JSON.parse(data)) : _onFrame(data);

      ws.onerror = () => fail("[🦆] bridge socket error");
      ws.onclose = () => {
        _ws = null;
        fail("[🦆] bridge rejected the connection (bad token or origin)");
        for (const p of _pending.values()) p.reject(new Error("[🦆] bridge closed"));
        _pending.clear();
      };
    });
  }

  const readyPromise = _connect();
  readyPromise.catch((e) => console.error(e.message));

  const installer = Object.freeze({
    async install() {
      await readyPromise;
      await _request(_ws, "aerogel.install", {});
      return { success: true };
    },
    async uninstall() {
      await readyPromise;
      await _request(_ws, "aerogel.uninstall", {});
      return { success: true };
    }
  });

  const bridgeApi = {
    ready: readyPromise,
    get popoutHeight() { return _manifest?.popoutHeight; },
    async setPopout(surface) {
      await readyPromise;
      if (!_manifest.popoutHeight) throw new Error("Enable popouts on the desktop widget");
      await _request(_ws, "aerogel.popout", surface);
    },
    get launchArgs() { return _launchArgs; },
    onLaunch(cb) {
      _launchHandlers.add(cb);
      return () => _launchHandlers.delete(cb);
    },
    async callRaw(name, params) {
      await readyPromise;
      const fn = _fns ? _fns.get(name) : null;
      if (!fn) throw new Error(`[🦆] unknown or unauthorized native function '${name}'`);
      if (fn.inputType === "json") throw new Error(`[🦆] '${name}' takes JSON: use call()`);
      const body = toBytes(params);
      const frame = new Uint8Array(8 + body.length);
      const v = new DataView(frame.buffer);
      const token = _nextToken();
      v.setUint32(0, token, true);
      v.setUint16(4, fn.id, true);
      v.setUint16(6, 0, true);
      frame.set(body, 8);
      const reply = await _await(token, _ws, frame);
      return new Uint8Array(reply, 8);
    },
    async call(name, input) {
      await readyPromise;
      const fn = _fns ? _fns.get(name) : null;
      if (!fn) throw new Error(`[🦆] unknown or unauthorized native function '${name}'`);
      if (fn.inputType === "json") return _request(_ws, name, input ?? {});
      if (!_schema) throw new Error(`[🦆] '${name}' needs a message schema; none was published`);
      const arena = isVoid(fn.inputType)
        ? _schema.empty()
        : _schema.write(fn.inputType, input || {});
      const token = _nextToken();
      const reply = await _await(token, _ws, arena.finish(token, fn.id, 0));
      return isVoid(fn.outputType) ? undefined : _schema.read(fn.outputType, reply);
    },
    async send(topic, data) {
      await readyPromise;
      // Nothing is sent unless the library receives it.
      if (!_manifest.listens) return;
      const body = toBytes(data);
      const topicBytes = new TextEncoder().encode(topic);
      const frame = new Uint8Array(8 + 2 + topicBytes.length + body.length);
      const v = new DataView(frame.buffer);
      const token = _nextToken();
      v.setUint32(0, token, true);
      v.setUint16(4, 0, true);
      v.setUint16(6, 0x1, true);
      v.setUint16(8, topicBytes.length, true);
      frame.set(topicBytes, 10);
      frame.set(body, 10 + topicBytes.length);
      await _await(token, _ws, frame);
    },
    onMessage(topic, cb) {
      let set = _messageHandlers.get(topic);
      if (!set) _messageHandlers.set(topic, (set = new Set()));
      set.add(cb);
      return () => set.delete(cb);
    },
    Channel,
    fileUrl(token) {
      return AEROGEL.fileUrl(_origin, token);
    },
    installer,
    pwa: installer
  };

  Object.freeze(bridgeApi);

  try {
    Object.defineProperty(window, "aerogel", {
      value: bridgeApi,
      writable: false,
      configurable: false,
      enumerable: true
    });
    Object.defineProperty(window, "🦆", {
      value: bridgeApi,
      writable: false,
      configurable: false,
      enumerable: false
    });
  } catch (_) {
    window.aerogel = bridgeApi;
    window["🦆"] = bridgeApi;
  }
})
