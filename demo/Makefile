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
	mkdir -p dist/js_dist
	cp -r js_dist/* dist/js_dist/
	cp index.html dist/index.html

build-native:
	cd native && meson setup builddir 2>/dev/null || true
	meson compile -C native/builddir
	cp native/builddir/libnative.so ./native/libnative.so

build: build-proto build-native build-js

run:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel --config aerogel.cfg.json

run-firefox:
	$(MAKE) -C .. build
	../zig-out/bin/aerogel --config aerogel.cfg.json --variant firefox

package: build
	$(MAKE) -C .. build-prod
	$(MAKE) -C .. build
	../zig-out/bin/aerogel-packager --config aerogel.cfg.json \
		--buildPackage ../demo-app \
		--aerogelBinary ../zig-out/bin/aerogel-prod

package-debug: build
	$(MAKE) -C .. build-debug
	$(MAKE) -C .. build
	../zig-out/bin/aerogel-packager --config aerogel.cfg.json \
		--debug \
		--buildPackage ../demo-app-debug \
		--aerogelBinary ../zig-out/bin/aerogel-debug