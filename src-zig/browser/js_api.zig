const std = @import("std");
const runtime_js = @embedFile("aerogel_js");

const ShimTemplate =
    \\{s}
    \\window["🦆"] = {{
    \\  _url: "{s}",
    \\  _origin: "{s}",
    \\  _token: "{s}",
    \\  _ws: null,
    \\  _fns: null,
    \\  _schema: null,
    \\  manifest: null,
    \\  _pending: new Map(),
    \\  _messageHandlers: new Map(),
    \\  _tok: 0,
    \\  ready: null,
    \\
    \\  _connect() {{
    \\    return new Promise((resolve, reject) => {{
    \\      let ws;
    \\      try {{
    \\        ws = new WebSocket(this._url);
    \\      }} catch (e) {{
    \\        return reject(new Error("[🦆] could not open the bridge socket: " + e.message));
    \\      }}
    \\      ws.binaryType = "arraybuffer";
    \\      let settled = false;
    \\      const fail = (m) => {{ if (!settled) {{ settled = true; reject(new Error(m)); }} }};
    \\
    \\      ws.onopen = () => ws.send(this._token);
    \\
    \\      ws.onmessage = (ev) => {{
    \\        if (typeof ev.data === "string") {{
    \\          this.manifest = JSON.parse(ev.data);
    \\          this._fns = new Map(this.manifest.functions.map((f) => [f.name, f]));
    \\          this._schema = AEROGEL.compileSchema(this.manifest.messages || [], this._origin);
    \\          this._ws = ws;
    \\          settled = true;
    \\          console.log(
    \\            `%c🦆 aerogel ready`,
    \\            "font-weight:bold;color:#FF7F50",
    \\            `${{this.manifest.functions.length}} fns, ${{(this.manifest.messages || []).length}} messages`
    \\          );
    \\          return resolve(this);
    \\        }}
    \\        this._onFrame(ev.data);
    \\      }};
    \\
    \\      ws.onerror = () => fail("[🦆] bridge socket error");
    \\      ws.onclose = () => {{
    \\        this._ws = null;
    \\        for (const p of this._pending.values()) p.reject(new Error("[🦆] bridge closed"));
    \\        this._pending.clear();
    \\        fail("[🦆] bridge rejected the connection (bad token or origin)");
    \\      }};
    \\    }});
    \\  }},
    \\
    \\  async _onFrame(frame) {{
    \\    if (frame.byteLength < 8) return;
    \\    const v0 = new DataView(frame);
    \\    const token = v0.getUint32(0, true);
    \\    const status = v0.getUint16(4, true);
    \\    const flags = v0.getUint16(6, true);
    \\
    \\    if (flags & 0x1) {{
    \\      try {{
    \\        const inflated = await AEROGEL.gunzip(new Uint8Array(frame, 8));
    \\        const rebuilt = new Uint8Array(8 + inflated.length);
    \\        rebuilt.set(new Uint8Array(frame, 0, 8), 0);
    \\        rebuilt.set(inflated, 8);
    \\        frame = rebuilt.buffer;
    \\      }} catch (e) {{
    \\        // Never leave a call's promise pending forever on a bad decode —
    \\        // reject it so the failure is visible instead of hanging the UI.
    \\        const p = this._pending.get(token);
    \\        if (p) {{
    \\          this._pending.delete(token);
    \\          p.reject(new Error("[🦆] failed to decompress response: " + e.message));
    \\        }}
    \\        return;
    \\      }}
    \\    }}
    \\
    \\    const v = new DataView(frame);
    \\
    \\    if (status === 5) {{
    \\      if (frame.byteLength < 10) return;
    \\      const topicLen = v.getUint16(8, true);
    \\      if (10 + topicLen > frame.byteLength) return;
    \\      const topic = new TextDecoder().decode(new Uint8Array(frame, 10, topicLen));
    \\      const data = new Uint8Array(frame, 10 + topicLen);
    \\      const txt = new TextDecoder().decode(data);
    \\      console.log("[🦆] pipeline_log", topic, txt.slice(0,300));
    \\      const handlers = this._messageHandlers.get(topic);
    \\      console.log("[🦆] handlers", topic, handlers ? handlers.size : 0);
    \\      if (handlers) for (const cb of handlers) {{ try {{ cb(data); }} catch(e){{ console.error(e); }} }}
    \\      else console.warn("[🦆] no handler for", topic);
    \\      return;
    \\    }}
    \\
    \\    const p = this._pending.get(token);
    \\    if (!p) return;
    \\    this._pending.delete(token);
    \\    if (status === 1) {{
    \\      p.reject(new Error(new TextDecoder().decode(new Uint8Array(frame, 8))));
    \\    }} else {{
    \\      p.resolve(frame);
    \\    }}
    \\  }},
    \\
    \\  _nextToken() {{
    \\    this._tok = (this._tok + 1) >>> 0 || 1;
    \\    return this._tok;
    \\  }},
    \\
    \\  _await(token, ws, payload) {{
    \\    return new Promise((resolve, reject) => {{
    \\      this._pending.set(token, {{ resolve, reject }});
    \\      ws.send(payload);
    \\    }});
    \\  }},
    \\
    \\  async callFn(name, params) {{
    \\    await this.ready;
    \\    const fn = this._fns.get(name);
    \\    if (!fn) throw new Error(`[🦆] unknown native function '${{name}}'`);
    \\    const body = params
    \\      ? (params instanceof Uint8Array ? params : new Uint8Array(params))
    \\      : new Uint8Array(0);
    \\    const frame = new Uint8Array(8 + body.length);
    \\    const v = new DataView(frame.buffer);
    \\    const token = this._nextToken();
    \\    v.setUint32(0, token, true);
    \\    v.setUint16(4, fn.id, true);
    \\    v.setUint16(6, 0, true);
    \\    frame.set(body, 8);
    \\    const reply = await this._await(token, this._ws, frame);
    \\    return new Uint8Array(reply, 8);
    \\  }},
    \\
    \\  async call(name, input) {{
    \\    await this.ready;
    \\    const fn = this._fns.get(name);
    \\    if (!fn) throw new Error(`[🦆] unknown native function '${{name}}'`);
    \\    if (!this._schema) throw new Error(`[🦆] '${{name}}' needs a message schema; none was published`);
    \\
    \\    const arena = fn.inputType === "void"
    \\      ? this._schema.empty()
    \\      : this._schema.write(fn.inputType, input || {{}});
    \\
    \\    const token = this._nextToken();
    \\    const reply = await this._await(token, this._ws, arena.finish(token, fn.id, 0));
    \\    return this._schema.read(fn.outputType, reply);
    \\  }},
    \\
    \\  async send(topic, data) {{
    \\    await this.ready;
    \\    const body = data ? (data instanceof Uint8Array ? data : new Uint8Array(data)) : new Uint8Array(0);
    \\    const topicBytes = new TextEncoder().encode(topic);
    \\    const frame = new Uint8Array(8 + 2 + topicBytes.length + body.length);
    \\    const v = new DataView(frame.buffer);
    \\    const token = this._nextToken();
    \\    v.setUint32(0, token, true);
    \\    v.setUint16(4, 0, true);
    \\    v.setUint16(6, 0x1, true);
    \\    v.setUint16(8, topicBytes.length, true);
    \\    frame.set(topicBytes, 10);
    \\    frame.set(body, 10 + topicBytes.length);
    \\    await this._await(token, this._ws, frame);
    \\  }},
    \\
    \\  onMessage(topic, cb) {{
    \\    let set = this._messageHandlers.get(topic);
    \\    if (!set) this._messageHandlers.set(topic, (set = new Set()));
    \\    set.add(cb);
    \\    return () => set.delete(cb);
    \\  }},
    \\
    \\  installer: {{
    \\    async install() {{
    \\      await window["🦆"].send("_aerogel/installer/install", new Uint8Array(0));
    \\      return {{ success: true }};
    \\    }},
    \\    async uninstall() {{
    \\      await window["🦆"].send("_aerogel/installer/uninstall", new Uint8Array(0));
    \\      return {{ success: true }};
    \\    }}
    \\  }},
    \\  pwa: {{
    \\    async install() {{
    \\      await window["🦆"].send("_aerogel/installer/install", new Uint8Array(0));
    \\      return {{ success: true }};
    \\    }},
    \\    async uninstall() {{
    \\      await window["🦆"].send("_aerogel/installer/uninstall", new Uint8Array(0));
    \\      return {{ success: true }};
    \\    }}
    \\  }}
    \\}};
    \\
    \\window["🦆"].ready = window["🦆"]._connect();
    \\window["🦆"].ready.catch((e) => console.error(e.message));
;

pub fn buildJSApiSource(
    allocator: std.mem.Allocator,
    bridge_url: []const u8,
    bridge_origin: []const u8,
    bridge_token: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, ShimTemplate, .{
        runtime_js,
        bridge_url,
        bridge_origin,
        bridge_token,
    });
}
