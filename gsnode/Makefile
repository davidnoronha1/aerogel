all: build

setup:
	cd native && meson setup builddir

build-proto-js:
	bunx pbjs --target static-module --wrap commonjs -o ./src/proto/app.d.js ./app.proto
	bunx pbts -o ./src/proto/app.d.ts ./src/proto/app.d.js
	bunx pbjs --target json -o ./native/schemas.json ./app.proto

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
# 	dotnet run --project .. \
# 		--load-library ./native/libnative.so \
# 		--app-directory . \
# 		--no-server \
# 		--port 5173
	dotnet run --project .. \
		--config ./config.json

run-native: build-native
	./native/builddir/native

build: app.proto build-js build-native