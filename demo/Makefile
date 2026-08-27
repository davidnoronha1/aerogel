all: build

build-proto-js:
	bunx pbjs --target static-module --wrap commonjs -o ./js/app.d.js ./app.proto
	bunx pbts -o ./js/app.d.ts ./js/app.d.js
	bunx pbjs --target json -o ./native/schemas.json ./app.proto

build-proto-c:
	protoc-c --c_out=./native/src ./app.proto

build-proto: build-proto-js build-proto-c

build-js:
	bun build js/pb_example.ts js/app.js --bundle --outdir=js_dist --minify --target=browser

build-native:
	cd native && \
	meson setup builddir 
	meson compile -C native/builddir
	cp native/builddir/libnative.so ./native/libnative.so

build: build-proto build-native build-js

run:
	dotnet run --project .. -- --config config.json

run-firefox:
	dotnet run --project .. -- --config config.firefox.json