.PHONY: all build build-prod build-debug build-nolibc run run-firefox package test clean

all: build

build:
	zig build

build-prod:
	zig build -Doptimize=ReleaseSmall

build-debug:
	zig build -Doptimize=Debug

build-nolibc:
	zig build nolibc

run:
	zig build run -- --workingDir demo --config aerogel.cfg.json

run-firefox:
	zig build run -- --workingDir demo --config aerogel.cfg.json --variant firefox

package: build-prod
	$(MAKE) -C demo build
	zig build package -- --workingDir demo --config aerogel.cfg.json \
		--buildPackage demo-app \
		--aerogelBinary zig-out/bin/aerogel-prod

package-debug: build-debug
	$(MAKE) -C demo build
	zig build package -- --workingDir demo --config aerogel.cfg.json \
		--debug \
		--buildPackage demo-app-debug \
		--aerogelBinary zig-out/bin/aerogel-debug

test:
	zig build test

clean:
	rm -rf zig-out .zig-cache demo-app*