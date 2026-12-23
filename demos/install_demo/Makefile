.PHONY: build run clean

build:
	bun install
	bun run build

run: build
	$(MAKE) -C ../.. build
	../../zig-out/bin/aerogel --config ./aerogel.cfg.json

clean:
	rm -rf node_modules js_dist
