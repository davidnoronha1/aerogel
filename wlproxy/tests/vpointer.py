#!/usr/bin/env python3
"""Minimal pure-Python Wayland client for zwlr_virtual_pointer_v1.

Protocol references (not vendored):
  - wayland.xml (wayland 1.26.0)
  - xdg-output-unstable-v1.xml (wayland-protocols 1.49, v3)
  - wlr-virtual-pointer-unstable-v1.xml (swaywm/wlr-protocols, v2)
"""

import os
import socket
import struct
import sys
import time

BTN_LEFT = 0x110


def _pack_str(s):
    b = s.encode("utf-8") + b"\x00"
    pad = (4 - (len(b) % 4)) % 4
    return struct.pack("<I", len(b)) + b + (b"\x00" * pad)


def _msg(obj, op, payload=b""):
    size = 8 + len(payload)
    return struct.pack("<II", obj, (size << 16) | op) + payload


class _WlConn:
    def __init__(self, runtime_dir, display):
        path = display if display.startswith("/") else os.path.join(runtime_dir, display)
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5.0)
        self.sock.connect(path)
        self.buf = b""
        self.next_id = 2
        self.globals = {}  # iface -> (name, version)
        self.output_size = None
        self.mode_size = None
        self.xdg_out_id = None
        self.wl_out_id = None
        self.reg_id = self.alloc_id()
        self.sock.sendall(_msg(1, 1, struct.pack("<I", self.reg_id)))  # wl_display.get_registry
        self.roundtrip()

    def alloc_id(self):
        nid = self.next_id
        self.next_id += 1
        return nid

    def bind(self, iface, max_ver=None):
        name, ver = self.globals[iface]
        use_ver = min(ver, max_ver) if max_ver is not None else ver
        nid = self.alloc_id()
        payload = struct.pack("<I", name) + _pack_str(iface) + struct.pack("<II", use_ver, nid)
        self.sock.sendall(_msg(self.reg_id, 0, payload))
        return nid

    def _read_msg(self):
        while len(self.buf) < 8:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("wayland socket closed")
            self.buf += chunk
        obj, word = struct.unpack_from("<II", self.buf, 0)
        size = word >> 16
        op = word & 0xFFFF
        while len(self.buf) < size:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("wayland socket closed")
            self.buf += chunk
        payload = self.buf[8:size]
        self.buf = self.buf[size:]
        return obj, op, payload

    def roundtrip(self):
        cb = self.alloc_id()
        self.sock.sendall(_msg(1, 0, struct.pack("<I", cb)))  # wl_display.sync
        while True:
            obj, op, pay = self._read_msg()
            if obj == 1 and op == 0:  # wl_display.error
                oid, code, slen = struct.unpack_from("<III", pay, 0)
                text = pay[12 : 12 + slen - 1].decode("utf-8", errors="replace") if slen > 0 else ""
                raise RuntimeError(f"wl_display.error obj={oid} code={code}: {text}")
            if obj == self.reg_id and op == 0:  # wl_registry.global
                name, slen = struct.unpack_from("<II", pay, 0)
                iface = pay[8 : 8 + slen - 1].decode("utf-8", errors="replace")
                pad = (slen + 3) & ~3
                ver = struct.unpack_from("<I", pay, 8 + pad)[0]
                if iface not in self.globals:
                    self.globals[iface] = (name, ver)
            elif self.wl_out_id is not None and obj == self.wl_out_id and op == 1:
                flags, w, h, _ = struct.unpack_from("<Iiii", pay, 0)
                if (flags & 1) or self.mode_size is None:
                    self.mode_size = (w, h)
            elif self.xdg_out_id is not None and obj == self.xdg_out_id and op == 1:
                w, h = struct.unpack_from("<ii", pay, 0)
                self.output_size = (w, h)
            elif obj == cb and op == 0:  # wl_callback.done
                return

    def query_output_size(self):
        if "wl_output" in self.globals:
            self.wl_out_id = self.bind("wl_output", 4)
            if "zxdg_output_manager_v1" in self.globals:
                mgr_id = self.bind("zxdg_output_manager_v1", 3)
                self.xdg_out_id = self.alloc_id()
                # zxdg_output_manager_v1.get_xdg_output(id, output) -> opcode 1
                self.sock.sendall(_msg(mgr_id, 1, struct.pack("<II", self.xdg_out_id, self.wl_out_id)))
            self.roundtrip()
        return self.output_size or self.mode_size


