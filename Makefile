.PHONY: all build build-prod build-debug build-nolibc build-native run run-demo run-bridge-demo run-diskspace run-gsnode package package-diskspace test test-live-proxy clean watch

all: build

build:
	zig build

build-native:
	zig build all-native

build-prod:
	zig build -Doptimize=ReleaseSmall

build-debug:
	zig build -Doptimize=Debug

build-nolibc:
	zig build nolibc

run: run-diskspace

run-diskspace: build-native
	zig build run -- --workingDir diskspace --config aerogel.cfg.json

run-bridge-demo: build-native
	zig build run -- --workingDir demos/bridge_demo --config aerogel.cfg.json

run-demo: run-bridge-demo

run-gsnode: build-native
	zig build run -- --workingDir gsnode --config aerogel.cfg.json

package: build-prod
	$(MAKE) -C demos/bridge_demo build
	zig-out/bin/aerogel-tool package --workingDir demos/bridge_demo --config aerogel.cfg.json \
		--buildPackage demo-app \
		--aerogelBinary zig-out/bin/aerogel-prod

package-diskspace: build-prod
	$(MAKE) -C diskspace package

package-debug: build-debug
	$(MAKE) -C demos/bridge_demo build
	zig-out/bin/aerogel-tool package --workingDir demos/bridge_demo --config aerogel.cfg.json \
		--debug \
		--buildPackage demo-app-debug \
		--aerogelBinary zig-out/bin/aerogel-debug

# Shows compile errors as you save, in milliseconds. Does not update zig-out: run make build for that.
watch:
	zig build check --watch -fincremental

test:
	zig build test

clean:
	rm -rf zig-out .zig-cache demo-app* diskspace-package* \
		demos/bridge_demo/native/libnative.so demos/bridge_demo/native/libnative.dylib demos/bridge_demo/native/native.dll \
		demos/bridge_demo/js_dist demos/bridge_demo/dist demos/bridge_demo/js/aerogel-types.ts \
		diskspace/native/libnative.* gsnode/native/libnative.*

# Needs a Wayland session with niri and Chromium; the windows open in a niri of their own.
test-live-proxy: build
	python3 wlproxy/tests/run_live.py zig-out/bin/md-layer-proxy 360x260
