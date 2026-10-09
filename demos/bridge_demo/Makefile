.PHONY: all build build-native generate-types build-js run clean

all: build

build-native:
	cd native && zig build

generate-types: build-native
	../../zig-out/bin/aerogel-tool types --library ./native/libnative.so --output ./js/aerogel-types.ts

build-js:
	bun build js/app.ts --bundle --outdir=js_dist --target=browser
	mkdir -p dist/js_dist
	cp -r js_dist/* dist/js_dist/
	cp index.html dist/index.html

build: build-native generate-types build-js

run: build-native
	$(MAKE) -C .. build
	../../zig-out/bin/aerogel --config aerogel.cfg.json

clean:
	rm -rf js_dist dist native/libnative.so native/libnative.dylib native/native.dll native/.zig-cache