def probe(runtime_dir, display):
    """Return (has_virtual_pointer, (output_w, output_h) or None)."""
    c = _WlConn(runtime_dir, display)
    try:
        has_vp = "zwlr_virtual_pointer_manager_v1" in c.globals
        size = c.query_output_size()
        return has_vp, size
    finally:
        c.sock.close()


def click(runtime_dir, display, x, y):
    return move(runtime_dir, display, x, y, click_button=True)


def move(runtime_dir, display, x, y, click_button=False):
    """Move in logical output coordinates and optionally click."""
    c = _WlConn(runtime_dir, display)
    try:
        if "zwlr_virtual_pointer_manager_v1" not in c.globals:
            raise RuntimeError("compositor does not offer zwlr_virtual_pointer_manager_v1")
        size = c.query_output_size()
        if not size or size[0] <= 0 or size[1] <= 0:
            raise RuntimeError(f"could not determine output size (got {size})")
        ow, oh = size
        mgr_id = c.bind("zwlr_virtual_pointer_manager_v1", 2)
        vp_id = c.alloc_id()
        # Not tied to an output: a nested niri's output is flipped (winit backend), and niri
        # applies that transform to output-bound pointers, which mirrors y.
        # create_virtual_pointer(seat=null, id) -> opcode 0
        c.sock.sendall(_msg(mgr_id, 0, struct.pack("<II", 0, vp_id)))

        now_ms = int(time.monotonic() * 1000) & 0xFFFFFFFF
        xi = max(0, min(ow - 1, int(round(x))))
        yi = max(0, min(oh - 1, int(round(y))))
        # motion_absolute(time, x, y, x_extent, y_extent) -> opcode 1
        c.sock.sendall(_msg(vp_id, 1, struct.pack("<IIIII", now_ms, xi, yi, ow, oh)))
        c.sock.sendall(_msg(vp_id, 4))  # frame
        c.roundtrip()
        time.sleep(0.05)

        if click_button:
            t_down = int(time.monotonic() * 1000) & 0xFFFFFFFF
            # button(time, button, state=1 pressed) -> opcode 2
            c.sock.sendall(_msg(vp_id, 2, struct.pack("<III", t_down, BTN_LEFT, 1)))
            c.sock.sendall(_msg(vp_id, 4))  # frame
            c.roundtrip()
            time.sleep(0.05)

            t_up = int(time.monotonic() * 1000) & 0xFFFFFFFF
            # button(time, button, state=0 released) -> opcode 2
            c.sock.sendall(_msg(vp_id, 2, struct.pack("<III", t_up, BTN_LEFT, 0)))
            c.sock.sendall(_msg(vp_id, 4))  # frame
            c.roundtrip()

        c.sock.sendall(_msg(vp_id, 8))  # destroy
        c.sock.sendall(_msg(mgr_id, 1))  # destroy
        c.roundtrip()
        return (ow, oh, xi, yi)
    finally:
        c.sock.close()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} X Y", file=sys.stderr)
        sys.exit(2)
    rt = os.environ["XDG_RUNTIME_DIR"]
    wl = os.environ["WAYLAND_DISPLAY"]
    info = click(rt, wl, int(sys.argv[1]), int(sys.argv[2]))
    print(f"clicked output={info[0]}x{info[1]} at ({info[2]}, {info[3]})")
