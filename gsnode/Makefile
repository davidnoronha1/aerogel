all: build

setup:
	cd native && meson setup builddir

build-proto-js:
	bunx protobufjs-cli --target static-module --wrap es6 -o ./src/proto/types.js ./app.proto
	bunx pbts -o ./src/proto/types.ts ./src/proto/types.js
	bunx protobufjs-cli --target json -o ./native/schemas.json ./app.proto

# 	bunx pbjs -t static-module -w commonjs -o ./src/proto/app.d.js ./app.proto
# 	bunx pbts -o ./src/proto/app.d.ts -i ./src/proto/app.d.js
# 	bunx pbjs -t json -o ./native/schemas.json

build-proto-c:
	protoc-c --c_out=./native/src ./app.proto

build-proto:
	$(MAKE) build-proto-js
	$(MAKE) build-proto-c

build-js:
# 	bun build js/pb_example.ts --bundle --outdir=js_dist --target=browser

build-native:
	meson compile -C native/builddir
	cp native/builddir/libnative.so ./native/libnative.so

run:
	zig build run --build-file ../build.zig -- \
		--config ./config.json

run-published:
	../zig-out/bin/aerogel \
		--config ./config.json

run-native: build-native
	./native/builddir/native

build: app.proto build-js build-native

# Aliases
run-z: run
run-z-published: run-published