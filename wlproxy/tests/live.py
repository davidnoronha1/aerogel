#!/usr/bin/env python3
"""Live test: exact configured size, layer placement, workspace persistence,
ordinary window, no set_size resize loop, and popup click screenshot.

Usage: python3 tests/live.py PROXY TAG WxH   (env W=seconds before click)
"""

import os
import re
import sys
import time

from _harness import Checks, Session, oneline, parse_size, widget_config

HTML = b"""<!doctype html><meta charset=utf-8><title>LayerProbe</title><link rel=manifest href=/m.manifest>
<style>html,body{margin:0;height:100%;background:#1e293b;color:#fff;font:16px sans-serif}
body{box-sizing:border-box;border:4px solid #f0f}
select{position:absolute;left:20px;top:60px;width:200px;height:30px}</style>
<b>TOP-LEFT</b><b style="position:absolute;right:6px;bottom:6px">BOTTOM-RIGHT</b>
<select><option>one<option>two<option>three</select>"""


def main():
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} PROXY TAG WxH", file=sys.stderr)
        sys.exit(2)
    proxy, tag, size = sys.argv[1:4]
    want_w, want_h = parse_size(size)
    wait_before_click = float(os.environ.get("W", "0"))

    conf = widget_config(want_w, want_h)
    sess = Session(proxy, tag, conf, HTML)
    check = Checks(tag)

    try:
        launch_res = sess.start(launch_wait=3.0)
        check("app window launched", launch_res == 0, str(launch_res))
        sid = sess.attach_widget()

        dims = sess.eval_js(sid, "[innerWidth,innerHeight,outerWidth,outerHeight]")
        dmode = sess.eval_js(sid, "['standalone','fullscreen','browser'].find(m=>matchMedia(`(display-mode:${m})`).matches)")
        has_focus = sess.eval_js(sid, "document.hasFocus()")
        check("page fills the window exactly, no frame", dims == [want_w, want_h] * 2, f"got={dims}")
        check("display-mode is standalone", dmode == "standalone", str(dmode))
        print(f"[{tag}] INFO: display-mode={dmode} hasFocus={has_focus}")

        layers1 = sess.niri_msg("layers")
        wins1 = sess.niri_msg("windows")
        check("widget listed in niri msg layers (ws1)", "md-widget" in layers1 and "on-demand" in layers1, oneline(layers1))
        check("widget absent from niri msg windows (ws1)", "LayerProbe" not in wins1, oneline(wins1))

        # Switch to workspace 2 and verify widget stays visible.
        sess.niri_msg("action", "focus-workspace", "2")
        time.sleep(0.5)
        layers2 = sess.niri_msg("layers")
        check("widget survives workspace switch (ws2)", "md-widget" in layers2, oneline(layers2))

        # Ordinary window in the same browser must still work.
        ord_res = sess.call("Target.createTarget", url="about:blank", newWindow=True)
        time.sleep(1.0)
        wins2 = sess.niri_msg("windows")
        check("ordinary window opens in same browser", "about:blank" in wins2, f"cdp={ord_res} wins={wins2.strip()!r}")

        # Switch back to ws1 for clean screenshots.
        sess.niri_msg("action", "focus-workspace", "1")
        time.sleep(0.5)
        sess.screenshot(f"shot-{tag}-a.png")
        time.sleep(wait_before_click)

        print(f"[{tag}] INFO: CDP click <select> at {time.strftime('%H:%M:%S')}")
        sess.cdp_click(sid, 100, 75)
        time.sleep(0.3)
        sess.screenshot(f"shot-{tag}-b.png")
        time.sleep(0.9)
        active = sess.eval_js(sid, "document.activeElement.tagName")
        sess.screenshot(f"shot-{tag}-c.png")
        check("<select> received focus on click", active == "SELECT", f"active={active}")
        check("proxy still alive after popup", sess.proc.poll() is None)

        rc, sock_gone = sess.close_browser()
        check("browser exited cleanly", rc == 0, f"rc={rc}")
        check("proxy socket removed on exit", sock_gone)

        lines = sess.proxy_log_lines()
        cfg_lines = [l for l in lines if "layer_surface#" in l and " configure " in l]
        dropped_geom = [l for l in lines if "dropped set_window_geometry" in l]
        popup_lines = [l for l in lines if "popup" in l]
        check("no layer_surface resize loop", len(cfg_lines) <= 2, f"count={len(cfg_lines)} lines={cfg_lines}")
        check("set_window_geometry was dropped", len(dropped_geom) >= 1, f"count={len(dropped_geom)}")

        # Check all configures reported exact want_w x want_h.
        bad_sizes = [l for l in cfg_lines if not re.search(rf"\b{want_w}x{want_h}\b", l)]
        check("every layer_surface configure matched config size", not bad_sizes, f"bad={bad_sizes}")

        print(f"[{tag}] INFO: popup events ({len(popup_lines)}):")
        for l in popup_lines:
            print(f"[{tag}]   {l}")
        print(f"[{tag}] INFO: dropped geometry events ({len(dropped_geom)}):")
        for l in dropped_geom[:5]:
            print(f"[{tag}]   {l}")
    finally:
        sess.cleanup()

    sys.exit(check.finish())


if __name__ == "__main__":
    main()
