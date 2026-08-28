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
	$(MAKE) -C .. build
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json

run-macos:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json \
		--variant macos

run-windows:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json \
		--variant windows

run-published:
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json

# Runs with the built dist/ frontend served by aerogel (no separate Vite dev server needed)
run-dist: build-native build-frontend
	$(MAKE) -C .. build
	../zig-out/bin/aerogel \
		--config ./aerogel.cfg.json \
		--variant dist

run-native: build-native
	./native/builddir/native

build-frontend:
	bun run build

build-host:
	$(MAKE) -C .. build-prod

# A single self-extracting file: the aerogel host binary with diskspace's native lib and
# built frontend (zstd-compressed solid tar archive) appended.
# Runs standalone with zero flags and nothing else installed (`./diskspace-package`).
package: build-native build-frontend build-host
	$(MAKE) -C .. build
	../zig-out/bin/aerogel-packager \
		--config ./aerogel.cfg.json \
		--buildPackage ./diskspace-package \
		--aerogelBinary ../zig-out/bin/aerogel-prod

package-debug: build-native build-frontend
	$(MAKE) -C .. build-debug
	$(MAKE) -C .. build
	../zig-out/bin/aerogel-packager \
		--config ./aerogel.cfg.json \
		--debug \
		--buildPackage ./diskspace-package-debug \
		--aerogelBinary ../zig-out/bin/aerogel-debug

inspect:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel-packager \
		--inspect ./diskspace-package

unpack:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel-packager \
		--unpack ./diskspace-package

run-package: package
	./diskspace-package

build: build-native

