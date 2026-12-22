#!/usr/bin/env bash
# Live Chromium verification for aerogel's browser wrapper, window identity hooks,
# and PWA tab->page auto-attach close/relaunch lifecycle.
# Intended to be run outside a restricted sandbox by the lead.
# Uses only mktemp directories for HOME, XDG_DATA_HOME, XDG_RUNTIME_DIR, and profiles;
# never touches the user's running daemon or profiles; kills only PIDs it started.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AEROGEL_BIN="${AEROGEL_BIN:-$REPO_ROOT/zig-out/bin/aerogel}"

if [[ ! -x "$AEROGEL_BIN" ]]; then
    echo "FAIL: aerogel binary not found or not executable: $AEROGEL_BIN (run 'zig build' first)"
    exit 1
fi

CHROMIUM_BIN="${CHROMIUM_BIN:-$(command -v chromium || command -v google-chrome || true)}"
if [[ -z "$CHROMIUM_BIN" || ! -x "$CHROMIUM_BIN" ]]; then
    echo "FAIL: Chromium binary not found (set CHROMIUM_BIN)"
    exit 1
fi

TMP="$(mktemp -d -t aerogel-hooks-live-XXXXXX)"
PIDS=()
PASS=0
FAIL=0

cleanup() {
    local sock="$TMP/daemon.sock"
    if [[ -S "$sock" ]]; then
        "$AEROGEL_BIN" daemon shutdown --socket "$sock" >/dev/null 2>&1 || true
    fi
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
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_RUNTIME_DIR" "$TMP/app-plain/www" "$TMP/app-pwa/www" "$TMP/profile"

cat >"$TMP/app-plain/www/index.html" <<'EOF'
<!doctype html><html><head><title>Plain Live</title></head><body>plain</body></html>
EOF
cat >"$TMP/app-plain/aerogel.cfg.json" <<'EOF'
{"appId":"live-plain-hook","port":0,"fileServer":true,"appDirectory":"./www","pwa":false}
EOF

cat >"$TMP/app-pwa/www/index.html" <<'EOF'
<!doctype html><html><head><title>PWA Live</title><link rel="manifest" href="/manifest.json"></head><body>pwa</body></html>
EOF
cat >"$TMP/app-pwa/www/manifest.json" <<'EOF'
{"name":"PWA Live","short_name":"PWALive","start_url":"/","scope":"/","display":"standalone","icons":[{"src":"/icon.svg","sizes":"any","type":"image/svg+xml"}]}
EOF
cat >"$TMP/app-pwa/www/icon.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" fill="#0d6efd"/></svg>
EOF
cat >"$TMP/app-pwa/aerogel.cfg.json" <<'EOF'
{"appId":"live-pwa-hook","port":0,"fileServer":true,"appDirectory":"./www","pwa":true,"singleInstance":true}
EOF

cat >"$TMP/live-wrapper.py" <<'PYEOF'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["WRAP_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps(args) + "\n")
i = 0
while i < len(args):
    if args[i] == "--probe":
        i += 2
    else:
        break
browser_argv = args[i:]
os.execv(browser_argv[0], browser_argv)
PYEOF
chmod +x "$TMP/live-wrapper.py"

SOCK="$TMP/daemon.sock"
export WRAP_LOG="$TMP/wrap.jsonl"

"$AEROGEL_BIN" daemon \
    --socket "$SOCK" \
    --profile-dir "$TMP/profile" \
    --browser "$CHROMIUM_BIN" \
    --browser-wrapper "$TMP/live-wrapper.py --probe 'live arg'" \
    --idle-timeout 30000 \
    >"$TMP/daemon.log" 2>&1 &
DAEMON_PID=$!
PIDS+=("$DAEMON_PID")

for _ in $(seq 1 100); do
    if "$AEROGEL_BIN" daemon ping --socket "$SOCK" >/dev/null 2>&1; then
        break
    fi
    sleep 0.05
done

# 1. Plain window launch through wrapper + real Chromium CDP pipes
L_PLAIN="$(timeout 25 "$AEROGEL_BIN" launch --socket "$SOCK" --config "$TMP/app-plain/aerogel.cfg.json" 2>&1)" || {
    fail "live plain launch failed: $L_PLAIN (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
    L_PLAIN="{}"
}
if python3 -c '
import json, sys
r = json.loads(sys.argv[1])
assert r.get("mode") == "daemon", r
assert "windowIdentity" not in r, r
with open(sys.argv[2]) as f:
    argv = json.loads(f.readline())
assert argv[0:2] == ["--probe", "live arg"], argv
assert argv[2] == sys.argv[3], argv
assert "--remote-debugging-pipe" in argv[3:], argv
' "$L_PLAIN" "$WRAP_LOG" "$CHROMIUM_BIN"; then
    ok "live Chromium launched through wrapper with intact CDP pipes and plain launch omits windowIdentity"
else
    fail "live plain launch assertion failed: reply=$L_PLAIN wrap=$(cat "$WRAP_LOG" 2>/dev/null || true)"
fi

# 2. PWA launch returns chrome-<id>-Default matching Manifest Resources/<id>
L_PWA="$(timeout 25 "$AEROGEL_BIN" launch --socket "$SOCK" --config "$TMP/app-pwa/aerogel.cfg.json" 2>&1)" || {
    fail "live PWA launch failed: $L_PWA (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
    L_PWA="{}"
}
PWA_TID=""
if python3 -c '
import hashlib, json, os, re, sys
r = json.loads(sys.argv[1])
assert r.get("targetId"), f"missing targetId in {r}"
wi = r.get("windowIdentity")
assert wi and re.fullmatch(r"chrome-[a-p]{32}-Default", wi), f"bad windowIdentity in {r}"
app_id = wi[len("chrome-"):-len("-Default")]
origin = r["origin"]
mid = origin.rstrip("/") + "/"
h1 = hashlib.sha256(mid.encode("utf-8")).digest()
h2 = hashlib.sha256(h1).digest()
expected_id = "".join(chr(ord("a") + (b >> 4)) + chr(ord("a") + (b & 0xf)) for b in h2[:16])
assert app_id == expected_id, f"app_id {app_id} != expected double-sha256 {expected_id} for {mid}"
mr_dir = os.path.join(sys.argv[2], "Default", "Web Applications", "Manifest Resources", app_id)
assert os.path.isdir(mr_dir), f"missing installed dir: {mr_dir}"
' "$L_PWA" "$TMP/profile"; then
    PWA_TID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["targetId"])' "$L_PWA")"
    ok "live PWA launch returned verified chrome-<id>-Default matching double-sha256 and Manifest Resources"
else
    fail "live PWA launch assertion failed: reply=$L_PWA (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
fi

# 3. Close PWA window via daemon close, assert daemon list drops it, and relaunch works
if [[ -n "$PWA_TID" ]]; then
    if "$AEROGEL_BIN" daemon close --socket "$SOCK" --target "$PWA_TID" >/dev/null 2>&1; then
        GONE=0
        for _ in $(seq 1 100); do
            LIST_NOW="$("$AEROGEL_BIN" daemon list --socket "$SOCK" 2>/dev/null || echo "{}")"
            if python3 -c '
import json, sys
l = json.loads(sys.argv[1])
for app in l.get("apps", []):
    if sys.argv[2] in app.get("targets", []):
        sys.exit(1)
sys.exit(0)
' "$LIST_NOW" "$PWA_TID"; then
                GONE=1
                break
            fi
            sleep 0.05
        done
        if [[ "$GONE" -eq 1 ]]; then
            ok "live PWA window close removed target from daemon list"
        else
            fail "closed PWA target $PWA_TID still present in daemon list: $LIST_NOW (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
        fi
    else
        fail "daemon close failed for target $PWA_TID (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
    fi

    # Second launch after close must succeed cleanly
    L_PWA2="$(timeout 25 "$AEROGEL_BIN" launch --socket "$SOCK" --config "$TMP/app-pwa/aerogel.cfg.json" 2>&1)" || {
        fail "live second PWA launch failed: $L_PWA2 (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
        L_PWA2="{}"
    }
    if python3 -c '
import json, re, sys
r = json.loads(sys.argv[1])
assert r.get("reused") is False, r
assert r.get("targetId") and r.get("targetId") != sys.argv[2], r
wi = r.get("windowIdentity")
assert wi and re.fullmatch(r"chrome-[a-p]{32}-Default", wi), r
' "$L_PWA2" "$PWA_TID"; then
        ok "live second PWA launch succeeded with fresh targetId and verified windowIdentity"
    else
        fail "live second PWA launch assertion failed: reply=$L_PWA2 (daemon log: $(tail -n 30 "$TMP/daemon.log"))"
    fi
fi

"$AEROGEL_BIN" daemon shutdown --socket "$SOCK" >/dev/null 2>&1 || true
wait "$DAEMON_PID" 2>/dev/null || true

echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
