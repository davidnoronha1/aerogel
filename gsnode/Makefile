all: build

setup:
	# No setup needed with Zig

build-proto-js:
	bunx protobufjs-cli --target static-module --wrap es6 -o ./src/proto/types.js ./app.proto
	bunx pbts -o ./src/proto/types.ts ./src/proto/types.js
	bunx protobufjs-cli --target json -o ./native/schemas.json ./app.proto

build-proto-c:
	protoc-c --c_out=./native/src ./app.proto

build-proto:
	$(MAKE) build-proto-js
	$(MAKE) build-proto-c

build-js:
# 	bun build js/pb_example.ts --bundle --outdir=js_dist --target=browser

build-native:
	cd native && zig build

run:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json

run-published:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json

run-native: build-native
	cd native && zig build dbg
	./native/native-dbg

build: app.proto build-js build-native
