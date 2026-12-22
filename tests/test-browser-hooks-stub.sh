#!/usr/bin/env bash
# Integration checks for aerogel's browser wrapper, window identity hooks, and
# PWA tab->page auto-attach fix using a stub CDP-over-pipe browser and stub
# wrapper scripts.
# Safe to run without a real browser or display server: isolates HOME,
# XDG_DATA_HOME, and XDG_RUNTIME_DIR in a mktemp directory and kills only PIDs
# started by this script.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AEROGEL_BIN="${AEROGEL_BIN:-$REPO_ROOT/zig-out/bin/aerogel}"

if [[ ! -x "$AEROGEL_BIN" ]]; then
    echo "FAIL: aerogel binary not found or not executable: $AEROGEL_BIN (run 'zig build' first)"
    exit 1
fi

TMP="$(mktemp -d -t aerogel-hooks-stub-XXXXXX)"
PIDS=()
PASS=0
FAIL=0

cleanup() {
    local pid
    for pid in "${PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

ok() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

export HOME="$TMP/home"
export XDG_DATA_HOME="$TMP/data"
export XDG_RUNTIME_DIR="$TMP/run"
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_RUNTIME_DIR" "$TMP/app-plain/www" "$TMP/app-pwa/www" "$TMP/logs"

cat >"$TMP/app-plain/www/index.html" <<'EOF'
<!doctype html><html><head><title>Plain Stub</title></head><body>plain</body></html>
EOF
cat >"$TMP/app-plain/aerogel.cfg.json" <<'EOF'
{"appId":"stub-plain","port":0,"fileServer":true,"appDirectory":"./www","pwa":false}
EOF

cat >"$TMP/app-pwa/www/index.html" <<'EOF'
<!doctype html><html><head><title>PWA Stub</title><link rel="manifest" href="/manifest.json"></head><body>pwa</body></html>
EOF
cat >"$TMP/app-pwa/www/manifest.json" <<'EOF'
{"name":"PWA Stub","short_name":"PWA","start_url":"/","scope":"/","display":"standalone","icons":[{"src":"/icon.svg","sizes":"any","type":"image/svg+xml"}]}
EOF
cat >"$TMP/app-pwa/www/icon.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" fill="#0d6efd"/></svg>
EOF
cat >"$TMP/app-pwa/aerogel.cfg.json" <<'EOF'
{"appId":"stub-pwa","port":0,"fileServer":true,"appDirectory":"./www","pwa":true,"singleInstance":true}
EOF

# Stub browser speaking null-delimited CDP over inherited fds 3 (read) and 4 (write).
# Models Chromium 159's PWA tab/page split:
#   - PWA.launch returns a "tab" target (TAB-N) paired with a child "page" target (PAGE-N).
#   - Any Page.* command on a tab session fails with -32601 "'<method>' wasn't found".
#   - Target.setAutoAttach on the tab session emits a non-page child (iframe),
#     an unrelated parent's page child, and the real page child matching parent sessionId.
# Env vars:
#   STUB_MODE=normal | pwa-ok | pwa-fallback | pwa-no-standalone | standalone-exit
#   STUB_AUTO_ATTACH_ORDER=event-first | reply-first
#   CDP_LOG=<path> (optional JSONL log of CDP commands received)
cat >"$TMP/stub-browser.py" <<'PYEOF'
#!/usr/bin/env python3
import hashlib, json, os, sys

mode = os.environ.get("STUB_MODE", "normal")
attach_order = os.environ.get("STUB_AUTO_ATTACH_ORDER", "event-first")
cdp_log = os.environ.get("CDP_LOG")
profile_dir = None
for arg in sys.argv[1:]:
    if arg.startswith("--user-data-dir="):
        profile_dir = arg.split("=", 1)[1]

def app_id_from_manifest(mid):
    mid = mid.split("#", 1)[0]
    inner = hashlib.sha256(mid.encode("utf-8")).digest()
    outer = hashlib.sha256(inner).digest()
    return "".join(chr(ord("a") + (b >> 4)) + chr(ord("a") + (b & 0xf)) for b in outer[:16])

def send(obj):
    data = (json.dumps(obj) + "\x00").encode("utf-8")
    os.write(4, data)

def record(req):
    if not cdp_log:
        return
    with open(cdp_log, "a", encoding="utf-8") as f:
        f.write(json.dumps({
            "id": req.get("id"),
            "method": req.get("method"),
            "sessionId": req.get("sessionId"),
            "hasSource": bool((req.get("params") or {}).get("source")),
            "sourceLen": len((req.get("params") or {}).get("source") or ""),
            "targetId": (req.get("params") or {}).get("targetId"),
        }) + "\n")

installed = set()
tab_to_page = {}      # tab_tid -> page_tid
tab_sid_to_pair = {}  # tab_sid -> (tab_tid, page_tid)
page_to_tab = {}      # page_tid -> (page_sid, tab_tid, tab_sid)
buf = b""
next_target = 1

try:
    while True:
        while b"\x00" not in buf:
            chunk = os.read(3, 65536)
            if not chunk:
                sys.exit(0)
            buf += chunk
        raw, buf = buf.split(b"\x00", 1)
        if not raw:
            continue
        req = json.loads(raw.decode("utf-8"))
        record(req)
        rid = req.get("id")
        sid = req.get("sessionId")
        method = req.get("method", "")
        params = req.get("params") or {}

        # Tab sessions have no Page domain in Chromium 159.
        if sid and sid.startswith("SES-TAB-") and method.startswith("Page."):
            send({"id": rid, "error": {"code": -32601, "message": f"'{method}' wasn't found"}})
            continue

        if method == "Browser.getVersion":
            send({"id": rid, "result": {"product": "StubChrome/159.0"}})
        elif method == "Target.setDiscoverTargets":
            send({"id": rid, "result": {}})
        elif method == "Target.getTargets":
            send({"id": rid, "result": {"targetInfos": [{"targetId": "S1", "type": "page", "url": "about:blank"}]}})
            if mode == "standalone-exit":
                break
        elif method == "Target.createTarget":
            tid = f"T{next_target}"
            next_target += 1
            send({"id": rid, "result": {"targetId": tid}})
        elif method == "Target.attachToTarget":
            tid = params.get("targetId", "T0")
            new_sid = f"SES-{tid}"
            if tid in tab_to_page:
                tab_sid_to_pair[new_sid] = (tid, tab_to_page[tid])
            send({"id": rid, "result": {"sessionId": new_sid}})
        elif method == "Target.setAutoAttach":
            if sid in tab_sid_to_pair:
                tab_tid, page_tid = tab_sid_to_pair[sid]
                page_sid = f"SES-{page_tid}"
                page_to_tab[page_tid] = (page_sid, tab_tid, sid)
                events = [
                    # Non-page child on the right parent (must be ignored)
                    {
                        "method": "Target.attachedToTarget",
                        "sessionId": sid,
                        "params": {
                            "sessionId": f"SES-IFRAME-{page_tid}",
                            "targetInfo": {"targetId": f"IFRAME-{page_tid}", "type": "iframe"},
                            "waitingForDebugger": False,
                        },
                    },
                    # Page child on a DIFFERENT parent session (must be ignored)
                    {
                        "method": "Target.attachedToTarget",
                        "sessionId": "SES-TAB-OTHER",
                        "params": {
                            "sessionId": "SES-PAGE-OTHER",
                            "targetInfo": {"targetId": "PAGE-OTHER", "type": "page"},
                            "waitingForDebugger": False,
                        },
                    },
                    # Real page child on this tab session
                    {
                        "method": "Target.attachedToTarget",
                        "sessionId": sid,
                        "params": {
                            "sessionId": page_sid,
                            "targetInfo": {"targetId": page_tid, "type": "page"},
                            "waitingForDebugger": False,
                        },
                    },
                ]
                if attach_order == "reply-first":
                    send({"id": rid, "result": {}})
                    for ev in events:
                        send(ev)
                else:
                    for ev in events:
                        send(ev)
                    send({"id": rid, "result": {}})
            else:
                send({"id": rid, "result": {}})
        elif method in ("Page.enable", "Runtime.enable", "Page.navigate", "Page.reload", "Target.activateTarget"):
            send({"id": rid, "result": {}})
        elif method == "Page.addScriptToEvaluateOnNewDocument":
            send({"id": rid, "result": {"identifier": "1"}})
            if mode == "standalone-exit":
                break
        elif method == "Target.closeTarget":
            tid = params.get("targetId", "")
            send({"id": rid, "result": {"success": True}})
            if tid in page_to_tab:
                page_sid, tab_tid, tab_sid = page_to_tab.pop(tid)
                # Emit BOTH detachedFromTarget and targetDestroyed for the page, plus tab detach,
                # to verify deduplication counts one close strictly once.
                send({"method": "Target.detachedFromTarget", "params": {"sessionId": page_sid, "targetId": tid}})
                send({"method": "Target.targetDestroyed", "params": {"targetId": tid}})
                send({"method": "Target.detachedFromTarget", "params": {"sessionId": tab_sid, "targetId": tab_tid}})
            else:
                send({"method": "Target.targetDestroyed", "params": {"targetId": tid}})
        elif method == "PWA.launch":
            mid = params.get("manifestId", "")
            if mode == "pwa-fallback":
                send({"id": rid, "error": {"code": -32000, "message": "PWA disabled"}})
            elif mid in installed:
                n = next_target
                next_target += 1
                tab_tid = f"TAB-{n}"
                page_tid = f"PAGE-{n}"
                tab_to_page[tab_tid] = page_tid
                send({"id": rid, "result": {"targetId": tab_tid}})
            else:
                send({"id": rid, "error": {"code": -32000, "message": "Not installed"}})
        elif method == "PWA.install":
            mid = params.get("manifestId", "")
            if mode == "pwa-fallback":
                send({"id": rid, "error": {"code": -32000, "message": "Install failed"}})
            else:
                installed.add(mid)
                if profile_dir:
                    aid = app_id_from_manifest(mid)
                    os.makedirs(os.path.join(profile_dir, "Default", "Web Applications", "Manifest Resources", aid), exist_ok=True)
                send({"id": rid, "result": {}})
        elif method == "PWA.changeAppUserSettings":
            if mode == "pwa-no-standalone":
                send({"id": rid, "error": {"code": -32000, "message": "Settings denied"}})
            else:
                send({"id": rid, "result": {}})
        elif method == "Browser.close":
            send({"id": rid, "result": {}})
            break
        else:
            send({"id": rid, "result": {}})
except OSError:
    pass
PYEOF
chmod +x "$TMP/stub-browser.py"

# Wrapper that records its argv as JSON (one line per invocation), consumes its
# own test flags, then execs the browser (preserving inherited fds 3 and 4).
cat >"$TMP/stub-wrapper.py" <<'PYEOF'
#!/usr/bin/env python3
import json, os, sys
log_path = os.environ["WRAP_LOG"]
args = sys.argv[1:]
with open(log_path, "a", encoding="utf-8") as f:
    f.write(json.dumps(args) + "\n")
i = 0
while i < len(args):
    if args[i] in ("--tag", "--standalone"):
        i += 2
    elif args[i] == "--from-autostart":
        i += 1
    else:
        break
browser_argv = args[i:]
force_browser = os.environ.get("FORCE_BROWSER_EXEC")
if force_browser:
    os.execv(force_browser, [force_browser] + browser_argv[1:])
os.execv(browser_argv[0], browser_argv)
PYEOF
chmod +x "$TMP/stub-wrapper.py"

wait_for_ping() {
    local sock="$1"
    for _ in $(seq 1 100); do
        if "$AEROGEL_BIN" daemon ping --socket "$sock" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

wait_for_windows() {
    local sock="$1" want="$2"
    for _ in $(seq 1 100); do
        local p
        p="$("$AEROGEL_BIN" daemon ping --socket "$sock" 2>/dev/null || echo "{}")"
        if python3 -c 'import json,sys; sys.exit(0 if json.loads(sys.argv[1]).get("windows")==int(sys.argv[2]) else 1)' "$p" "$want"; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

expected_app_id() {
    python3 -c '
import hashlib, sys
mid = sys.argv[1].split("#", 1)[0]
h1 = hashlib.sha256(mid.encode("utf-8")).digest()
h2 = hashlib.sha256(h1).digest()
print("".join(chr(ord("a") + (b >> 4)) + chr(ord("a") + (b & 0xf)) for b in h2[:16]))
' "$1"
}

# 1. Missing wrapper gives a clear error (daemon and standalone)
if out="$("$AEROGEL_BIN" daemon --socket "$TMP/missing.sock" --browser-wrapper "$TMP/does-not-exist" 2>&1)"; then
    fail "daemon accepted missing wrapper"
else
    if echo "$out" | grep -qi "not found"; then
        ok "daemon rejects missing wrapper with clear error"
    else
        fail "daemon missing wrapper error unclear: $out"
    fi
fi

if out="$("$AEROGEL_BIN" --config "$TMP/app-plain/aerogel.cfg.json" --browser-wrapper "$TMP/does-not-exist" 2>&1)"; then
    fail "standalone accepted missing wrapper"
else
    if echo "$out" | grep -qi "not found"; then
        ok "standalone rejects missing wrapper with clear error"
    else
        fail "standalone missing wrapper error unclear: $out"
    fi
fi

# 2. Daemon mode: --browser-wrapper flag wins over AEROGEL_BROWSER_WRAPPER,
#    ping/list expose browserWrapper, fd 3/4 reach browser, argv order is exact,
#    plain launch omits windowIdentity, mismatch is refused without restart,
#    PWA tab->page auto-attach works (event-first), shim injected before reload,
#    close deduplicates events, and relaunch works.
SOCK1="$TMP/d1.sock"
PROF1="$TMP/prof1"
LOG1="$TMP/logs/wrap1.jsonl"
CDP1="$TMP/logs/cdp1.jsonl"
export WRAP_LOG="$LOG1"
export CDP_LOG="$CDP1"
unset FORCE_BROWSER_EXEC || true
export STUB_MODE=pwa-ok
export STUB_AUTO_ATTACH_ORDER=event-first

AEROGEL_BROWSER_WRAPPER="$TMP/nonexistent-env-wrapper" \
    "$AEROGEL_BIN" daemon \
    --socket "$SOCK1" \
    --profile-dir "$PROF1" \
    --browser "$TMP/stub-browser.py" \
    --browser-wrapper "$TMP/stub-wrapper.py --tag 'hello world'" \
    --idle-timeout 60000 \
    >"$TMP/logs/d1.log" 2>&1 &
D1_PID=$!
PIDS+=("$D1_PID")

if ! wait_for_ping "$SOCK1"; then
    fail "daemon d1 failed to start (log: $(cat "$TMP/logs/d1.log"))"
else
    PING1="$("$AEROGEL_BIN" daemon ping --socket "$SOCK1")"
    LIST1="$("$AEROGEL_BIN" daemon list --socket "$SOCK1")"
    if python3 -c '
import json, sys
p = json.loads(sys.argv[1])
l = json.loads(sys.argv[2])
want = [sys.argv[3], "--tag", "hello world"]
assert p.get("browserWrapper") == want, f"ping mismatch: {p}"
assert l.get("browserWrapper") == want, f"list mismatch: {l}"
' "$PING1" "$LIST1" "$TMP/stub-wrapper.py"; then
        ok "daemon flag wins over env and ping/list expose browserWrapper"
    else
        fail "ping/list browserWrapper mismatch: ping=$PING1 list=$LIST1"
    fi

    # Plain launch: wrapper argv precedes stub browser, pipes work, windowIdentity absent
    L_PLAIN="$(AEROGEL_BROWSER_WRAPPER="$TMP/stub-wrapper.py --tag 'hello world'" \
        "$AEROGEL_BIN" launch --socket "$SOCK1" --config "$TMP/app-plain/aerogel.cfg.json")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
assert r.get("mode") == "daemon", r
assert "windowIdentity" not in r, r
with open(sys.argv[2]) as f:
    argv = json.loads(f.readline())
assert argv[0:2] == ["--tag", "hello world"], argv
assert argv[2] == sys.argv[3], argv
assert "--remote-debugging-pipe" in argv[3:], argv
' "$L_PLAIN" "$LOG1" "$TMP/stub-browser.py"; then
        ok "daemon plain launch passes exact argv through wrapper with intact CDP pipes and omits windowIdentity"
    else
        fail "daemon plain launch check failed: reply=$L_PLAIN log=$(cat "$LOG1" 2>/dev/null || true)"
    fi

    # Mismatch refusal without restarting daemon
    BEFORE_PID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pid"])' "$PING1")"
    if err_out="$(AEROGEL_BROWSER_WRAPPER="$TMP/stub-wrapper.py --tag other" \
        "$AEROGEL_BIN" launch --socket "$SOCK1" --config "$TMP/app-plain/aerogel.cfg.json" 2>&1)"; then
        fail "launcher ignored wrapper mismatch"
    else
        AFTER_PING="$("$AEROGEL_BIN" daemon ping --socket "$SOCK1")"
        AFTER_PID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pid"])' "$AFTER_PING")"
        if [[ "$BEFORE_PID" == "$AFTER_PID" ]] && echo "$err_out" | grep -qi "wrapper"; then
            ok "launcher refuses wrapper mismatch without restarting running daemon"
        else
            fail "mismatch behavior wrong: before=$BEFORE_PID after=$AFTER_PID out=$err_out"
        fi
    fi

    # Launcher with no wrapper env/flag still attaches to running daemon
    if "$AEROGEL_BIN" launch --socket "$SOCK1" --config "$TMP/app-plain/aerogel.cfg.json" >/dev/null 2>&1; then
        ok "launcher without wrapper env/flag accepts running wrapped daemon"
    else
        fail "launcher without wrapper env/flag rejected running daemon"
    fi

    # PWA launch (event-first): returns PAGE targetId, verified windowIdentity,
    # preload shim injected on page session BEFORE Page.reload.
    L_PWA="$("$AEROGEL_BIN" launch --socket "$SOCK1" --config "$TMP/app-pwa/aerogel.cfg.json")"
    PWA_ORIGIN="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["origin"])' "$L_PWA")"
    PWA_TID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["targetId"])' "$L_PWA")"
    PWA_ID="$(expected_app_id "${PWA_ORIGIN}/")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
want_wi = f"chrome-{sys.argv[2]}-Default"
tid = r.get("targetId", "")
assert tid.startswith("PAGE-"), f"expected PAGE-* targetId, got {tid!r}"
assert r.get("windowIdentity") == want_wi, f"got {r}, want {want_wi}"
with open(sys.argv[3]) as f:
    cmds = [json.loads(line) for line in f if line.strip()]
page_sid = f"SES-{tid}"
add_idx = next((i for i, c in enumerate(cmds) if c["method"] == "Page.addScriptToEvaluateOnNewDocument" and c["sessionId"] == page_sid and c["hasSource"] and c["sourceLen"] > 50), None)
rel_idx = next((i for i, c in enumerate(cmds) if c["method"] == "Page.reload" and c["sessionId"] == page_sid), None)
assert add_idx is not None, f"missing Page.addScriptToEvaluateOnNewDocument on {page_sid}"
assert rel_idx is not None, f"missing Page.reload on {page_sid}"
assert add_idx < rel_idx, f"reload ({rel_idx}) happened before addScript ({add_idx})"
assert not any(c["method"].startswith("Page.") and (c["sessionId"] or "").startswith("SES-TAB-") for c in cmds), "Page.* sent on tab session"
' "$L_PWA" "$PWA_ID" "$CDP1"; then
        ok "PWA launch (event-first) auto-attaches page target, injects shim before reload, returns PAGE-* and windowIdentity"
    else
        fail "PWA launch (event-first) failed: reply=$L_PWA expected_id=$PWA_ID cdp=$(cat "$CDP1" 2>/dev/null || true)"
    fi

    # Reused single-instance PWA window returns same PAGE targetId and windowIdentity
    L_PWA2="$("$AEROGEL_BIN" launch --socket "$SOCK1" --config "$TMP/app-pwa/aerogel.cfg.json")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
want_wi = f"chrome-{sys.argv[2]}-Default"
assert r.get("reused") is True, r
assert r.get("targetId") == sys.argv[3], r
assert r.get("windowIdentity") == want_wi, r
' "$L_PWA2" "$PWA_ID" "$PWA_TID"; then
        ok "reused single-instance PWA window returns same PAGE targetId and windowIdentity"
    else
        fail "reused PWA windowIdentity failed: reply=$L_PWA2"
    fi

    # Close the PWA window via control socket: both detachedFromTarget and targetDestroyed
    # fire (plus tab detach), and window count must drop by exactly 1 (2 plain + 1 pwa -> 2).
    "$AEROGEL_BIN" daemon close --socket "$SOCK1" --target "$PWA_TID" >/dev/null
    if wait_for_windows "$SOCK1" 2; then
        LIST_AFTER="$("$AEROGEL_BIN" daemon list --socket "$SOCK1")"
        if python3 -c '
import json, sys
l = json.loads(sys.argv[1])
for app in l.get("apps", []):
    assert sys.argv[2] not in app.get("targets", []), app
' "$LIST_AFTER" "$PWA_TID"; then
            ok "daemon close removes PWA page target once and updates daemon list"
        else
            fail "closed PWA target still in list: $LIST_AFTER"
        fi
    else
        fail "window count did not drop to 2 after closing PWA target (list: $("$AEROGEL_BIN" daemon list --socket "$SOCK1"))"
    fi

    # Second PWA launch after close succeeds with a fresh PAGE targetId
    L_PWA3="$("$AEROGEL_BIN" launch --socket "$SOCK1" --config "$TMP/app-pwa/aerogel.cfg.json")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
want_wi = f"chrome-{sys.argv[2]}-Default"
assert r.get("reused") is False, r
assert r.get("targetId", "").startswith("PAGE-"), r
assert r.get("targetId") != sys.argv[3], r
assert r.get("windowIdentity") == want_wi, r
' "$L_PWA3" "$PWA_ID" "$PWA_TID"; then
        ok "second PWA launch after close opens fresh PAGE target with verified windowIdentity"
    else
        fail "second PWA launch failed: reply=$L_PWA3"
    fi

    "$AEROGEL_BIN" daemon shutdown --socket "$SOCK1" >/dev/null 2>&1 || true
    wait "$D1_PID" 2>/dev/null || true
fi

# 3. PWA auto-attach reply-first ordering must also succeed
SOCK_RF="$TMP/d_rf.sock"
PROF_RF="$TMP/prof_rf"
CDP_RF="$TMP/logs/cdp_rf.jsonl"
export CDP_LOG="$CDP_RF"
export STUB_MODE=pwa-ok
export STUB_AUTO_ATTACH_ORDER=reply-first

"$AEROGEL_BIN" daemon \
    --socket "$SOCK_RF" \
    --profile-dir "$PROF_RF" \
    --browser "$TMP/stub-browser.py" \
    --idle-timeout 60000 \
    >"$TMP/logs/d_rf.log" 2>&1 &
DRF_PID=$!
PIDS+=("$DRF_PID")

if wait_for_ping "$SOCK_RF"; then
    L_RF="$("$AEROGEL_BIN" launch --socket "$SOCK_RF" --config "$TMP/app-pwa/aerogel.cfg.json")"
    RF_ORIGIN="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["origin"])' "$L_RF")"
    RF_ID="$(expected_app_id "${RF_ORIGIN}/")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
assert r.get("targetId", "").startswith("PAGE-"), r
assert r.get("windowIdentity") == f"chrome-{sys.argv[2]}-Default", r
' "$L_RF" "$RF_ID"; then
        ok "PWA launch (reply-first) auto-attaches page target and returns windowIdentity"
    else
        fail "PWA launch (reply-first) failed: reply=$L_RF"
    fi
    "$AEROGEL_BIN" daemon shutdown --socket "$SOCK_RF" >/dev/null 2>&1 || true
    wait "$DRF_PID" 2>/dev/null || true
else
    fail "daemon d_rf failed to start"
fi

# 4. PWA fallback to Target.createTarget must omit windowIdentity
SOCK2="$TMP/d2.sock"
PROF2="$TMP/prof2"
LOG2="$TMP/logs/wrap2.jsonl"
export WRAP_LOG="$LOG2"
unset CDP_LOG || true
export STUB_MODE=pwa-fallback

"$AEROGEL_BIN" daemon \
    --socket "$SOCK2" \
    --profile-dir "$PROF2" \
    --browser "$TMP/stub-browser.py" \
    --idle-timeout 60000 \
    >"$TMP/logs/d2.log" 2>&1 &
D2_PID=$!
PIDS+=("$D2_PID")

if wait_for_ping "$SOCK2"; then
    L_FB="$("$AEROGEL_BIN" launch --socket "$SOCK2" --config "$TMP/app-pwa/aerogel.cfg.json")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
assert "windowIdentity" not in r, r
' "$L_FB"; then
        ok "PWA fallback to plain window omits windowIdentity"
    else
        fail "PWA fallback leaked windowIdentity: $L_FB"
    fi
    "$AEROGEL_BIN" daemon shutdown --socket "$SOCK2" >/dev/null 2>&1 || true
    wait "$D2_PID" 2>/dev/null || true
else
    fail "daemon d2 failed to start"
fi

# 5. PWA with failed changeAppUserSettings must omit windowIdentity
SOCK3="$TMP/d3.sock"
PROF3="$TMP/prof3"
export STUB_MODE=pwa-no-standalone

"$AEROGEL_BIN" daemon \
    --socket "$SOCK3" \
    --profile-dir "$PROF3" \
    --browser "$TMP/stub-browser.py" \
    --idle-timeout 60000 \
    >"$TMP/logs/d3.log" 2>&1 &
D3_PID=$!
PIDS+=("$D3_PID")

if wait_for_ping "$SOCK3"; then
    L_NS="$("$AEROGEL_BIN" launch --socket "$SOCK3" --config "$TMP/app-pwa/aerogel.cfg.json")"
    if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
assert "windowIdentity" not in r, r
' "$L_NS"; then
        ok "PWA with failed changeAppUserSettings omits windowIdentity"
    else
        fail "PWA without standalone leaked windowIdentity: $L_NS"
    fi
    "$AEROGEL_BIN" daemon shutdown --socket "$SOCK3" >/dev/null 2>&1 || true
    wait "$D3_PID" 2>/dev/null || true
else
    fail "daemon d3 failed to start"
fi

# 6. Launcher autostart passes AEROGEL_BROWSER_WRAPPER to newly started daemon
SOCK4="$TMP/d4.sock"
if AEROGEL_BROWSER_WRAPPER="$TMP/stub-wrapper.py --from-autostart" \
    "$AEROGEL_BIN" launch --socket "$SOCK4" --config "$TMP/nonexistent-app.cfg.json" >/dev/null 2>&1; then
    fail "launch with nonexistent config unexpectedly succeeded"
else
    if wait_for_ping "$SOCK4"; then
        PING4="$("$AEROGEL_BIN" daemon ping --socket "$SOCK4")"
        D4_PID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pid"])' "$PING4")"
        PIDS+=("$D4_PID")
        if python3 -c '
import json, sys
p = json.loads(sys.argv[1])
want = [sys.argv[2], "--from-autostart"]
assert p.get("browserWrapper") == want, p
' "$PING4" "$TMP/stub-wrapper.py"; then
            ok "launcher autostart forwards AEROGEL_BROWSER_WRAPPER to daemon"
        else
            fail "autostarted daemon wrapper mismatch: $PING4"
        fi
        "$AEROGEL_BIN" daemon shutdown --socket "$SOCK4" >/dev/null 2>&1 || true
    else
        fail "autostarted daemon d4 never answered ping (log: $(cat "$TMP/daemon.log" 2>/dev/null || true))"
    fi
fi

# 7. Standalone mode invokes AEROGEL_BROWSER_WRAPPER with <wrapper argv...> <browser> <args...>
#    and preserves remote-debugging-pipe descriptors.
LOG_SA="$TMP/logs/wrap-sa.jsonl"
export WRAP_LOG="$LOG_SA"
export FORCE_BROWSER_EXEC="$TMP/stub-browser.py"
export STUB_MODE=standalone-exit

timeout 15 env AEROGEL_BROWSER_WRAPPER="$TMP/stub-wrapper.py --standalone 'arg two'" \
    "$AEROGEL_BIN" --config "$TMP/app-plain/aerogel.cfg.json" \
    >"$TMP/logs/sa.log" 2>&1 || true

if python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    argv = json.loads(f.readline())
assert argv[0:2] == ["--standalone", "arg two"], argv
assert len(argv) >= 4, argv
assert "--remote-debugging-pipe" in argv[3:], argv
' "$LOG_SA"; then
    ok "standalone mode runs browser through AEROGEL_BROWSER_WRAPPER with intact argv and pipe flag"
else
    fail "standalone wrapper check failed: wrap_log=$(cat "$LOG_SA" 2>/dev/null || true) sa_log=$(cat "$TMP/logs/sa.log" 2>/dev/null || true)"
fi

echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
