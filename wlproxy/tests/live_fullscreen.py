#!/usr/bin/env python3
"""Live test: a page that asks for fullscreen keeps its configured size, and the
proxy and Chromium settle without looping.
"""

import sys
import time

from _harness import DEFAULT_PROXY, Checks, Session, oneline, parse_size, widget_config

HTML = b"""<!doctype html><meta charset=utf-8><title>FullscreenTest</title><link rel=manifest href=/m.manifest>
<style>html,body{margin:0;height:100%;background:#1e293b;color:#fff;font:16px sans-serif}
body{box-sizing:border-box;border:4px solid #0ff}</style>"""


def main():
    proxy = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_PROXY
    tag = sys.argv[2] if len(sys.argv) > 2 else "fs"
    want_w, want_h = parse_size(sys.argv[3] if len(sys.argv) > 3 else "360x260")

    conf = widget_config(want_w, want_h)
    sess = Session(proxy, tag, conf, HTML)
    check = Checks(tag)

    try:
        sess.start(launch_wait=3.0)
        sid = sess.attach_widget()

        dims_before = sess.eval_js(sid, "[innerWidth,innerHeight]")
        check("initial exact size", dims_before == [want_w, want_h], str(dims_before))

        js_res = sess.call("Runtime.evaluate", sid, expression="document.documentElement.requestFullscreen().then(()=>'ok',e=>String(e))", userGesture=True)
        print(f"[{tag}] INFO: requestFullscreen -> {js_res}")
        time.sleep(1.0)
        dims_mid = sess.eval_js(sid, "[innerWidth,innerHeight]")
        check("size unchanged after requestFullscreen", dims_mid == [want_w, want_h], str(dims_mid))
        sess.call("Runtime.evaluate", sid, expression="document.exitFullscreen().catch(()=>0)", userGesture=True)
        time.sleep(1.0)

        # Verify widget settled at exact configured size and still lives on top layer.
        dims_after = sess.eval_js(sid, "[innerWidth,innerHeight]")
        dmode_after = sess.eval_js(sid, "['standalone','fullscreen','browser'].find(m=>matchMedia(`(display-mode:${m})`).matches)")
        check("size unchanged after exitFullscreen", dims_after == [want_w, want_h], f"after={dims_after}")
        check("back in standalone display-mode", dmode_after == "standalone", f"mode={dmode_after}")

        layers = sess.niri_msg("layers")
        wins = sess.niri_msg("windows")
        check("still listed in niri msg layers", "md-widget" in layers, oneline(layers))
        check("still absent from niri msg windows", "FullscreenTest" not in wins, oneline(wins))
        check("proxy still alive", sess.proc.poll() is None)

        rc, sock_gone = sess.close_browser()
        check("browser exited cleanly", rc == 0, f"rc={rc}")
        check("proxy socket removed", sock_gone)

        lines = sess.proxy_log_lines()
        unset_lines = [l for l in lines if "set_fullscreen" in l]
        synth_lines = [l for l in lines if "synth configure" in l]
        swallowed = [l for l in lines if "swallowed synth ack_configure" in l]
        cfg_lines = [l for l in lines if "layer_surface#" in l and " configure " in l]

        print(f"[{tag}] INFO: fullscreen_requests={len(unset_lines)} synth_configure={len(synth_lines)} swallowed_acks={len(swallowed)} real_configures={len(cfg_lines)}")
        for l in unset_lines + synth_lines + swallowed:
            print(f"[{tag}]   {l}")

        check("Chromium really asked for fullscreen", len(unset_lines) >= 1, f"count={len(unset_lines)}")
        check("no synthetic configure loop", len(synth_lines) <= 10, f"count={len(synth_lines)}")
        check("every synthetic configure was acked or bounded", len(swallowed) <= len(synth_lines), f"swallowed={len(swallowed)} synth={len(synth_lines)}")
        check("no real layer_surface reconfigure loop", len(cfg_lines) <= 2, f"count={len(cfg_lines)}")
    finally:
        sess.cleanup()

    sys.exit(check.finish())


if __name__ == "__main__":
    main()
