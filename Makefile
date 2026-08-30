.PHONY: all build build-prod build-debug build-nolibc build-native run run-demo run-diskspace run-gsnode run-firefox bringup package test clean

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

run-demo: build-native
	zig build run -- --workingDir demo --config aerogel.cfg.json

run-gsnode: build-native
	zig build run -- --workingDir gsnode --config aerogel.cfg.json

run-firefox: build-native
	zig build run -- --workingDir diskspace --config aerogel.cfg.json --variant firefox

bringup: build-native
	zig build run -- --workingDir pwa-test --config aerogel.cfg.json

package: build-prod
	$(MAKE) -C demo build
	zig build package -- --workingDir demo --config aerogel.cfg.json \
		--buildPackage demo-app \
		--aerogelBinary zig-out/bin/aerogel-prod

package-diskspace: build-prod
	$(MAKE) -C diskspace package

package-debug: build-debug
	$(MAKE) -C demo build
	zig build package -- --workingDir demo --config aerogel.cfg.json \
		--debug \
		--buildPackage demo-app-debug \
		--aerogelBinary zig-out/bin/aerogel-debug

test:
	zig build test

clean:
	rm -rf zig-out .zig-cache demo-app* diskspace-package* demo/native/libnative.so diskspace/native/libnative.* gsnode/native/libnative.*
