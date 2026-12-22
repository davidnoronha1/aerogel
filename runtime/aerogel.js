// Aerogel browser runtime: flat-arena reader/writer, compiled at handshake from
// descriptors the native library emits. Replaces protobufjs entirely — there is
// no generated code and no build step.
//
// Reads are in place. The ArrayBuffer the WebSocket hands us IS the arena, and
// every accessor is a getter over it, so nothing is decoded until it is touched.
// That is the property protobuf could not give you: `.decode()` materialises the
// whole message up front, whereas a treemap can walk 50 000 nodes' sizes here
// without allocating 50 000 strings for names it never renders.
//
// Injected as a classic script alongside the shim; see src/JSApi.cs.

const AEROGEL = (function () {
  "use strict";

  const T = {
    BOOL: 1, I32: 2, U32: 3, I64: 4, U64: 5, F32: 6, F64: 7,
    STR: 8, BYTES: 9, BLOB: 10, MSG: 11, ARRAY: 12,
  };

  // Offsets inside a message are message-relative; the 8-byte bridge frame
  // header is handled by giving every view that byteOffset, so no accessor ever
  // does base arithmetic and the root simply sits at 0.
  const FRAME_HEADER = 8;
  const DEC = new TextDecoder();
  const ENC = new TextEncoder();

  const camel = (s) => s.replace(/_([a-z0-9])/g, (_, c) => c.toUpperCase());

  const SCALAR_SIZE = { 1: 1, 2: 4, 3: 4, 4: 8, 5: 8, 6: 4, 7: 8, 8: 8, 9: 8, 10: 8, 12: 8 };
  const SCALAR_ARRAY = { 1: Uint8Array, 2: Int32Array, 3: Uint32Array, 6: Float32Array, 7: Float64Array };

  // --- reading -------------------------------------------------------------

  // Lazy view over an array of nested messages. Elements are materialised only
  // when indexed, so `children.length` costs nothing.
  class MsgArray {
    constructor(u8, view, off, count, size, Ctor) {
      this._u = u8; this._v = view; this._o = off;
      this.length = count; this._sz = size; this._C = Ctor;
    }
    at(i) {
      if (i < 0) i += this.length;
      if (i < 0 || i >= this.length) return undefined;
      return new this._C(this._u, this._v, this._o + i * this._sz);
    }
    *[Symbol.iterator]() { for (let i = 0; i < this.length; i++) yield this.at(i); }
    map(fn) { const out = new Array(this.length); for (let i = 0; i < this.length; i++) out[i] = fn(this.at(i), i); return out; }
    toArray() { return this.map((x) => x); }
  }

  // Builds a class whose getters read straight out of the buffer. Uses one
  // Object.defineProperty pass rather than new Function: the shapes are stable,
  // so V8 gets a monomorphic map either way, and this keeps the runtime
  // readable and CSP-safe (no eval / Function constructor).
  function buildViewClass(desc, registry, blobBase) {
    class View {
      // `u8` and `view` are both positioned at the message start (i.e. past the
      // bridge frame header), so `base` and every field offset are message-relative.
      constructor(u8, view, base) { this._u = u8; this._v = view; this._base = base; }
      toJSON() {
        const o = {};
        for (const f of desc.fields) {
          const v = this[camel(f.name)];
          o[camel(f.name)] = v instanceof MsgArray ? v.map((x) => x.toJSON()) : v;
        }
        return o;
      }
    }
    Object.defineProperty(View, "name", { value: desc.name });

    for (const f of desc.fields) {
      const fo = f.offset;
      let get;

      switch (f.type) {
        case T.BOOL: get = function () { return this._v.getUint8(this._base + fo) !== 0; }; break;
        case T.I32:  get = function () { return this._v.getInt32(this._base + fo, true); }; break;
        case T.U32:  get = function () { return this._v.getUint32(this._base + fo, true); }; break;
        case T.F32:  get = function () { return this._v.getFloat32(this._base + fo, true); }; break;
        case T.F64:  get = function () { return this._v.getFloat64(this._base + fo, true); }; break;

        // Returned as Number, exact to 2^53 — well past any real file size, and
        // far friendlier than BigInt for arithmetic in app code.
        case T.U64: get = function () {
          const p = this._base + fo;
          return this._v.getUint32(p, true) + this._v.getUint32(p + 4, true) * 4294967296;
        }; break;
        case T.I64: get = function () {
          const p = this._base + fo;
          return this._v.getUint32(p, true) + this._v.getInt32(p + 4, true) * 4294967296;
        }; break;

        case T.STR: get = function () {
          const p = this._base + fo;
          const o = this._v.getUint32(p, true), n = this._v.getUint32(p + 4, true);
          return n ? DEC.decode(this._u.subarray(o, o + n)) : "";
        }; break;

        // A view, not a copy — hand it straight to a WASM decoder if you like.
        case T.BYTES: get = function () {
          const p = this._base + fo;
          const o = this._v.getUint32(p, true), n = this._v.getUint32(p + 4, true);
          return n ? this._u.subarray(o, o + n) : new Uint8Array(0);
        }; break;

        // The bulk path: a u64 handle becomes a URL. The bytes never entered
        // this message and never enter the JS heap — see ag_blob() in aerogel.h.
        case T.BLOB: get = function () {
          const p = this._base + fo;
          const lo = this._v.getUint32(p, true), hi = this._v.getUint32(p + 4, true);
          if (!lo && !hi) return null;
          return blobBase + "/_aerogel/blob/" + (BigInt(hi) * 4294967296n + BigInt(lo)).toString();
        }; break;

        case T.MSG: {
          const sub = f.msg;
          get = function () { return new (registry.get(sub).View)(this._u, this._v, this._base + fo); };
          break;
        }

        case T.ARRAY: {
          const TA = SCALAR_ARRAY[f.elem];
          if (TA) {
            // Zero-copy typed-array view. The arena aligns array bodies to the
            // element's alignment, so this is always legal.
            get = function () {
              const p = this._base + fo;
              const o = this._v.getUint32(p, true), n = this._v.getUint32(p + 4, true);
              // Legal because the arena aligns array bodies to the element's
              // alignment and the frame header is itself 8 bytes.
              return n ? new TA(this._u.buffer, this._u.byteOffset + o, n) : new TA(0);
            };
          } else if (f.elem === T.MSG || f.msg) {
            const sub = f.msg;
            get = function () {
              const p = this._base + fo;
              const o = this._v.getUint32(p, true), n = this._v.getUint32(p + 4, true);
              const e = registry.get(sub);
              return new MsgArray(this._u, this._v, o, n, e.size, e.View);
            };
          } else {
            // i64/u64/str/blob arrays: element-wise, no typed-array equivalent.
            const esz = SCALAR_SIZE[f.elem] || 8;
            const elem = f.elem;
            get = function () {
              const p = this._base + fo;
              const o = this._v.getUint32(p, true), n = this._v.getUint32(p + 4, true);
              const out = new Array(n);
              for (let i = 0; i < n; i++) {
                const q = o + i * esz;
                if (elem === T.STR) {
                  const so = this._v.getUint32(q, true), sn = this._v.getUint32(q + 4, true);
                  out[i] = sn ? DEC.decode(this._u.subarray(so, so + sn)) : "";
                } else {
                  out[i] = this._v.getUint32(q, true) + this._v.getUint32(q + 4, true) * 4294967296;
                }
              }
              return out;
            };
          }
          break;
        }

        default: continue;
      }

      Object.defineProperty(View.prototype, camel(f.name), { get, enumerable: true, configurable: true });
    }

    return View;
  }

  // --- writing -------------------------------------------------------------

  class Arena {
    constructor(cap = 512) {
      // Deliberately NOT a resizable ArrayBuffer: WebSocket.send() rejects views
      // over those ("must not be resizable"), which would force a copy at send
      // time on every call. Growing by allocate-and-copy costs the same when it
      // happens and keeps the common case — a request that fits — copy-free.
      this.ab = new ArrayBuffer(cap);
      // Positioned past the frame header, so offsets written here are
      // message-relative while the buffer still carries room for the header —
      // which is what lets finish() send the arena itself with no copy.
      this.v = new DataView(this.ab, FRAME_HEADER);
      this.u8 = new Uint8Array(this.ab, FRAME_HEADER);
      this.len = 0;
    }

    _ensure(need) {
      need += FRAME_HEADER;
      if (need <= this.ab.byteLength) return;
      let cap = this.ab.byteLength;
      while (cap < need) cap *= 2;
      const old = this.u8;
      this.ab = new ArrayBuffer(cap);
      this.v = new DataView(this.ab, FRAME_HEADER);
      this.u8 = new Uint8Array(this.ab, FRAME_HEADER);
      this.u8.set(old.subarray(0, this.len));
    }

    alloc(size, align) {
      const off = (this.len + (align - 1)) & ~(align - 1);
      this._ensure(off + size);
      this.u8.fill(0, this.len, off + size);
      this.len = off + size;
      return off;
    }

    str(s) {
      if (!s) return { off: 0, len: 0 };
      const bytes = ENC.encode(s);
      const off = this.alloc(bytes.length, 1);
      this.u8.set(bytes, off);
      return { off, len: bytes.length };
    }

    bytes(src) {
      if (!src || !src.length) return { off: 0, len: 0 };
      const off = this.alloc(src.length, 1);
      this.u8.set(src, off);
      return { off, len: src.length };
    }

    // Writes the 8-byte bridge header into the space reserved at construction
    // and returns the buffer — no copy, the arena IS the frame.
    finish(token, fnId, flags) {
      const h = new DataView(this.ab, 0, FRAME_HEADER);
      h.setUint32(0, token, true);
      h.setUint16(4, fnId, true);
      h.setUint16(6, flags, true);
      return new Uint8Array(this.ab, 0, FRAME_HEADER + this.len);
    }
  }

  function writeMessage(arena, desc, registry, obj, base) {
    for (const f of desc.fields) {
      const value = obj == null ? undefined : obj[camel(f.name)];
      const p = base + f.offset;

      switch (f.type) {
        case T.BOOL: arena.v.setUint8(p, value ? 1 : 0); break;
        case T.I32:  arena.v.setInt32(p, value | 0, true); break;
        case T.U32:  arena.v.setUint32(p, value >>> 0, true); break;
        case T.F32:  arena.v.setFloat32(p, +value || 0, true); break;
        case T.F64:  arena.v.setFloat64(p, +value || 0, true); break;
        case T.I64:
        case T.U64: {
          const n = Number(value) || 0;
          arena.v.setUint32(p, n >>> 0, true);
          arena.v.setUint32(p + 4, Math.floor(n / 4294967296), true);
          break;
        }
        case T.STR: {
          const s = arena.str(value == null ? "" : String(value));
          arena.v.setUint32(p, s.off, true);
          arena.v.setUint32(p + 4, s.len, true);
          break;
        }
        case T.BYTES: {
          const s = arena.bytes(value);
          arena.v.setUint32(p, s.off, true);
          arena.v.setUint32(p + 4, s.len, true);
          break;
        }
        case T.BLOB: {
          arena.v.setUint32(p, 0, true);
          arena.v.setUint32(p + 4, 0, true);
          break;   // blobs are host-issued; a client cannot mint one
        }
        case T.MSG:
          writeMessage(arena, registry.get(f.msg).desc, registry, value, p);
          break;
        case T.ARRAY: {
          const items = value || [];
          if (!items.length) { arena.v.setUint32(p, 0, true); arena.v.setUint32(p + 4, 0, true); break; }
          const e = f.msg ? registry.get(f.msg) : null;
          const esz = e ? e.size : (SCALAR_SIZE[f.elem] || 8);
          const eal = e ? e.align : Math.min(esz, 8);
          const off = arena.alloc(esz * items.length, eal);
          arena.v.setUint32(p, off, true);
          arena.v.setUint32(p + 4, items.length, true);
          if (e) {
            for (let i = 0; i < items.length; i++) writeMessage(arena, e.desc, registry, items[i], off + i * esz);
          } else if (f.elem === T.STR) {
            for (let i = 0; i < items.length; i++) {
              const s = arena.str(String(items[i]));
              arena.v.setUint32(off + i * esz, s.off, true);
              arena.v.setUint32(off + i * esz + 4, s.len, true);
            }
          } else {
            for (let i = 0; i < items.length; i++) {
              const n = Number(items[i]) || 0;
              arena.v.setUint32(off + i * esz, n >>> 0, true);
              if (esz === 8) arena.v.setUint32(off + i * esz + 4, Math.floor(n / 4294967296), true);
            }
          }
          break;
        }
      }
    }
  }

  // --- schema ---------------------------------------------------------------

  function compileSchema(messages, blobBase) {
    const registry = new Map();
    for (const m of messages) registry.set(m.name, { desc: m, size: m.size, align: m.align, View: null });
    for (const m of messages) registry.get(m.name).View = buildViewClass(m, registry, blobBase);
    return {
      registry,
      // Wraps a received frame. `buf` is the whole ArrayBuffer; offsets inside
      // it are absolute, so no base juggling and no copy.
      read(typeName, frame) {
        const e = registry.get(typeName);
        if (!e) throw new Error(`[aerogel] unknown message '${typeName}'`);
        return new e.View(new Uint8Array(frame, FRAME_HEADER),
                          new DataView(frame, FRAME_HEADER), 0);
      },
      write(typeName, obj) {
        const e = registry.get(typeName);
        if (!e) throw new Error(`[aerogel] unknown message '${typeName}'`);
        const arena = new Arena(Math.max(512, e.size + 64));
        const base = arena.alloc(e.size, e.align);   // lands at 0
        writeMessage(arena, e.desc, registry, obj, base);
        return arena;
      },
      empty() { return new Arena(64); },
    };
  }

  // --- compression -----------------------------------------------------------
  //
  // The bridge compresses a response when it's above its size threshold and
  // compression actually shrank it. gzip only: this WS frame carries no
  // Accept-Encoding-style negotiation (unlike the blob GET path), so the
  // server can't know in advance whether the browser's DecompressionStream
  // supports a given codec — gzip is the one universally available choice.
  async function gunzip(bytes) {
    if (typeof DecompressionStream !== "undefined") {
      const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
      return new Uint8Array(await new Response(stream).arrayBuffer());
    }
    return bytes;
  }

  function fileUrl(base, token) {
    if (!token) return null;
    const prefix = base ? base.replace(/\/$/, "") : "";
    return prefix + "/_aerogel/file/" + encodeURIComponent(String(token));
  }

  return { T, Arena, compileSchema, camel, FRAME_HEADER, gunzip, fileUrl };
})();
