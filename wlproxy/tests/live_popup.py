#!/usr/bin/env python3
"""Live test: inspect <select> dropdown lifetime using
both real pointer input (zwlr_virtual_pointer_v1) and CDP click, logging
timestamped xdg_popup events and saving screenshots over time.
"""

import os
import sys
import time

from _harness import DEFAULT_PROXY, MARGIN, Checks, Session, parse_size, widget_config
import vpointer

HTML = b"""<!doctype html><meta charset=utf-8><title>PopupTest</title><link rel=manifest href=/m.manifest>
<style>html,body{margin:0;height:100%;background:#1e293b;color:#fff;font:16px sans-serif}
body{box-sizing:border-box;border:4px solid #ff0}
select{position:absolute;left:20px;top:60px;width:200px;height:30px}</style>
<b>POPUP TEST</b>
<select id="s"><option>one<option>two<option>three</select>"""

SHOT_OFFSETS = (0.2, 0.8, 1.5, 3.0)


def run_case(proxy, mode, size):
    tag = f"popup-{mode}"
    want_w, want_h = parse_size(size)
    # Let the window settle before clicking (seconds).
    wait_s = float(os.environ.get("W", "4.5"))

    conf = widget_config(want_w, want_h)
    sess = Session(proxy, tag, conf, HTML)
    check = Checks(tag)

    try:
        sess.start(launch_wait=3.0)
        sid = sess.attach_widget()

        dims = sess.eval_js(sid, "[innerWidth,innerHeight]")
        check("exact size", dims == [want_w, want_h], str(dims))

        has_vp, out_size = vpointer.probe(sess.rt, sess.wl)
        print(f"[{tag}] INFO: virtual_pointer={has_vp} output_size={out_size}")

        # Let the window settle.
        if wait_s > 0:
            time.sleep(wait_s)

        sess.screenshot(f"shot-{tag}-before.png")
        before_idx = len(sess.proxy_log_lines())

        if mode == "real":
            if not has_vp or not out_size:
                print(f"[{tag}] SKIP: zwlr_virtual_pointer_manager_v1 unavailable")
                return 0
            ow, _oh = out_size
            # Widget is anchored top,right with margin=(20,20); select center is (100, 75) inside widget.
            sx = ow - MARGIN - want_w + 100
            sy = MARGIN + 75
            info = vpointer.click(sess.rt, sess.wl, sx, sy)
            print(f"[{tag}] INFO: real click at {info} at {time.strftime('%H:%M:%S')}")
        else:
            print(f"[{tag}] INFO: CDP click at (100, 75) at {time.strftime('%H:%M:%S')}")
            sess.cdp_click(sid, 100, 75)

        prev = 0.0
        for off in SHOT_OFFSETS:
            time.sleep(off - prev)
            prev = off
            sess.screenshot(f"shot-{tag}-t{int(off * 1000)}ms.png")

        active = sess.eval_js(sid, "document.activeElement.tagName")
        check("<select> active after click", active == "SELECT", f"active={active}")

        after_lines = sess.proxy_log_lines()[before_idx:]
        popup_events = [l for l in after_lines if any(k in l for k in ("popup", "wl_pointer", "wl_keyboard"))]
        print(f"[{tag}] INFO: events after click ({len(popup_events)}):")
        for l in popup_events:
            print(f"[{tag}]   {l}")

        saw_get_popup = any("get_popup(" in l for l in popup_events)
        saw_configure = any("xdg_popup#" in l and ".configure(" in l for l in popup_events)
        saw_done = any("popup_done" in l for l in popup_events)
        saw_destroy = any("xdg_popup#" in l and ".destroy(" in l for l in popup_events)
        check("popup created and configured", saw_get_popup and saw_configure, f"get={saw_get_popup} cfg={saw_configure}")
        check("popup stayed open for 3.0s (no popup_done/destroy)", not saw_done and not saw_destroy, f"done={saw_done} destroy={saw_destroy}")

        rc, sock_gone = sess.close_browser()
        check("browser exited cleanly", rc == 0, f"rc={rc}")
        check("proxy socket removed", sock_gone)
    finally:
        sess.cleanup()

    return check.finish()


def main():
    proxy = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_PROXY
    size = sys.argv[3] if len(sys.argv) > 3 else "360x260"
    modes = (sys.argv[4],) if len(sys.argv) > 4 else ("real", "cdp")
    rc = 0
    for mode in modes:
        if run_case(proxy, mode, size) != 0:
            rc = 1
    sys.exit(rc)


if __name__ == "__main__":
    main()
