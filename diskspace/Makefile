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
	dotnet run --project .. \
		--config ./config.json

# The aerogel host's CLI only accepts --config/--workingDir/--browserPrefix (see ../src/Program.cs) —
# there is no --load-library override flag, despite what gsnode's Makefile comment suggests. Since
# config.json's loadLibrary path (and file extension) is OS-specific, macOS/Windows use their own
# config file instead of overriding the Linux one:
run-macos:
	dotnet run --project .. \
		--config ./config.macos.json

run-windows:
	dotnet run --project .. \
		--config ./config.windows.json

run-published:
	../publish/aerogel \
		--config ./config.json

run-native: build-native
	./native/builddir/native

build-frontend:
	bun run build

build-host:
	cd .. && dotnet publish -r linux-x64 -c Release

# A single self-extracting file: the aerogel host binary with diskspace's native lib and
# built frontend (gzip-compressed) appended, plus a small footer — see ../src/Package.cs.
# Runs standalone with zero flags and nothing else installed (`./diskspace-package`).
package: build-native build-frontend build-host
	dotnet run --project .. -- \
		--config ./config.package.json \
		--buildPackage ./diskspace-package \
		--aerogelBinary ../bin/Release/net10.0/linux-x64/publish/aerogel

run-package: package
	./diskspace-package

build: build-native
