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
  let _tok = 0;

  // Libraries written in C name a missing type "void"; Zig ones leave it empty.
  const isVoid = (type) => !type || type === "void";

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

  async function _onFrame(frame) {
    if (frame.byteLength < 8) return;
    const v0 = new DataView(frame);
    const token = v0.getUint32(0, true);
    const status = v0.getUint16(4, true);
    const flags = v0.getUint16(6, true);

    if (flags & 0x1) {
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

    if (status === 5) {
      if (frame.byteLength < 10) return;
      const topicLen = v.getUint16(8, true);
      if (10 + topicLen > frame.byteLength) return;
      const topic = new TextDecoder().decode(new Uint8Array(frame, 10, topicLen));
      const data = new Uint8Array(frame, 10 + topicLen);
      if (topic === "launch") {
        try {
          const parsed = JSON.parse(new TextDecoder().decode(data));
          _launchArgs = parsed;
          for (const cb of _launchHandlers) { try { cb(parsed); } catch(e){ console.error(e); } }
        } catch (e) { console.error("[🦆] invalid launch payload", e); }
      }
      const handlers = _messageHandlers.get(topic);
      if (handlers) for (const cb of handlers) { try { cb(data); } catch(e){ console.error(e); } }
      return;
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

      ws.onopen = () => ws.send(_token);

      ws.onmessage = (ev) => {
        if (typeof ev.data === "string") {
          try {
            _manifest = JSON.parse(ev.data);
            _fns = new Map(_manifest.functions.map((f) => [f.name, f]));
            _schema = AEROGEL.compileSchema(_manifest.messages || [], _origin);
            _ws = ws;
            settled = true;
            console.log(
              `%c🦆 aerogel ready`,
              "font-weight:bold;color:#FF7F50",
              `${_manifest.functions.length} fns, ${(_manifest.messages || []).length} messages`
            );
            return resolve(bridgeApi);
          } catch(err) {
            return fail("[🦆] failed to parse bridge manifest: " + err.message);
          }
        }
        _onFrame(ev.data);
      };

      ws.onerror = () => fail("[🦆] bridge socket error");
      ws.onclose = () => {
        _ws = null;
        for (const p of _pending.values()) p.reject(new Error("[🦆] bridge closed"));
        _pending.clear();
        fail("[🦆] bridge rejected the connection (bad token or origin)");
      };
    });
  }

  const readyPromise = _connect();
  readyPromise.catch((e) => console.error(e.message));

  const bridgeApi = {
    ready: readyPromise,
    get launchArgs() { return _launchArgs; },
    onLaunch(cb) {
      _launchHandlers.add(cb);
      return () => _launchHandlers.delete(cb);
    },
    async callFn(name, params) {
      await readyPromise;
      const fn = _fns ? _fns.get(name) : null;
      if (!fn) throw new Error(`[🦆] unknown or unauthorized native function '${name}'`);
      const body = params
        ? (params instanceof Uint8Array ? params : new Uint8Array(params))
        : new Uint8Array(0);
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
      // Nothing is sent unless the host said something receives it.
      const listens = _manifest.listens;
      if (!listens.native && !(listens.installer && topic.startsWith("_aerogel/installer/"))) return;
      const body = data ? (data instanceof Uint8Array ? data : new Uint8Array(data)) : new Uint8Array(0);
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
    fileUrl(token) {
      return AEROGEL.fileUrl(_origin, token);
    },
    installer: Object.freeze({
      async install() {
        await bridgeApi.send("_aerogel/installer/install", new Uint8Array(0));
        return { success: true };
      },
      async uninstall() {
        await bridgeApi.send("_aerogel/installer/uninstall", new Uint8Array(0));
        return { success: true };
      }
    }),
    pwa: Object.freeze({
      async install() {
        await bridgeApi.send("_aerogel/installer/install", new Uint8Array(0));
        return { success: true };
      },
      async uninstall() {
        await bridgeApi.send("_aerogel/installer/uninstall", new Uint8Array(0));
        return { success: true };
      }
    })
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
