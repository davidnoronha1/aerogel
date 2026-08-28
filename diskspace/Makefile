all: build

setup:
	cd native && meson setup builddir

build-proto-js:
	bunx protobufjs-cli --target static-module --wrap es6 -o ./src/proto/types.js ./app.proto
	# .d.ts, not .ts: tsconfig.app.json's erasableSyntaxOnly rejects the
	# require-style import assignment pbts emits when this is type-checked
	# as ordinary source; as a declaration file it's exempt. (Note: '$$' below
	# is Make's escape for a literal '$' inside a recipe line.)
	bunx pbts -o ./src/proto/types.d.ts ./src/proto/types.js
	bunx protobufjs-cli --target json -o ./native/schemas.json ./app.proto

build-proto-c:
	protoc-c --c_out=./native/src ./app.proto

build-proto:
	$(MAKE) build-proto-js
	$(MAKE) build-proto-c

build-native:
	meson compile -C native/builddir
	cp native/builddir/libnative.so ./native/libnative.so

run:
	zig build run --build-file ../build.zig -- \
		--config ./config.json

# The aerogel host's CLI only accepts --config/--workingDir/--browserPrefix —
# since config.json's loadLibrary path (and file extension) is OS-specific,
# macOS/Windows use their own config file:
run-macos:
	zig build run --build-file ../build.zig -- \
		--config ./config.macos.json

run-windows:
	zig build run --build-file ../build.zig -- \
		--config ./config.windows.json

run-published:
	../zig-out/bin/aerogel \
		--config ./config.json

# Runs with the built dist/ frontend served by aerogel (no separate Vite dev server needed)
run-dist: build-native build-frontend
	zig build run --build-file ../build.zig -- \
		--config ./config.package.json

run-native: build-native
	./native/builddir/native

build-frontend:
	bun run build

build-host:
	zig build --build-file ../build.zig

# A single self-extracting file: the aerogel host binary with diskspace's native lib and
# built frontend (zip-compressed) appended.
# Runs standalone with zero flags and nothing else installed (`./diskspace-package`).
package: build-native build-frontend build-host
	zig build package --build-file ../build.zig -- \
		--config ./config.package.json \
		--buildPackage ./diskspace-package \
		--aerogelBinary ../zig-out/bin/aerogel-prod

inspect:
	zig build package --build-file ../build.zig -- \
		--inspect ./diskspace-package

unpack:
	zig build package --build-file ../build.zig -- \
		--unpack ./diskspace-package

run-package: package
	./diskspace-package

build: build-native

# Aliases
run-z: run
run-z-macos: run-macos
run-z-windows: run-windows
run-z-published: run-published
package-z: package
run-package-z: run-package
