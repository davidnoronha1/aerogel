#!/usr/bin/env python3
"""Live test: keyboard=on-demand focuses and accepts typing on click;
keyboard=none never receives keyboard focus even when clicked.
"""

import sys
import time

from _harness import DEFAULT_PROXY, MARGIN, Checks, Session, oneline, parse_size, widget_config
import vpointer

HTML = b"""<!doctype html><meta charset=utf-8><title>FocusTest</title><link rel=manifest href=/m.manifest>
<style>html,body{margin:0;height:100%;background:#1e293b;color:#fff;font:16px sans-serif}
body{box-sizing:border-box;border:4px solid #0f0}
input{position:absolute;left:20px;top:60px;width:240px;height:32px;font-size:16px}</style>
<b>FOCUS TEST</b>
<input id="t" type="text" value="">"""


def run_mode(proxy, kb_mode, size):
    tag = f"focus-{kb_mode}"
    want_w, want_h = parse_size(size)
    conf = widget_config(want_w, want_h, kb_mode.replace("-", "_"))
    sess = Session(proxy, tag, conf, HTML)
    check = Checks(tag)

    try:
        sess.start(launch_wait=3.0)
        sid = sess.attach_widget()

        layers = sess.niri_msg("layers")
        check(f"niri msg layers shows keyboard={kb_mode}", f"Keyboard interactivity: {kb_mode}" in layers, oneline(layers))

        has_vp, out_size = vpointer.probe(sess.rt, sess.wl)
        if not has_vp or not out_size:
            print(f"[{tag}] FAIL: zwlr_virtual_pointer_manager_v1 unavailable (needed for real click)")
            return 1

        ow, _oh = out_size
        # Input field center is (140, 76) inside widget anchored top,right margin=(20,20).
        sx = ow - MARGIN - want_w + 140
        sy = MARGIN + 76
        info = vpointer.click(sess.rt, sess.wl, sx, sy)
        print(f"[{tag}] INFO: real click at {info}")
        time.sleep(0.5)

        lines = sess.proxy_log_lines()
        kb_enters = [l for l in lines if "wl_keyboard.enter" in l]
        has_focus = sess.eval_js(sid, "document.hasFocus()")
        active_id = sess.eval_js(sid, "document.activeElement ? document.activeElement.id : ''")
        print(f"[{tag}] INFO: kb_enters={len(kb_enters)} hasFocus={has_focus} active_id={active_id!r}")
        for l in kb_enters:
            print(f"[{tag}]   {l}")

        if kb_mode == "on-demand":
            check("received wl_keyboard.enter on click", len(kb_enters) >= 1, f"count={len(kb_enters)}")
            check("document.hasFocus() is true", has_focus is True, str(has_focus))
            check("input#t is activeElement", active_id == "t", repr(active_id))
            sess.call("Input.insertText", sid, text="hello layer")
            time.sleep(0.2)
            val = sess.eval_js(sid, "document.getElementById('t').value")
            check("typing into input#t works", val == "hello layer", repr(val))
        else:
            check("never received wl_keyboard.enter", len(kb_enters) == 0, f"lines={kb_enters}")
            # The page may still report focus: Chromium is always told it is activated.
            # What matters is that the compositor never gives the widget the keyboard.
            check("click reached the widget", any("wl_pointer.button" in l for l in lines))

        rc, sock_gone = sess.close_browser()
        check("browser exited cleanly", rc == 0, f"rc={rc}")
        check("proxy socket removed", sock_gone)
    finally:
        sess.cleanup()

    return check.finish()


def main():
    proxy = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_PROXY
    size = sys.argv[3] if len(sys.argv) > 3 else "360x260"
    modes = (sys.argv[4],) if len(sys.argv) > 4 else ("on-demand", "none")
    rc = 0
    for mode in modes:
        if run_mode(proxy, mode, size) != 0:
            rc = 1
    sys.exit(rc)


if __name__ == "__main__":
    main()
